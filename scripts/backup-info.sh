#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[ -f "$SCRIPT_DIR/../.env" ] && set -a && source "$SCRIPT_DIR/../.env" && set +a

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

# An app documents homelab.restore=false in its compose file when its
# backup doesn't cover a full restore (same convention restore.sh checks).
restore_disabled_note() {
    if grep -q "homelab.restore=false" "apps/$1/docker-compose.yml" 2>/dev/null; then
        echo "(restore disabilitato, vedi STATE.md)"
    fi
}

if [[ -n "$APP_NAME" ]]; then
    if [[ ! -d "apps/$APP_NAME" ]]; then
        echo "Error: App directory 'apps/$APP_NAME' does not exist" >&2
        exit 1
    fi
    note=$(restore_disabled_note "$APP_NAME")
    if [[ -n "$note" ]]; then
        echo "Nota: $note"
        echo
    fi
    restic snapshots --tag "app:$APP_NAME"
    exit 0
fi

APP_DIRS=()
while IFS= read -r -d '' dir; do
    APP_DIRS+=("$dir")
done < <(find apps -mindepth 1 -maxdepth 1 -type d -print0 | sort -z)

printf "%-16s %-20s %-9s %s\n" "APP" "ULTIMO BACKUP" "SNAPSHOT" "NOTE"
for app_dir in "${APP_DIRS[@]}"; do
    app_name=$(basename "$app_dir")
    json=$(restic snapshots --tag "app:$app_name" --json 2>/dev/null || echo '[]')
    read -r latest count < <(python3 - "$json" <<'PYEOF'
import json, sys
data = json.loads(sys.argv[1])
if not data:
    print("(nessuno) 0")
else:
    latest = max(data, key=lambda s: s["time"])
    print(f"{latest['time'][:19].replace('T', '_')} {len(data)}")
PYEOF
)
    printf "%-16s %-20s %-9s %s\n" "$app_name" "${latest//_/ }" "$count" "$(restore_disabled_note "$app_name")"
done
