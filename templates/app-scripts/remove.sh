#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_NAME="$(basename "$(cd "$SCRIPT_DIR/.." && pwd)")"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/../../../infra/scripts/lib-runtime.sh"

# Parse flags
YES=false
WITH_DATA=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --yes)
      YES=true
      shift
      ;;
    --with-data)
      WITH_DATA=true
      shift
      ;;
    *)
      echo "Usage: $0 [--yes] [--with-data]" >&2
      exit 1
      ;;
  esac
done

# Confirmation prompt unless --yes is given
if [[ "$YES" != "true" ]]; then
  read -rp "This will remove the app containers. Continue? [y/N] " CONFIRM
  if [[ "$CONFIRM" != "y" && "$CONFIRM" != "yes" ]]; then
    echo "Aborted." >&2
    exit 1
  fi
fi

# Stop and remove containers
app_down "$APP_NAME"

# Remove volumes if --with-data is given
if [[ "$WITH_DATA" == "true" ]]; then
  app_remove_volumes "$APP_NAME"
fi

# quadlet: take the unit files out, or the app comes back at the next boot
app_uninstall "$APP_NAME"
