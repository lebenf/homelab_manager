#!/usr/bin/env bash
set -euo pipefail

TOOL_REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Defaults
TARGET_DIR="$(pwd)"
RUNTIME=""
UPDATE_CORE=0
NON_INTERACTIVE=0
BASE_DOMAIN=""
ACME_EMAIL=""
SERVER_NAME=""
BACKUP_DEST=""
DEPLOY_MODE="compose"
NETWORK_NAME="homelab_net"

# Parse arguments
while [ $# -gt 0 ]; do
  case "$1" in
    --target-dir)
      TARGET_DIR="$2"
      shift 2
      ;;
    --runtime)
      RUNTIME="$2"
      shift 2
      ;;
    --update-core)
      UPDATE_CORE=1
      shift 1
      ;;
    --non-interactive)
      NON_INTERACTIVE=1
      shift 1
      ;;
    --base-domain)
      BASE_DOMAIN="$2"
      shift 2
      ;;
    --acme-email)
      ACME_EMAIL="$2"
      shift 2
      ;;
    --server-name)
      SERVER_NAME="$2"
      shift 2
      ;;
    --backup-dest)
      BACKUP_DEST="$2"
      shift 2
      ;;
    --mode)
      DEPLOY_MODE="$2"
      shift 2
      ;;
    --network)
      NETWORK_NAME="$2"
      shift 2
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

# Check prerequisites
check_prerequisites() {
  if [ -z "$RUNTIME" ]; then
    echo "Missing --runtime (podman|docker)" >&2
    exit 1
  fi

  case "$DEPLOY_MODE" in
    compose) ;;
    quadlet)
      if [ "$RUNTIME" != "podman" ]; then
        echo "--mode quadlet needs --runtime podman" >&2
        exit 1
      fi
      ;;
    *)
      echo "Invalid --mode '$DEPLOY_MODE' (compose|quadlet)" >&2
      exit 1
      ;;
  esac

  if ! [[ "$NETWORK_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; then
    echo "Invalid --network '$NETWORK_NAME'" >&2
    exit 1
  fi

  local missing_tools=()
  for tool in git curl "$RUNTIME"; do
    if ! command -v "$tool" >/dev/null 2>&1; then
      missing_tools+=("$tool")
    fi
  done

  if [ ${#missing_tools[@]} -gt 0 ]; then
    echo "Missing required tools: ${missing_tools[*]}" >&2
    exit 1
  fi
}

# Check ports
check_ports() {
  for port in 80 443; do
    if command -v ss >/dev/null 2>&1; then
      if ss -ltn 2>/dev/null | grep -qE "LISTEN.*:$port([^0-9]|$)"; then
        echo "Port $port is already in use." >&2
        exit 1
      fi
    fi
  done
}

# Run checks (an existing instance already owns its ports)
check_prerequisites
# HOMELAB_SKIP_PORT_CHECK=1 is for the e2e tests, which never start anything.
if [ "$UPDATE_CORE" = "0" ] && [ "${HOMELAB_SKIP_PORT_CHECK:-0}" != "1" ]; then
  check_ports
fi

# Interactive configuration helper
ask() {
  local prompt="$1"
  local varname="$2"

  # Return immediately if non-interactive or variable already set
  [ "$NON_INTERACTIVE" = "1" ] && return 0

  [ -n "${!varname:-}" ] && return 0

  # Read from stdin
  read -rp "$prompt: " value
  eval "$varname=\$value"
}

# Prompt for required configuration values
ask "Base domain (e.g. example.com)" BASE_DOMAIN
ask "Let's Encrypt account email" ACME_EMAIL
ask "Server name" SERVER_NAME
ask "Backup destination (leave empty to configure later)" BACKUP_DEST

# Validate required fields in non-interactive mode (not needed for --update-core,
# which never touches STATE.md/core-compose.yml)
if [ "$NON_INTERACTIVE" = "1" ] && [ "$UPDATE_CORE" = "0" ]; then
  missing_flags=()
  if [ -z "$BASE_DOMAIN" ]; then
    missing_flags+=("--base-domain")
  fi
  if [ -z "$ACME_EMAIL" ]; then
    missing_flags+=("--acme-email")
  fi
  if [ -z "$SERVER_NAME" ]; then
    missing_flags+=("--server-name")
  fi

  if [ ${#missing_flags[@]} -gt 0 ]; then
    echo "Missing required flags in non-interactive mode: ${missing_flags[*]}" >&2
    exit 1
  fi
fi

# Default backup destination if empty
if [ -z "$BACKUP_DEST" ]; then
  BACKUP_DEST="(non configurata)"
fi

# Generate the instance repository
if [ "$UPDATE_CORE" = "0" ] && [ -f "$TARGET_DIR/STATE.md" ]; then
  echo "STATE.md already exists in $TARGET_DIR — refusing to overwrite. Use --update-core to only refresh shared files." >&2
  exit 1
fi

# Create directory structure
mkdir -p "$TARGET_DIR/infra/traefik"
mkdir -p "$TARGET_DIR/infra/scripts"
mkdir -p "$TARGET_DIR/infra/templates/app-scripts"
mkdir -p "$TARGET_DIR/apps"

# Copy shared files from tool repo
cp "$TOOL_REPO_DIR/CLAUDE.md" "$TARGET_DIR/"
cp "$TOOL_REPO_DIR"/scripts/* "$TARGET_DIR/infra/scripts/"
cp "$TOOL_REPO_DIR/templates/app-scripts/"* "$TARGET_DIR/infra/templates/app-scripts/"

# Make copied scripts executable
chmod +x "$TARGET_DIR/infra/scripts"/*
chmod +x "$TARGET_DIR/infra/templates/app-scripts"/*

# If update-core, exit here (STATE.md, HISTORY.md, infra/core-compose.yml, infra/quadlet/, infra/env/, infra/traefik/traefik.yml, infra/.env and apps/ must be left untouched)
if [ "$UPDATE_CORE" = "1" ]; then
  echo "Updated core files in $TARGET_DIR"
  exit 0
fi

# Compute socket path based on runtime
if [ "$RUNTIME" = "podman" ]; then
  SOCKET_PATH="/run/user/$(id -u)/podman/podman.sock"
else
  SOCKET_PATH="/var/run/docker.sock"
fi

# Absolute path of the instance repo, written into the Quadlet files (they
# have no notion of a working directory)
INSTANCE_DIR="$(cd "$TARGET_DIR" && pwd)"

render() {
  sed -e "s|__CONTAINER_SOCKET__|$SOCKET_PATH|g" \
      -e "s|__NETWORK_NAME__|$NETWORK_NAME|g" \
      -e "s|__INSTANCE_DIR__|$INSTANCE_DIR|g" \
      -e "s|__ACME_EMAIL__|$ACME_EMAIL|g" \
      "$1" > "$2"
}

# Generate random password for Postgres
POSTGRES_ROOT_PASSWORD="$(openssl rand -hex 16)"

if [ "$DEPLOY_MODE" = "quadlet" ]; then
  mkdir -p "$TARGET_DIR/infra/quadlet" "$TARGET_DIR/infra/env"
  render "$TOOL_REPO_DIR/templates/quadlet/network.network.tmpl" \
    "$TARGET_DIR/infra/quadlet/$NETWORK_NAME.network"
  for tmpl in "$TOOL_REPO_DIR"/templates/quadlet/*.tmpl; do
    name="$(basename "$tmpl" .tmpl)"
    [ "$name" = "network.network" ] && continue
    render "$tmpl" "$TARGET_DIR/infra/quadlet/$name"
  done
  # Postgres reads its password from an env file, never from a unit file
  (umask 077 && echo "POSTGRES_PASSWORD=$POSTGRES_ROOT_PASSWORD" > "$TARGET_DIR/infra/env/postgres.env")
  CORE_DEFINITION='`infra/quadlet/`'
  APP_NETWORK_RULE="Ogni container di un'applicazione la usa con \`Network=$NETWORK_NAME.network\`."
  DEPLOY_MODE_NOTE='Le unità Quadlet stanno in `infra/quadlet/` e `apps/<app>/quadlet/`; `infra/scripts/quadlet-sync.sh` le copia in `~/.config/containers/systemd/`, che non si modifica a mano. I segreti stanno in file `EnvironmentFile=` non versionati.'
else
  render "$TOOL_REPO_DIR/templates/core-compose.yml.tmpl" "$TARGET_DIR/infra/core-compose.yml"
  CORE_DEFINITION='`infra/core-compose.yml`'
  APP_NETWORK_RULE="Ogni file compose di un'applicazione deve dichiararla come \`external: true\`."
  DEPLOY_MODE_NOTE='Ogni app ha il suo `apps/<app>/docker-compose.yml`.'
fi
render "$TOOL_REPO_DIR/templates/traefik.yml.tmpl" "$TARGET_DIR/infra/traefik/traefik.yml"

sed -e "s|__POSTGRES_ROOT_PASSWORD__|$POSTGRES_ROOT_PASSWORD|g" \
    -e "s|__CONTAINER_ENGINE__|$RUNTIME|g" \
    -e "s|__DEPLOY_MODE__|$DEPLOY_MODE|g" \
    "$TOOL_REPO_DIR/templates/env.tmpl" > "$TARGET_DIR/infra/.env"

# Render STATE.md
sed -e "s|__SERVER_NAME__|$SERVER_NAME|g" \
    -e "s|__BASE_DOMAIN__|$BASE_DOMAIN|g" \
    -e "s|__BACKUP_DESTINATION__|$BACKUP_DEST|g" \
    -e "s|__CONTAINER_ENGINE__|$RUNTIME|g" \
    -e "s|__DEPLOY_MODE__|$DEPLOY_MODE|g" \
    -e "s|__NETWORK_NAME__|$NETWORK_NAME|g" \
    -e "s|__CORE_DEFINITION__|$CORE_DEFINITION|g" \
    -e "s|__APP_NETWORK_RULE__|$APP_NETWORK_RULE|g" \
    -e "s|__DEPLOY_MODE_NOTE__|$DEPLOY_MODE_NOTE|g" \
    "$TOOL_REPO_DIR/templates/STATE.md.tmpl" > "$TARGET_DIR/STATE.md"

# Render HISTORY.md (no placeholders to substitute, just a copy)
cp "$TOOL_REPO_DIR/templates/HISTORY.md.tmpl" "$TARGET_DIR/HISTORY.md"

# Copy env.tmpl as .env.example
cp "$TOOL_REPO_DIR/templates/env.tmpl" "$TARGET_DIR/infra/.env.example"

# Create acme.json files with secure permissions
touch "$TARGET_DIR/infra/traefik/acme.json"
touch "$TARGET_DIR/infra/traefik/acme-staging.json"
chmod 600 "$TARGET_DIR/infra/traefik/acme.json"
chmod 600 "$TARGET_DIR/infra/traefik/acme-staging.json"

# Write .gitignore
cat > "$TARGET_DIR/.gitignore" << 'EOF'
.env
apps/*/.env
infra/.env
infra/env/
infra/traefik/acme.json
infra/traefik/acme-staging.json
EOF

# Print summary
echo "Instance repository generated at $TARGET_DIR"
if [ "$DEPLOY_MODE" = "quadlet" ]; then
  echo "Next steps (Podman rootless with Quadlet):"
  echo "  loginctl enable-linger $(id -un)"
  echo "  systemctl --user enable --now podman.socket   # Traefik's docker provider"
  echo "  $TARGET_DIR/infra/scripts/quadlet-sync.sh"
  echo "  systemctl --user start postgres.service redis.service traefik.service"
else
  echo "Next step: cd $TARGET_DIR/infra && $RUNTIME compose -f core-compose.yml up -d"
fi
