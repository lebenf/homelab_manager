#!/usr/bin/env bash
set -euo pipefail

# Copies the Quadlet files of this instance repo into the user's Quadlet
# directory (~/.config/containers/systemd by default), then reloads systemd.
# The repo is the source of truth: never edit the copies in place.
#
#   quadlet-sync.sh                    every file: infra/quadlet/ and apps/*/quadlet/
#   quadlet-sync.sh --core             only infra/quadlet/
#   quadlet-sync.sh --app <name>       only apps/<name>/quadlet/
#   quadlet-sync.sh --remove-app <name>  take an app's files out
#   --check   print what differs and exit 1 if anything does; writes nothing
#   --yes     apply without asking
#
# Before writing, every file of the repo is run through the Quadlet
# generator in dry-run mode: a typo fails here, not at the next boot.
#
# A full sync also removes the files it installed earlier and that are no
# longer in the repo. It never touches files it didn't install: those are
# listed as unmanaged.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib-runtime.sh
source "$SCRIPT_DIR/lib-runtime.sh"

QUADLET_BIN="${QUADLET_BIN:-/usr/libexec/podman/quadlet}"

# The diff goes to a terminal, a CI log or a transcript: never print a secret.
# On Environment= lines, the value of any variable whose name looks like a
# credential is replaced with ***. A changed secret still shows as a -/+ pair.
# Secrets belong in EnvironmentFile= files outside the repo; this is only the
# safety net for units that still carry them inline.
SECRET_NAME_RE='[A-Za-z0-9_]*(PASSWORD|PASSWD|PASS|SECRET|TOKEN|KEY|CONN|CREDENTIAL|DSN|URI|URL)[A-Za-z0-9_]*'
mask_secrets() {
  sed -E -e "/^[-+ ]Environment=/I {
    s/(\"${SECRET_NAME_RE}=)[^\"]*\"/\1***\"/Ig
    s/(^[-+ ]Environment=|[ ])(${SECRET_NAME_RE}=)[^ \"]+/\1\2***/Ig
  }"
}
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/homelab_manager"
MANIFEST="$STATE_DIR/quadlet-manifest-$(echo "$HOMELAB_ROOT" | tr '/' '_')"

SCOPE="all"
APP_NAME=""
CHECK=0
YES=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --core) SCOPE="core"; shift ;;
    --app) SCOPE="app"; APP_NAME="$2"; shift 2 ;;
    --remove-app) SCOPE="remove"; APP_NAME="$2"; shift 2 ;;
    --check) CHECK=1; shift ;;
    --yes) YES=1; shift ;;
    *)
      echo "Usage: $0 [--core | --app <name> | --remove-app <name>] [--check] [--yes]" >&2
      exit 1
      ;;
  esac
done

if [[ "$DEPLOY_MODE" != "quadlet" ]]; then
  echo "Error: this instance uses DEPLOY_MODE=$DEPLOY_MODE, not quadlet" >&2
  exit 1
fi

if [[ ( "$SCOPE" == "app" || "$SCOPE" == "remove" ) && ! -d "$(app_quadlet_dir "$APP_NAME")" ]]; then
  echo "Error: $(app_quadlet_dir "$APP_NAME") does not exist" >&2
  exit 1
fi

# Every Quadlet file of the repo, as "<file name>\t<path>".
all_repo_files() {
  find "$HOMELAB_ROOT/infra/quadlet" "$HOMELAB_ROOT/apps" \
    -type f -path '*quadlet/*' \
    \( -name '*.container' -o -name '*.volume' -o -name '*.network' \
       -o -name '*.pod' -o -name '*.kube' -o -name '*.image' -o -name '*.build' \) \
    -printf '%f\t%p\n' 2>/dev/null | sort
}

ALL_FILES="$(all_repo_files)"

in_repo() {
  awk -F'\t' -v n="$1" '$1 == n { found = 1 } END { exit !found }' <<< "$ALL_FILES"
}

# All files land in one flat directory: two apps can't both own "db.volume".
DUPLICATES="$(cut -f1 <<< "$ALL_FILES" | sort | uniq -d)"
if [[ -n "$DUPLICATES" ]]; then
  echo "Error: the same Quadlet file name is used more than once in the repo:" >&2
  while IFS= read -r name; do
    awk -F'\t' -v n="$name" '$1 == n { print "  " $2 }' <<< "$ALL_FILES" >&2
  done <<< "$DUPLICATES"
  exit 1
fi

# Dry-run the generator on the whole repo, so that references across apps
# (Network=<core>.network) resolve as they will once installed.
if [[ -x "$QUADLET_BIN" ]]; then
  VALIDATE_DIR="$(mktemp -d)"
  trap 'rm -rf "$VALIDATE_DIR"' EXIT
  while IFS=$'\t' read -r name path; do
    [[ -n "$name" ]] && cp "$path" "$VALIDATE_DIR/$name"
  done <<< "$ALL_FILES"
  if ! OUTPUT="$(QUADLET_UNIT_DIRS="$VALIDATE_DIR" "$QUADLET_BIN" -dryrun -user 2>&1 >/dev/null)"; then
    echo "Error: the Quadlet generator rejects the repo files:" >&2
    grep -v 'Loading source unit file' <<< "$OUTPUT" | sed "s|$VALIDATE_DIR/||g" >&2
    exit 1
  fi
else
  echo "Warning: $QUADLET_BIN not found, files not validated" >&2
fi

# Files this run is responsible for.
case "$SCOPE" in
  all) SELECTED="$ALL_FILES" ;;
  core) SELECTED="$(grep -F $'\t'"$HOMELAB_ROOT/infra/quadlet/" <<< "$ALL_FILES" || true)" ;;
  app|remove) SELECTED="$(grep -F $'\t'"$(app_quadlet_dir "$APP_NAME")/" <<< "$ALL_FILES" || true)" ;;
esac

MANAGED=""
[[ -f "$MANIFEST" ]] && MANAGED="$(sort -u "$MANIFEST")"

TO_WRITE=()
TO_REMOVE=()
if [[ "$SCOPE" == "remove" ]]; then
  while IFS=$'\t' read -r name _path; do
    [[ -n "$name" && -e "$QUADLET_DIR/$name" ]] && TO_REMOVE+=("$name")
  done <<< "$SELECTED"
else
  while IFS=$'\t' read -r name path; do
    [[ -n "$name" ]] || continue
    if ! cmp -s "$path" "$QUADLET_DIR/$name"; then
      TO_WRITE+=("$name"$'\t'"$path")
    fi
  done <<< "$SELECTED"
  if [[ "$SCOPE" == "all" ]]; then
    while IFS= read -r name; do
      [[ -n "$name" ]] || continue
      if ! in_repo "$name" && [[ -e "$QUADLET_DIR/$name" ]]; then
        TO_REMOVE+=("$name")
      fi
    done <<< "$MANAGED"
  fi
fi

for entry in "${TO_WRITE[@]+"${TO_WRITE[@]}"}"; do
  name="${entry%%$'\t'*}"
  path="${entry#*$'\t'}"
  if [[ -e "$QUADLET_DIR/$name" ]]; then
    echo "--- changed: $name"
    diff -u "$QUADLET_DIR/$name" "$path" --label "installed/$name" --label "repo/$name" | mask_secrets || true
  else
    echo "--- new: $name"
  fi
done
for name in "${TO_REMOVE[@]+"${TO_REMOVE[@]}"}"; do
  echo "--- remove: $name"
done

if [[ "$SCOPE" == "all" && -d "$QUADLET_DIR" ]]; then
  UNMANAGED=()
  for f in "$QUADLET_DIR"/*; do
    [[ -f "$f" ]] || continue
    name="$(basename "$f")"
    in_repo "$name" && continue
    grep -qx "$name" <<< "$MANAGED" && continue
    UNMANAGED+=("$name")
  done
  if [[ ${#UNMANAGED[@]} -gt 0 ]]; then
    echo "Not managed by this repo (left alone): ${UNMANAGED[*]}"
  fi
fi

if [[ ${#TO_WRITE[@]} -eq 0 && ${#TO_REMOVE[@]} -eq 0 ]]; then
  echo "Quadlet files already in sync."
  exit 0
fi

if [[ "$CHECK" -eq 1 ]]; then
  exit 1
fi

if [[ "$YES" -ne 1 ]]; then
  read -rp "Apply these changes to $QUADLET_DIR? [y/N] " CONFIRM
  if [[ "$CONFIRM" != "y" && "$CONFIRM" != "yes" ]]; then
    echo "Aborted." >&2
    exit 1
  fi
fi

mkdir -p "$QUADLET_DIR" "$STATE_DIR"
for entry in "${TO_WRITE[@]+"${TO_WRITE[@]}"}"; do
  name="${entry%%$'\t'*}"
  path="${entry#*$'\t'}"
  install -m 0644 "$path" "$QUADLET_DIR/$name"
done
for name in "${TO_REMOVE[@]+"${TO_REMOVE[@]}"}"; do
  rm -f "$QUADLET_DIR/$name"
done

# The manifest keeps every file this repo installed, so that a later full
# sync can tell "removed from the repo" from "never ours".
if [[ "$SCOPE" == "remove" ]]; then
  printf '%s\n' "$MANAGED" | grep -vxF -f <(cut -f1 <<< "$SELECTED") | sed '/^$/d' > "$MANIFEST.tmp" || true
else
  { printf '%s\n' "$MANAGED"; cut -f1 <<< "$SELECTED"; } | sed '/^$/d' | sort -u > "$MANIFEST.tmp"
  if [[ ${#TO_REMOVE[@]} -gt 0 ]]; then
    grep -vxF -f <(printf '%s\n' "${TO_REMOVE[@]}") "$MANIFEST.tmp" > "$MANIFEST.tmp2" || true
    mv "$MANIFEST.tmp2" "$MANIFEST.tmp"
  fi
fi
mv "$MANIFEST.tmp" "$MANIFEST"

if [[ "${HOMELAB_NO_SYSTEMCTL:-0}" != "1" ]]; then
  systemctl --user daemon-reload
fi

echo "Applied: ${#TO_WRITE[@]} written, ${#TO_REMOVE[@]} removed."
if [[ ${#TO_WRITE[@]} -gt 0 ]]; then
  echo "Running services keep the old definition until restarted (infra/scripts/app.sh <app> restart)."
fi
