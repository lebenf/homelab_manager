#!/usr/bin/env bash
# Sourced, never executed. Hides the difference between the two deploy
# modes an instance repo can use (DEPLOY_MODE in infra/.env):
#
#   compose  apps/<app>/docker-compose.yml, driven by "<engine> compose".
#   quadlet  apps/<app>/quadlet/*.{container,volume,network,pod}, copied into
#            the user's Quadlet directory by quadlet-sync.sh and run as
#            systemd --user services. Podman only.
#
# Every app/backup/restore script goes through these functions, so the
# compose commands live here once and the Quadlet ones next to them.
#
# HOMELAB_ROOT is the instance repo root. It defaults to two levels above
# this file (infra/scripts/), and can be preset by a caller that sources a
# copy of this library from somewhere else (restore-all.sh does).

LIB_RUNTIME_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOMELAB_ROOT="${HOMELAB_ROOT:-$(cd "$LIB_RUNTIME_DIR/../.." && pwd)}"

if [ -f "$HOMELAB_ROOT/infra/.env" ]; then
  set -a
  # shellcheck disable=SC1091
  source "$HOMELAB_ROOT/infra/.env"
  set +a
fi

ENGINE="${CONTAINER_ENGINE:-podman}"
DEPLOY_MODE="${DEPLOY_MODE:-compose}"
QUADLET_DIR="${QUADLET_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/containers/systemd}"
QUADLET_SYNC="${QUADLET_SYNC:-$LIB_RUNTIME_DIR/quadlet-sync.sh}"

case "$DEPLOY_MODE" in
  compose|quadlet) ;;
  *)
    echo "Error: DEPLOY_MODE='$DEPLOY_MODE' in infra/.env (expected compose or quadlet)" >&2
    exit 1
    ;;
esac

app_dir() {
  echo "$HOMELAB_ROOT/apps/$1"
}

app_compose_file() {
  echo "$HOMELAB_ROOT/apps/$1/docker-compose.yml"
}

app_quadlet_dir() {
  echo "$HOMELAB_ROOT/apps/$1/quadlet"
}

# The file that declares the app's labels: the compose file, or every
# Quadlet file of the app.
app_definition_files() {
  if [ "$DEPLOY_MODE" = "compose" ]; then
    app_compose_file "$1"
  else
    find "$(app_quadlet_dir "$1")" -maxdepth 1 -type f 2>/dev/null | sort
  fi
}

# systemd services an app runs: one per .container, one per .pod.
# Networks and volumes are started by Quadlet as dependencies.
quadlet_units_in() {
  local dir="$1" f
  [ -d "$dir" ] || return 0
  for f in "$dir"/*.container; do
    [ -e "$f" ] || continue
    basename "$f" .container | sed 's/$/.service/'
  done
  for f in "$dir"/*.pod; do
    [ -e "$f" ] || continue
    basename "$f" .pod | sed 's/$/-pod.service/'
  done
}

app_units() {
  quadlet_units_in "$(app_quadlet_dir "$1")"
}

core_units() {
  quadlet_units_in "$HOMELAB_ROOT/infra/quadlet"
}

# Substring match, the same check the scripts always did with grep on the
# compose file (e.g. homelab.backup=false).
app_has_label() {
  local app="$1" label="$2" f
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    if grep -q "$label" "$f" 2>/dev/null; then
      return 0
    fi
  done < <(app_definition_files "$app")
  return 1
}

# One line per volume to back up: <key>\t<real volume name>\t<excludes>.
# <key> names the staging tarball, <real volume name> is what the engine
# knows it as.
app_volumes() {
  if [ "$DEPLOY_MODE" = "compose" ]; then
    python3 "$LIB_RUNTIME_DIR/list-backup-volumes.py" "$(app_compose_file "$1")" "$1"
  else
    python3 "$LIB_RUNTIME_DIR/list-backup-volumes.py" "$(app_quadlet_dir "$1")" "$1"
  fi
}

systemctl_user() {
  systemctl --user "$@"
}

app_pull() {
  local app="$1"
  if [ "$DEPLOY_MODE" = "compose" ]; then
    "$ENGINE" compose -f "$(app_compose_file "$app")" pull
    return
  fi
  # Images built or loaded locally have no registry to pull from.
  local image
  while IFS= read -r image; do
    [ -n "$image" ] || continue
    case "$image" in
      localhost/*|*.build|*.image) continue ;;
    esac
    "$ENGINE" pull "$image"
  done < <(sed -n 's/^[[:space:]]*Image[[:space:]]*=[[:space:]]*//p' \
             "$(app_quadlet_dir "$app")"/*.container 2>/dev/null | sort -u)
}

app_up() {
  local app="$1"
  if [ "$DEPLOY_MODE" = "compose" ]; then
    "$ENGINE" compose -f "$(app_compose_file "$app")" up -d --build
    return
  fi
  "$QUADLET_SYNC" --app "$app" --yes
  local units
  mapfile -t units < <(app_units "$app")
  if [ ${#units[@]} -eq 0 ]; then
    echo "Error: no .container or .pod file in $(app_quadlet_dir "$app")" >&2
    return 1
  fi
  # restart, not start: after a changed unit file a running service has to
  # be replaced, and on a stopped one restart is the same as start.
  systemctl_user restart "${units[@]}"
}

app_down() {
  local app="$1"
  if [ "$DEPLOY_MODE" = "compose" ]; then
    "$ENGINE" compose -f "$(app_compose_file "$app")" down
    return
  fi
  local units
  mapfile -t units < <(app_units "$app")
  [ ${#units[@]} -eq 0 ] || systemctl_user stop "${units[@]}"
}

app_start() {
  local app="$1"
  if [ "$DEPLOY_MODE" = "compose" ]; then
    "$ENGINE" compose -f "$(app_compose_file "$app")" start
    return
  fi
  local units
  mapfile -t units < <(app_units "$app")
  systemctl_user start "${units[@]}"
}

app_stop() {
  local app="$1"
  if [ "$DEPLOY_MODE" = "compose" ]; then
    "$ENGINE" compose -f "$(app_compose_file "$app")" stop
    return
  fi
  app_down "$app"
}

app_restart() {
  local app="$1"
  if [ "$DEPLOY_MODE" = "compose" ]; then
    "$ENGINE" compose -f "$(app_compose_file "$app")" restart
    return
  fi
  local units
  mapfile -t units < <(app_units "$app")
  systemctl_user restart "${units[@]}"
}

app_ps() {
  local app="$1"
  if [ "$DEPLOY_MODE" = "compose" ]; then
    "$ENGINE" compose -f "$(app_compose_file "$app")" ps
    return
  fi
  local units
  mapfile -t units < <(app_units "$app")
  systemctl_user --no-pager --lines=0 status "${units[@]}" || true
}

app_is_running() {
  local app="$1"
  if [ "$DEPLOY_MODE" = "compose" ]; then
    "$ENGINE" compose -f "$(app_compose_file "$app")" ps | grep -q "Up\|running"
    return
  fi
  local units unit
  mapfile -t units < <(app_units "$app")
  [ ${#units[@]} -gt 0 ] || return 1
  for unit in "${units[@]}"; do
    systemctl_user is-active --quiet "$unit" || return 1
  done
}

app_logs() {
  local app="$1"
  shift
  if [ "$DEPLOY_MODE" = "compose" ]; then
    "$ENGINE" compose -f "$(app_compose_file "$app")" logs -f "$@"
    return
  fi
  local units unit args=()
  mapfile -t units < <(app_units "$app")
  for unit in "${units[@]}"; do
    args+=(-u "$unit")
  done
  journalctl --user -f "${args[@]}" "$@"
}

# Named volumes of the app go away; bind mounts are left alone, as
# "compose down -v" does.
app_remove_volumes() {
  local app="$1"
  if [ "$DEPLOY_MODE" = "compose" ]; then
    "$ENGINE" compose -f "$(app_compose_file "$app")" down -v
    return
  fi
  local key real _ex
  while IFS=$'\t' read -r key real _ex; do
    [ -n "$real" ] || continue
    systemctl_user stop "${key}-volume.service" 2>/dev/null || true
    "$ENGINE" volume rm --force "$real" >/dev/null 2>&1 || true
  done < <(LIST_ALL_VOLUMES=1 app_volumes "$app")
}

# Takes the app's unit files out of the Quadlet directory, so they don't
# come back at the next boot. Compose has nothing to undo.
app_uninstall() {
  local app="$1"
  [ "$DEPLOY_MODE" = "quadlet" ] || return 0
  "$QUADLET_SYNC" --remove-app "$app" --yes
}

core_up() {
  if [ "$DEPLOY_MODE" = "compose" ]; then
    "$ENGINE" compose -f "$HOMELAB_ROOT/infra/core-compose.yml" up -d
    return
  fi
  "$QUADLET_SYNC" --core --yes
  local units
  mapfile -t units < <(core_units)
  systemctl_user start "${units[@]}"
}
