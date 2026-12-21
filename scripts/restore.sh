#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib-runtime.sh
source "$SCRIPT_DIR/lib-runtime.sh"

APP_NAME=""
SNAPSHOT="latest"
ASSUME_YES=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --app)
            APP_NAME="$2"
            shift 2
            ;;
        --snapshot)
            SNAPSHOT="$2"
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

if [[ -z "$APP_NAME" ]]; then
    echo "Usage: restore.sh --app <nome> [--snapshot <id>] [--yes]" >&2
    exit 1
fi

APP_DIR="apps/$APP_NAME"
if [[ ! -d "$APP_DIR" ]]; then
    echo "Error: App directory '$APP_DIR' does not exist" >&2
    exit 1
fi

# An app opts out of generic restore by labeling its compose file (or one
# of its Quadlet files) with homelab.restore=false (same convention as homelab.backup=false) - used
# when its real data lives outside this tool's restic repository, or any
# other reason documented in STATE.md.
if app_has_label "$APP_NAME" "homelab.restore=false"; then
    echo "Error: il restore automatico è disabilitato per '$APP_NAME'" >&2
    echo "(homelab.restore=false in $APP_DIR). Vedi STATE.md per la procedura specifica." >&2
    exit 1
fi

# Resolve the snapshot to restore, and make sure it really belongs to this
# app: restic ignores --tag filters when an explicit snapshot ID is given,
# so the tag match has to be checked here, not left to restic.
if [[ "$SNAPSHOT" == "latest" ]]; then
    RESTIC_JSON=$(restic snapshots --tag "app:$APP_NAME" --latest 1 --json)
else
    RESTIC_JSON=$(restic snapshots "$SNAPSHOT" --json)
fi

if [[ -z "$RESTIC_JSON" || "$RESTIC_JSON" == "null" ]]; then
    echo "Error: impossibile leggere gli snapshot da restic." >&2
    exit 1
fi

if ! SNAPSHOT_INFO=$(python3 - "$APP_NAME" "$SNAPSHOT" "$RESTIC_JSON" <<'PYEOF'
import json, sys

app_name, requested, raw = sys.argv[1], sys.argv[2], sys.argv[3]
tag = f"app:{app_name}"
data = json.loads(raw)
if not data:
    print(f"nessuno snapshot trovato per {tag} (richiesto: {requested})", file=sys.stderr)
    sys.exit(1)
snap = data[0]
if requested != "latest" and tag not in (snap.get("tags") or []):
    print(
        f"lo snapshot {requested} non ha il tag {tag} "
        f"(tag presenti: {snap.get('tags')}) - probabilmente appartiene a un altra app",
        file=sys.stderr,
    )
    sys.exit(1)
print(f"{snap['short_id']}\t{snap['time'][:19].replace('T', ' ')}")
PYEOF
); then
    exit 1
fi
IFS=$'\t' read -r SNAPSHOT_ID SNAPSHOT_TIME <<< "$SNAPSHOT_INFO"

HAS_DB=0
[[ -f "$APP_DIR/.needs-db" ]] && HAS_DB=1

VOLUMES=()
REAL_VOLUMES=()
while IFS=$'\t' read -r vol_name real_vol _exclude; do
    [[ -z "$vol_name" ]] && continue
    VOLUMES+=("$vol_name")
    REAL_VOLUMES+=("$real_vol")
done < <(app_volumes "$APP_NAME")

echo "Restore per l'app: $APP_NAME"
echo "Snapshot: $SNAPSHOT_ID ($SNAPSHOT_TIME)"
echo "Verranno ripristinati:"
echo "  - file applicazione ($APP_DIR)"
[[ "$HAS_DB" -eq 1 ]] && echo "  - database Postgres ($APP_NAME)"
for real_vol in "${REAL_VOLUMES[@]+"${REAL_VOLUMES[@]}"}"; do
    echo "  - volume ${real_vol}"
done
echo
echo "ATTENZIONE: questa operazione ferma l'app e sovrascrive i dati correnti"
echo "con quelli dello snapshot scelto."

if [[ "$ASSUME_YES" -ne 1 ]]; then
    read -r -p 'Scrivi "yes" per continuare: ' CONFIRM
    if [[ "$CONFIRM" != "yes" ]]; then
        echo "Annullato."
        exit 1
    fi
fi

echo "Stop dell'app..."
# compose: "down" (not "stop"), because podman-compose doesn't reliably
# replace containers with a fixed container_name on the later "up -d"
# otherwise. Neither mode touches named volumes or the shared network.
app_down "$APP_NAME"

echo "Ripristino file applicazione..."
restic restore "$SNAPSHOT_ID:/apps/$APP_NAME" --target "$APP_DIR" --delete

if [[ "$HAS_DB" -eq 1 ]]; then
    echo "Ripristino dump database..."
    restic restore "$SNAPSHOT_ID:/infra/backup-staging" --target infra/backup-staging --include "${APP_NAME}.sql"

    # The DB role may not exist yet (fresh Postgres - e.g. disaster recovery
    # on a new machine): (re)create it from the password in the
    # just-restored .env, so it matches what the app expects to connect
    # with. No-op on a normal same-machine restore, where the role already
    # exists.
    DB_PASSWORD=$(python3 -c '
import re, sys
app_name = sys.argv[2]
with open(sys.argv[1]) as f:
    content = f.read()
m = re.search(rf"DATABASE_URL=postgresql://{re.escape(app_name)}:([^@]+)@", content)
if not m:
    sys.exit(1)
print(m.group(1))
' "$APP_DIR/.env" "$APP_NAME")
    "$ENGINE" exec -i postgres psql -U postgres -c "DO \$\$ BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '${APP_NAME}') THEN CREATE ROLE ${APP_NAME} WITH LOGIN PASSWORD '${DB_PASSWORD}'; END IF; END \$\$;"

    echo "Drop/ricreazione database $APP_NAME..."
    "$ENGINE" exec -i postgres psql -U postgres -c "DROP DATABASE IF EXISTS ${APP_NAME};"
    "$ENGINE" exec -i postgres psql -U postgres -c "CREATE DATABASE ${APP_NAME} OWNER ${APP_NAME};"
    "$ENGINE" exec -i postgres psql -U postgres -d "${APP_NAME}" < "infra/backup-staging/${APP_NAME}.sql"
fi

for i in "${!VOLUMES[@]}"; do
    vol_name="${VOLUMES[$i]}"
    real_vol="${REAL_VOLUMES[$i]}"
    echo "Ripristino volume $real_vol..."
    restic restore "$SNAPSHOT_ID:/infra/backup-staging" --target infra/backup-staging --include "${APP_NAME}__${vol_name}.tar.gz"
    if ! "$ENGINE" volume exists "$real_vol" 2>/dev/null; then
        "$ENGINE" volume create "$real_vol" >/dev/null
    fi
    mountpoint=$("$ENGINE" volume inspect "$real_vol" --format '{{.Mountpoint}}')
    find "$mountpoint" -mindepth 1 -delete
    tar -xzf "infra/backup-staging/${APP_NAME}__${vol_name}.tar.gz" -C "$mountpoint"
done

# Optional app-specific fixup after a raw file restore (e.g. re-applying
# container-user ownership on bind mounts) - not this script's business to
# know about; the app owns its own hook if it needs one.
if [[ -x "$APP_DIR/scripts/post-restore.sh" ]]; then
    echo "Esecuzione hook post-restore..."
    "$APP_DIR/scripts/post-restore.sh"
fi

echo "Riavvio dell'app..."
# pull (+ --build con compose): su una macchina nuova l'immagine non è mai
# stata scaricata/costruita; su un restore normale sono no-op innocui perché
# l'immagine è già presente in locale.
app_pull "$APP_NAME"
app_up "$APP_NAME"

echo
echo "Restore completato (snapshot $SNAPSHOT_ID)."
app_ps "$APP_NAME"
