#!/usr/bin/env bash
set -uo pipefail

fail=0

# Validate all *.sh files (exclude .venv/ and .git/)
while IFS= read -r -d '' file; do
    if ! bash -n "$file" 2>/dev/null; then
        echo "Syntax error in: $file"
        fail=1
    fi
done < <(find . -path './.venv' -prune -o -path './.git' -prune -o -name '*.sh' -type f -print0 2>/dev/null)

# Validate all *compose*.yml* files (exclude .venv/)
while IFS= read -r -d '' file; do
    # For .tmpl files, substitute placeholders before validation
    if [[ "$file" == *.tmpl ]]; then
        # Create a temporary file for validation
        tmpfile=$(mktemp)
        # Substitute __CONTAINER_SOCKET__ placeholder
        sed -e "s|__CONTAINER_SOCKET__|/var/run/docker.sock|g" \
            -e "s|__NETWORK_NAME__|homelab_net|g" "$file" > "$tmpfile"
        # Set environment variables needed for template validation
        export POSTGRES_ROOT_PASSWORD="${POSTGRES_ROOT_PASSWORD:-placeholder-password}"
        export CONTAINER_SOCKET="${CONTAINER_SOCKET:-/var/run/docker.sock}"
        if ! "${CONTAINER_ENGINE:-podman}" compose -f "$tmpfile" config >/dev/null 2>&1; then
            echo "Compose validation error in: $file"
            rm -f "$tmpfile"
            fail=1
        fi
        rm -f "$tmpfile"
    else
        # Set environment variables needed for template validation
        export POSTGRES_ROOT_PASSWORD="${POSTGRES_ROOT_PASSWORD:-placeholder-password}"
        export CONTAINER_SOCKET="${CONTAINER_SOCKET:-/var/run/docker.sock}"
        if ! "${CONTAINER_ENGINE:-podman}" compose -f "$file" config >/dev/null 2>&1; then
            echo "Compose validation error in: $file"
            fail=1
        fi
    fi
done < <(find . -path './.venv' -prune -o -name '*compose*.yml*' -type f -print0 2>/dev/null)

# Validate templates/traefik.yml.tmpl if it exists
if [ -f "templates/traefik.yml.tmpl" ]; then
    if ! .venv/bin/python -c "import yaml; yaml.safe_load(open('templates/traefik.yml.tmpl'))" 2>/dev/null; then
        echo "YAML validation error in: templates/traefik.yml.tmpl"
        fail=1
    fi
fi

# Validate the Quadlet templates with Podman's own generator, rendered the
# way install.sh renders them
QUADLET_BIN="${QUADLET_BIN:-/usr/libexec/podman/quadlet}"
if [ -d templates/quadlet ]; then
    if [ -x "$QUADLET_BIN" ]; then
        qdir=$(mktemp -d)
        for tmpl in templates/quadlet/*.tmpl; do
            name=$(basename "$tmpl" .tmpl)
            [ "$name" = "network.network" ] && name="homelab_net.network"
            sed -e "s|__CONTAINER_SOCKET__|/run/user/1000/podman/podman.sock|g" \
                -e "s|__NETWORK_NAME__|homelab_net|g" \
                -e "s|__INSTANCE_DIR__|/srv/homelab|g" "$tmpl" > "$qdir/$name"
        done
        if ! out=$(QUADLET_UNIT_DIRS="$qdir" "$QUADLET_BIN" -dryrun -user 2>&1 >/dev/null); then
            echo "Quadlet validation error in templates/quadlet:"
            grep -v 'Loading source unit file' <<< "$out"
            fail=1
        fi
        rm -rf "$qdir"
    else
        echo "Skipping Quadlet validation: $QUADLET_BIN not found"
    fi
fi

exit $fail
