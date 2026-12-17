"""Process one export run by hand, or on a schedule: python cli.py [--trigger <blob path>]

Reads the same settings as the Function from the environment. Without --trigger it picks the
newest finished run under SOURCE_PREFIX.
"""

import argparse
import json
import logging
import os

from azure_io import build_clients, load_config
from splitter import is_run_trigger, process_manifest


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--trigger", help="Blob path of the run's manifest.json, or of an unpartitioned export CSV")
    args = p.parse_args()
    logging.basicConfig(level=logging.INFO)
    logging.getLogger("azure").setLevel(logging.WARNING)

    cfg = load_config()
    source, dest = build_clients(os.environ["SOURCE_ACCOUNT"], os.environ["SOURCE_CONTAINER"])
    trigger = args.trigger
    if not trigger:
        runs = [n for n in source.list(cfg.source_prefix) if is_run_trigger(n, cfg.source_prefix)]
        if not runs:
            raise SystemExit(f"No finished export run under {cfg.source_prefix!r}")
        trigger = max(runs, key=source.modified)
    elif not is_run_trigger(trigger, cfg.source_prefix):
        raise SystemExit(f"{trigger} is not a finished run under {cfg.source_prefix!r}")
    print(json.dumps(process_manifest(source, dest, cfg, trigger, source.modified(trigger)), indent=2))


if __name__ == "__main__":
    main()
