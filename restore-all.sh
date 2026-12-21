#!/usr/bin/env bash
set -euo pipefail

# Disaster recovery: rebuild an entire instance repo (core stack + every
# app) from scratch on a new machine, using only the restic repository as
# input. Meant to be run from this tool repo, before an instance repo
# exists at --target-dir - see README.md.
#
# Prerequisites (not automated by this script, see STATE.md/README.md):
#   - podman/docker already installed
#   - NFS (or other) mounts an app depends on already mounted at the same
#     paths as before
#   - RESTIC_REPOSITORY/RESTIC_PASSWORD already known to the operator and
#     exported in the environment

TOOL_REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET_DIR=""
ENGINE="${CONTAINER_ENGINE:-podman}"
ASSUME_YES=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --target-dir)
            TARGET_DIR="$2"
            shift 2
            ;;
        --engine)
            ENGINE="$2"
            shift 2
            ;;
        --yes)
            ASSUME_YES=1
            shift
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 1
            ;;
    esac
done

if [[ -z "$TARGET_DIR" ]]; then
    echo "Usage: restore-all.sh --target-dir <path> [--engine podman|docker] [--yes]" >&2
    exit 1
fi

if [[ -e "$TARGET_DIR" ]]; then
    echo "Error: '$TARGET_DIR' already exists - refusing to restore on top of it." >&2
    exit 1
fi

for tool in restic "$ENGINE"; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "Error: required tool '$tool' not found in PATH." >&2
        exit 1
    fi
done

if [[ -z "${RESTIC_REPOSITORY:-}" || -z "${RESTIC_PASSWORD:-}" ]]; then
    echo "Error: RESTIC_REPOSITORY and RESTIC_PASSWORD must be set in the environment." >&2
    exit 1
fi

echo "Verrà ricostruita un'intera instance repo in: $TARGET_DIR"
echo "(stack core + tutte le app trovate nel repository restic)"
echo
echo "ATTENZIONE: prerequisiti che questo script NON verifica/automatizza:"
echo "  - $ENGINE deve essere già installato e funzionante"
echo "  - eventuali mount NFS/esterni devono essere già montati agli stessi path di prima"
echo

if [[ "$ASSUME_YES" -ne 1 ]]; then
    read -r -p 'Scrivi "yes" per continuare: ' CONFIRM
    if [[ "$CONFIRM" != "yes" ]]; then
        echo "Annullato."
        exit 1
    fi
fi

echo "Risoluzione ultimo snapshot infra..."
INFRA_JSON=$(restic snapshots --tag infra --latest 1 --json)
INFRA_ID=$(python3 -c '
import json, sys
data = json.loads(sys.argv[1])
if not data:
    sys.exit(1)
print(data[0]["short_id"])
' "$INFRA_JSON")

if [[ -z "$INFRA_ID" ]]; then
    echo "Error: nessuno snapshot taggato 'infra' trovato nel repository restic." >&2
    exit 1
fi
echo "Snapshot infra: $INFRA_ID"

mkdir -p "$TARGET_DIR"
echo "Ripristino infra/, STATE.md, HISTORY.md, CLAUDE.md, .gitignore..."
restic restore "$INFRA_ID:/" --target "$TARGET_DIR"
chmod +x "$TARGET_DIR"/infra/scripts/* "$TARGET_DIR"/infra/templates/app-scripts/* 2>/dev/null || true

mkdir -p "$TARGET_DIR/apps"

cd "$TARGET_DIR"
TARGET_DIR="$(pwd)"
# infra/.env is now in place - it carries the real CONTAINER_ENGINE,
# DEPLOY_MODE and secrets for this instance. The runtime library comes from
# the restored instance; an instance backed up before it existed gets this
# tool repo's copy (such an instance can only be in compose mode).
export CONTAINER_ENGINE="${CONTAINER_ENGINE:-$ENGINE}"
if [ -f infra/scripts/lib-runtime.sh ]; then
    # shellcheck source=/dev/null
    source infra/scripts/lib-runtime.sh
else
    HOMELAB_ROOT="$TARGET_DIR"
    # shellcheck source=scripts/lib-runtime.sh
    source "$TOOL_REPO_DIR/scripts/lib-runtime.sh"
fi

echo "Avvio dello stack core ($DEPLOY_MODE)..."
core_up

echo "Attendo che Postgres sia pronto..."
READY=0
for _ in $(seq 1 30); do
    if "$ENGINE" exec postgres pg_isready -U postgres >/dev/null 2>&1; then
        READY=1
        break
    fi
    sleep 2
done
if [[ "$READY" -ne 1 ]]; then
    echo "Error: Postgres non è diventato pronto in tempo." >&2
    exit 1
fi

echo "Enumerazione app dal repository restic..."
APP_NAMES=$(restic snapshots --json | python3 -c '
import json, sys
data = json.load(sys.stdin)
names = set()
for snap in data:
    for tag in (snap.get("tags") or []):
        if tag.startswith("app:"):
            names.add(tag[len("app:"):])
print("\n".join(sorted(names)))
')

RESTORED=()
SKIPPED=()
FAILED=()

while IFS= read -r app_name; do
    [[ -z "$app_name" ]] && continue
    echo
    echo "=== $app_name ==="
    mkdir -p "apps/$app_name"

    # Pre-seed just enough (docker-compose.yml or quadlet/, + .needs-db
    # marker) so restore.sh can read homelab.restore=false / the volume list exactly
    # like it would on a normal same-machine restore, before it does the
    # full restore of the app itself.
    app_snapshot=$(restic snapshots --tag "app:$app_name" --latest 1 --json | python3 -c '
import json, sys
data = json.load(sys.stdin)
print(data[0]["short_id"] if data else "")
')
    if [[ -z "$app_snapshot" ]]; then
        echo "Nessuno snapshot trovato, salto."
        SKIPPED+=("$app_name (nessuno snapshot)")
        continue
    fi
    restic restore "$app_snapshot:/apps/$app_name" --target "apps/$app_name" \
        --include docker-compose.yml --include quadlet --include .needs-db >/dev/null

    if ./infra/scripts/restore.sh --app "$app_name" --yes; then
        RESTORED+=("$app_name")
    elif app_has_label "$app_name" "homelab.restore=false"; then
        SKIPPED+=("$app_name (homelab.restore=false, vedi STATE.md)")
    else
        FAILED+=("$app_name")
    fi
done <<< "$APP_NAMES"

echo
echo "=== Riepilogo ==="
echo "Ripristinate: ${RESTORED[*]:-nessuna}"
echo "Saltate: ${SKIPPED[*]:-nessuna}"
echo "Fallite: ${FAILED[*]:-nessuna}"
echo
echo "Passi manuali ancora da fare:"
echo "  - cutover DNS/port-forward verso questa macchina"
echo "  - verificare che ogni app veda i mount NFS/esterni attesi"
if [[ ${#SKIPPED[@]} -gt 0 ]]; then
    echo "  - procedura manuale per le app saltate (vedi STATE.md)"
fi

if [[ ${#FAILED[@]} -gt 0 ]]; then
    exit 1
fi
