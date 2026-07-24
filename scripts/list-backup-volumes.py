#!/usr/bin/env python3
import sys

import yaml


def main() -> None:
    compose_file = sys.argv[1]
    with open(compose_file) as f:
        data = yaml.safe_load(f) or {}

    for name, cfg in (data.get("volumes") or {}).items():
        cfg = cfg or {}
        labels = cfg.get("labels") or []
        if isinstance(labels, dict):
            labels = [f"{k}={v}" for k, v in labels.items()]
        if "homelab.backup-volume=false" in labels:
            continue
        exclude = ""
        for label in labels:
            if label.startswith("homelab.backup-exclude="):
                exclude = label.split("=", 1)[1]
                break
        print(f"{name}\t{exclude}")


if __name__ == "__main__":
    main()
