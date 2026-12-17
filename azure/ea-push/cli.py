"""Run one export run by hand, or on a schedule: python cli.py --account <acct> --container <c> [--manifest <path>]

Without --manifest it picks the newest finished run under --prefix. Same code path as the Function.
"""

import argparse
import json
import logging
import os

from azure_io import allowed_subscriptions, build_clients
from splitter import is_run_trigger, process_manifest


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--account", required=True, help="Customer storage account holding the export")
    p.add_argument("--container", required=True)
    p.add_argument("--manifest", help="Blob path of the run's manifest.json, or of an unpartitioned export CSV")
    p.add_argument("--prefix", default="", help="Export root folder, used to find the newest manifest")
    args = p.parse_args()
    logging.basicConfig(level=logging.INFO)

    source, dest = build_clients(args.account, args.container)
    manifest = args.manifest
    if not manifest:
        manifests = [n for n in source.list(args.prefix) if is_run_trigger(n)]
        if not manifests:
            raise SystemExit(f"No finished export run under {args.prefix!r}")
        manifest = max(manifests, key=source.modified)
    summary = process_manifest(
        source, dest,
        tenant=os.environ["CUSTOMER_TENANT_ID"].lower(),
        manifest_name=manifest,
        source_modified=source.modified(manifest),
        allowed_subscriptions=allowed_subscriptions(),
    )
    print(json.dumps(summary, indent=2))


if __name__ == "__main__":
    main()
