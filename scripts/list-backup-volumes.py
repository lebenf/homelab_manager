#!/usr/bin/env python3
"""List the named volumes of one app that the backup has to cover.

Usage: list-backup-volumes.py <compose file | quadlet dir> <app name>

Prints one line per volume: <key>\t<real volume name>\t<excludes>.
<key> names the staging tarball (<app>__<key>.tar.gz); <real volume name>
is the name the container engine knows the volume by.

Volumes labeled homelab.backup-volume=false are left out (scratch or
rebuildable caches), unless LIST_ALL_VOLUMES=1 is set: removing an app
needs every volume, not only the backed-up ones.
homelab.backup-exclude=<path[,path...]> lists rebuildable subpaths to skip.
"""
import os
import sys
from pathlib import Path


def volume_line(key, real, labels, list_all):
    if "homelab.backup-volume=false" in labels and not list_all:
        return None
    exclude = ""
    for label in labels:
        if label.startswith("homelab.backup-exclude="):
            exclude = label.split("=", 1)[1]
            break
    return f"{key}\t{real}\t{exclude}"


def from_compose(compose_file, app_name, list_all):
    import yaml

    with open(compose_file) as f:
        data = yaml.safe_load(f) or {}

    for name, cfg in (data.get("volumes") or {}).items():
        cfg = cfg or {}
        labels = cfg.get("labels") or []
        if isinstance(labels, dict):
            labels = [f"{k}={v}" for k, v in labels.items()]
        real = cfg.get("name") or f"{app_name}_{name}"
        line = volume_line(name, real, labels, list_all)
        if line:
            print(line)


def unit_section(path, section):
    """Key/value pairs of one [section] of a systemd-style unit file."""
    pairs = []
    current = None
    for raw in path.read_text().splitlines():
        line = raw.strip()
        if not line or line.startswith(("#", ";")):
            continue
        if line.startswith("[") and line.endswith("]"):
            current = line[1:-1]
            continue
        if current == section and "=" in line:
            key, value = line.split("=", 1)
            pairs.append((key.strip(), value.strip()))
    return pairs


def from_quadlet(quadlet_dir, list_all):
    # Quadlet names a volume "systemd-<file name>" unless VolumeName= says
    # otherwise.
    for path in sorted(Path(quadlet_dir).glob("*.volume")):
        pairs = unit_section(path, "Volume")
        key = path.stem
        real = next((v for k, v in pairs if k == "VolumeName"), f"systemd-{key}")
        labels = [v for k, v in pairs if k == "Label"]
        line = volume_line(key, real, labels, list_all)
        if line:
            print(line)


def main() -> None:
    target = sys.argv[1]
    app_name = sys.argv[2] if len(sys.argv) > 2 else Path(target).parent.name
    list_all = os.environ.get("LIST_ALL_VOLUMES") == "1"
    if os.path.isdir(target):
        from_quadlet(target, list_all)
    elif os.path.exists(target):
        from_compose(target, app_name, list_all)


if __name__ == "__main__":
    main()
