#!/usr/bin/env bash
set -euo pipefail

# Resolve container engine using the WORKFLOW.md sourcing convention
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[ -f "$SCRIPT_DIR/../.env" ] && set -a && source "$SCRIPT_DIR/../.env" && set +a
ENGINE="${CONTAINER_ENGINE:-podman}"

# Parse arguments
APP_NAME=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --app)
            APP_NAME="$2"
            shift 2
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 1
            ;;
    esac
done

# Determine app directories to process
if [[ -n "$APP_NAME" ]]; then
    if [[ ! -d "apps/$APP_NAME" ]]; then
        echo "Error: App directory 'apps/$APP_NAME' does not exist" >&2
        exit 1
    fi
    APP_DIRS=("apps/$APP_NAME")
else
    APP_DIRS=()
    while IFS= read -r -d '' dir; do
        APP_DIRS+=("$dir")
    done < <(find apps -mindepth 1 -maxdepth 1 -type d -print0 | sort -z)
fi

# Ensure backup-staging directory exists
mkdir -p infra/backup-staging

# restic exits 3 when some source files couldn't be read (e.g. permission
# issues on a bind mount) but still writes a snapshot with everything else -
# that shouldn't abort the whole run under set -e. Any other nonzero exit
# is a real failure and still aborts.
run_restic_backup() {
    local rc=0
    set +e
    restic backup "$@"
    rc=$?
    set -e
    if [[ $rc -eq 3 ]]; then
        echo "Warning: alcuni file non erano leggibili, snapshot comunque salvato" >&2
    elif [[ $rc -ne 0 ]]; then
        exit "$rc"
    fi
}

# Process each app
for app_dir in "${APP_DIRS[@]}"; do
    app_name=$(basename "$app_dir")
    compose_file="$app_dir/docker-compose.yml"

    # Skip if backup is disabled
    if grep -q "homelab.backup=false" "$compose_file" 2>/dev/null; then
        echo "Skipping $app_name (backup disabled)"
        continue
    fi

    # Dump database if needed
    if [[ -f "$app_dir/.needs-db" ]]; then
        echo "Dumping database for $app_name..."
        "$ENGINE" exec postgres pg_dump -U postgres "$app_name" > "infra/backup-staging/${app_name}.sql"
    fi

    # Back up named volumes (bind mounts are already covered by the restic
    # backup of $app_dir; named volumes live outside it and need an
    # explicit tar of their mountpoint). Volumes labeled
    # homelab.backup-volume=false are skipped entirely (e.g. scratch/
    # rebuildable caches); homelab.backup-exclude=<path[,path...]> skips
    # specific rebuildable subpaths within an otherwise-backed-up volume.
    while IFS=$'\t' read -r vol_name exclude_paths; do
        [[ -z "$vol_name" ]] && continue
        real_vol="${app_name}_${vol_name}"
        if ! "$ENGINE" volume exists "$real_vol" 2>/dev/null; then
            continue
        fi
        echo "Backing up volume $real_vol..."
        mountpoint=$("$ENGINE" volume inspect "$real_vol" --format '{{.Mountpoint}}')
        tar_args=()
        if [[ -n "$exclude_paths" ]]; then
            IFS=',' read -ra ex_list <<< "$exclude_paths"
            for ex in "${ex_list[@]}"; do
                tar_args+=(--exclude="$ex")
            done
        fi
        tar -czf "infra/backup-staging/${app_name}__${vol_name}.tar.gz" "${tar_args[@]}" -C "$mountpoint" .
    done < <(python3 "$SCRIPT_DIR/list-backup-volumes.py" "$compose_file")

    # Run restic backup
    echo "Backing up $app_name..."
    run_restic_backup --tag "app:${app_name}" "$app_dir" infra/backup-staging
done

# Back up everything needed to rebuild this server from scratch (core
# compose/traefik config, shared scripts, secrets in infra/.env, TLS certs)
# in one shot - only when running a full backup, not a single --app one.
if [[ -z "$APP_NAME" ]]; then
    echo "Backing up infra..."
    run_restic_backup --tag infra --exclude infra/backup-staging \
        infra STATE.md HISTORY.md CLAUDE.md .gitignore
fi

echo "Backup completed"
