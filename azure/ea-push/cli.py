"""Process one export run by hand, or on a schedule: python cli.py [--trigger <blob path>]

Reads the same settings as the Function from the environment. Without --trigger it processes the
newest finished run of each month under SOURCE_PREFIX and FOCUS_SOURCE_PREFIX, so a previous month's final export is not missed.
"""

import argparse
import json
import logging
import os

from azure_io import build_clients, load_configs
from splitter import Config, Source, config_for, latest_runs_per_month, process_manifest


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--trigger", help="Blob path of the run's manifest.json, or of an unpartitioned export CSV")
    args = p.parse_args()
    logging.basicConfig(level=logging.INFO)
    logging.getLogger("azure").setLevel(logging.WARNING)

    configs = load_configs()
    source, dest = build_clients(os.environ["SOURCE_ACCOUNT"], os.environ["SOURCE_CONTAINER"])
    if args.trigger:
        cfg = config_for(configs, args.trigger)
        if cfg is None:
            raise SystemExit(f"{args.trigger} is not a finished run under {[c.source_prefix for c in configs]}")
        run_all(source, dest, [(cfg, args.trigger)])
    else:
        run_all(source, dest, scheduled_runs(source, configs))


def scheduled_runs(source: Source, configs: list[Config]) -> list[tuple[Config, str]]:
    """(export, trigger) of each month's newest finished run, for every configured export."""
    runs, empty = [], []
    for cfg in configs:
        triggers = latest_runs_per_month(source.list(cfg.source_prefix), source.modified, cfg.source_prefix)
        runs += [(cfg, t) for t in triggers]
        if not triggers:
            empty.append(cfg.source_prefix)
    if not runs:
        raise SystemExit(f"No finished export run under {empty}")
    if empty:
        logging.error("No finished export run under %s", empty)
    return runs


def run_all(source: Source, dest, runs: list[tuple[Config, str]]) -> None:
    """Process every run even if one fails, then exit non-zero so the scheduler reports it."""
    failed = []
    for cfg, trigger in runs:
        try:
            print(json.dumps(process_manifest(source, dest, cfg, trigger, source.modified(trigger)), indent=2))
        except Exception:
            logging.exception("Failed: %s", trigger)
            failed.append(trigger)
    if failed:
        raise SystemExit(f"{len(failed)} run(s) failed: {failed}")


if __name__ == "__main__":
    main()
