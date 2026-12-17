"""Event Grid (BlobCreated) trigger: runs once a run is complete (manifest.json, or an unpartitioned single CSV)."""

import logging
import os
import re

import azure.functions as func

from azure_io import allowed_subscriptions, build_clients
from splitter import is_run_trigger, process_manifest

app = func.FunctionApp()

# /blobServices/default/containers/<container>/blobs/<path>
_SUBJECT_RE = re.compile(r"^/blobServices/default/containers/([^/]+)/blobs/(.+)$")
_ACCOUNT_RE = re.compile(r"/storageAccounts/([a-z0-9]{3,24})$")


@app.event_grid_trigger(arg_name="event")
def on_export_blob(event: func.EventGridEvent) -> None:
    m = _SUBJECT_RE.match(event.subject or "")
    if not m or not is_run_trigger(m.group(2)):
        return  # partitioned data parts fire too; only the manifest means that run is complete
    container, manifest_name = m.group(1), m.group(2)
    if container != os.environ["SOURCE_CONTAINER"]:
        logging.info("Ignoring manifest in container %s", container)
        return
    acct = _ACCOUNT_RE.search(event.topic or "")
    if not acct:
        raise ValueError(f"No storage account in topic {event.topic!r}")

    source, dest = build_clients(acct.group(1), container)
    summary = process_manifest(
        source, dest,
        tenant=os.environ["CUSTOMER_TENANT_ID"].lower(),
        manifest_name=manifest_name,
        source_modified=source.modified(manifest_name),
        allowed_subscriptions=allowed_subscriptions(),
    )
    logging.info("Published %s", summary)
