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
        process_manifest_and_print(source, dest, cfg, args.trigger)
    else:
        run_scheduled(source, dest, configs)


def run_scheduled(source: Source, dest, configs: list[Config]) -> None:
    """Newest finished run of each month, for every configured export. One failing export or run does not stop
    the others; any failure, or an export with no runs, makes the exit code non-zero so the scheduler reports it."""
    failed = []
    for cfg in configs:
        try:
            triggers = latest_runs_per_month(source.list(cfg.source_prefix), source.modified, cfg.source_prefix)
        except Exception:
            logging.exception("Could not list %s", cfg.source_prefix)
            failed.append(cfg.source_prefix)
            continue
        if not triggers:
            logging.error("No finished export run under %r", cfg.source_prefix)
            failed.append(cfg.source_prefix)
        for trigger in triggers:
            try:
                process_manifest_and_print(source, dest, cfg, trigger)
            except Exception:
                logging.exception("Failed: %s", trigger)
                failed.append(trigger)
    if failed:
        raise SystemExit(f"Failed, or no finished export run: {failed}")


def process_manifest_and_print(source: Source, dest, cfg: Config, trigger: str) -> None:
    print(json.dumps(process_manifest(source, dest, cfg, trigger, source.modified(trigger)), indent=2))


if __name__ == "__main__":
    main()
