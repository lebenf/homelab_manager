#!/usr/bin/env bash
set -euo pipefail

# install.sh never starts a container here: the 80/443 check is irrelevant
export HOMELAB_SKIP_PORT_CHECK=1

# install.sh --mode quadlet, quadlet-sync.sh and the app scripts, end to end
# against a disposable directory. Nothing reaches the real systemd or the
# real Quadlet directory: QUADLET_DIR and XDG_STATE_HOME point into the temp
# dir, and systemctl/journalctl/podman are stubs that log their arguments.

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
INSTANCE="$TMP_DIR/instance"
STUBS="$TMP_DIR/stubs"
LOG="$TMP_DIR/calls.log"

export QUADLET_DIR="$TMP_DIR/quadlet-installed"
export XDG_STATE_HOME="$TMP_DIR/state"
export HOMELAB_NO_SYSTEMCTL=1

fail() {
  echo "quadlet e2e FAILED: $1" >&2
  rm -rf "$TMP_DIR"
  exit 1
}

mkdir -p "$STUBS"
for tool in systemctl journalctl; do
  printf '#!/usr/bin/env bash\necho "%s $*" >> "%s"\n' "$tool" "$LOG" > "$STUBS/$tool"
  chmod +x "$STUBS/$tool"
done
# podman too: infra/.env says CONTAINER_ENGINE=podman, and no call made by
# the scripts under test may reach the real engine.
printf '#!/usr/bin/env bash\necho "podman $*" >> "%s"\n' "$LOG" > "$STUBS/podman"
chmod +x "$STUBS/podman"

"$ROOT/install.sh" --target-dir "$INSTANCE" --runtime podman --mode quadlet \
  --network labnet --non-interactive \
  --base-domain e2e.example --acme-email e2e@example.com --server-name e2e-quadlet \
  >/dev/null || fail "install.sh --mode quadlet exited non-zero"

for f in STATE.md HISTORY.md CLAUDE.md infra/.env infra/env/postgres.env \
         infra/quadlet/labnet.network infra/quadlet/postgres.container \
         infra/quadlet/postgres-data.volume infra/quadlet/redis.container \
         infra/quadlet/traefik.container infra/scripts/lib-runtime.sh \
         infra/scripts/quadlet-sync.sh; do
  test -f "$INSTANCE/$f" || fail "$f missing"
done
test ! -e "$INSTANCE/infra/core-compose.yml" || fail "core-compose.yml generated in quadlet mode"
grep -qx "DEPLOY_MODE=quadlet" "$INSTANCE/infra/.env" || fail "DEPLOY_MODE not written to infra/.env"
grep -q "^POSTGRES_PASSWORD=" "$INSTANCE/infra/env/postgres.env" || fail "postgres.env has no password"
[ "$(stat -c %a "$INSTANCE/infra/env/postgres.env")" = "600" ] || fail "postgres.env is not 0600"
grep -qx "infra/env/" "$INSTANCE/.gitignore" || fail "infra/env/ not ignored"
grep -q "PASSWORD" "$INSTANCE"/infra/quadlet/* && fail "a password ended up in a unit file"
grep -q "Network=labnet.network" "$INSTANCE/infra/quadlet/postgres.container" || fail "network name not rendered"
grep -q "EnvironmentFile=$INSTANCE/infra/env/postgres.env" "$INSTANCE/infra/quadlet/postgres.container" \
  || fail "instance dir not rendered"
grep -q "Network \`labnet\`" "$INSTANCE/STATE.md" || fail "STATE.md doesn't name the network"
if grep -rlE '__[A-Z][A-Z0-9_]*__' "$INSTANCE" | grep -v -E '(app-scripts/.*\.tmpl$|\.env\.example$)' >/dev/null; then
  fail "leftover __TOKEN__ placeholder"
fi

SYNC="$INSTANCE/infra/scripts/quadlet-sync.sh"
export PATH="$STUBS:$PATH"

# First sync: everything is new, --check reports it and writes nothing
if "$SYNC" --check >/dev/null; then fail "--check passed on an empty Quadlet dir"; fi
test ! -e "$QUADLET_DIR/postgres.container" || fail "--check wrote files"
"$SYNC" --yes >/dev/null || fail "first sync failed"
cmp -s "$INSTANCE/infra/quadlet/postgres.container" "$QUADLET_DIR/postgres.container" || fail "postgres.container not installed"
"$SYNC" --check >/dev/null || fail "--check still sees differences after a sync"

# An app with its own unit files
APP="$INSTANCE/apps/whoami"
mkdir -p "$APP/quadlet" "$APP/scripts"
cat > "$APP/quadlet/whoami.container" << 'EOF'
[Container]
Image=docker.io/traefik/whoami:latest
ContainerName=whoami
Network=labnet.network
Volume=whoami-data.volume:/data
EOF
cat > "$APP/quadlet/whoami-data.volume" << 'EOF'
[Volume]
VolumeName=whoami_data
EOF
cat > "$APP/quadlet/whoami-cache.volume" << 'EOF'
[Volume]
Label=homelab.backup-volume=false
EOF
for tmpl in "$INSTANCE"/infra/templates/app-scripts/*; do
  name="$(basename "$tmpl" .tmpl)"
  cp "$tmpl" "$APP/scripts/$name"
  chmod +x "$APP/scripts/$name"
done

VOLUMES="$(python3 "$INSTANCE/infra/scripts/list-backup-volumes.py" "$APP/quadlet" whoami)"
[ "$VOLUMES" = "whoami-data"$'\t'"whoami_data"$'\t' ] || fail "unexpected volume list: $VOLUMES"
ALL_VOLUMES="$(LIST_ALL_VOLUMES=1 python3 "$INSTANCE/infra/scripts/list-backup-volumes.py" "$APP/quadlet" whoami)"
grep -q "systemd-whoami-cache" <<< "$ALL_VOLUMES" || fail "LIST_ALL_VOLUMES misses the default Quadlet volume name"

: > "$LOG"
"$INSTANCE/infra/scripts/app.sh" whoami start >/dev/null || fail "app.sh start failed"
grep -qx "systemctl --user start whoami.service" "$LOG" || fail "start didn't reach systemctl: $(cat "$LOG")"

# app_up syncs only the app's files, then restarts its services
: > "$LOG"
bash -c "source '$INSTANCE/infra/scripts/lib-runtime.sh'; app_pull whoami; app_up whoami" >/dev/null \
  || fail "app_up failed"
test -f "$QUADLET_DIR/whoami.container" || fail "app_up didn't install the app's unit file"
grep -qx "podman pull docker.io/traefik/whoami:latest" "$LOG" || fail "app_pull didn't pull: $(cat "$LOG")"
grep -qx "systemctl --user restart whoami.service" "$LOG" || fail "app_up didn't restart: $(cat "$LOG")"

# A file nobody manages is reported and left in place
echo "[Container]" > "$QUADLET_DIR/handmade.container"
OUT="$("$SYNC" --check || true)"
grep -q "handmade.container" <<< "$OUT" || fail "unmanaged file not reported"

# The diff never prints a secret, on either side
printf 'Environment=DB_PASSWORD=installed-secret-1\n' >> "$QUADLET_DIR/whoami.container"
printf 'Environment="API_TOKEN=repo secret 2" MODE=dev\n' >> "$APP/quadlet/whoami.container"
OUT="$("$SYNC" --check || true)"
grep -q -e "installed-secret-1" -e "repo secret 2" <<< "$OUT" && fail "secret printed by --check"
grep -q '^-Environment=DB_PASSWORD=\*\*\*$' <<< "$OUT" || fail "masked removed line missing: $OUT"
grep -q '^+Environment="API_TOKEN=\*\*\*" MODE=dev$' <<< "$OUT" || fail "masked added line missing: $OUT"
sed -i '$d' "$APP/quadlet/whoami.container"
"$SYNC" --app whoami --yes >/dev/null || fail "sync after secret test failed"

# A file removed from the repo goes away at the next full sync, and only it
rm "$APP/quadlet/whoami-cache.volume"
"$SYNC" --yes >/dev/null || fail "pruning sync failed"
test ! -e "$QUADLET_DIR/whoami-cache.volume" || fail "removed file not pruned"
test -e "$QUADLET_DIR/handmade.container" || fail "unmanaged file deleted"

# Two apps can't own the same file name
mkdir -p "$INSTANCE/apps/other/quadlet"
cp "$APP/quadlet/whoami-data.volume" "$INSTANCE/apps/other/quadlet/"
if "$SYNC" --check >/dev/null 2>&1; then fail "duplicate file name accepted"; fi
rm -rf "$INSTANCE/apps/other"

# The generator rejects a broken file before anything is written
if [ -x /usr/libexec/podman/quadlet ]; then
  printf '[Container]\nImage=docker.io/library/alpine\nNoSuchKey=1\n' > "$APP/quadlet/whoami-broken.container"
  if "$SYNC" --yes >/dev/null 2>&1; then fail "invalid unit file accepted"; fi
  test ! -e "$QUADLET_DIR/whoami-broken.container" || fail "invalid unit file installed"
  rm "$APP/quadlet/whoami-broken.container"
fi

# remove.sh stops the app and takes its files out
: > "$LOG"
"$APP/scripts/remove.sh" --yes >/dev/null || fail "remove.sh failed"
grep -qx "systemctl --user stop whoami.service" "$LOG" || fail "remove didn't stop the service"
test ! -e "$QUADLET_DIR/whoami.container" || fail "remove left the unit file installed"
test -e "$QUADLET_DIR/postgres.container" || fail "remove touched core files"

rm -rf "$TMP_DIR"
echo "quadlet e2e OK"
