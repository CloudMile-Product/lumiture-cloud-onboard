"""Process one export run by hand, or on a schedule: python cli.py [--trigger <blob path>]

Reads the same settings as the Function from the environment. Without --trigger it processes the
newest finished run of each month under SOURCE_PREFIX, so a previous month's final export is not missed.
"""

import argparse
import json
import logging
import os

from azure_io import build_clients, load_config
from splitter import is_run_trigger, latest_runs_per_month, process_manifest


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--trigger", help="Blob path of the run's manifest.json, or of an unpartitioned export CSV")
    args = p.parse_args()
    logging.basicConfig(level=logging.INFO)
    logging.getLogger("azure").setLevel(logging.WARNING)

    cfg = load_config()
    source, dest = build_clients(os.environ["SOURCE_ACCOUNT"], os.environ["SOURCE_CONTAINER"])
    if args.trigger:
        if not is_run_trigger(args.trigger, cfg.source_prefix):
            raise SystemExit(f"{args.trigger} is not a finished run under {cfg.source_prefix!r}")
        triggers = [args.trigger]
    else:
        triggers = latest_runs_per_month(source.list(cfg.source_prefix), source.modified, cfg.source_prefix)
        if not triggers:
            raise SystemExit(f"No finished export run under {cfg.source_prefix!r}")
    for trigger in triggers:
        print(json.dumps(process_manifest(source, dest, cfg, trigger, source.modified(trigger)), indent=2))

if __name__ == "__main__":
    main()
