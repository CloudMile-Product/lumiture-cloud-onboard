"""Event Grid (BlobCreated) trigger: runs once a run is complete (manifest.json, or an unpartitioned single CSV)."""

import logging
import os
import re

import azure.functions as func

from azure_io import build_clients, load_configs
from splitter import Config, config_for, process_manifest

app = func.FunctionApp()

# /blobServices/default/containers/<container>/blobs/<path>
_SUBJECT_RE = re.compile(r"^/blobServices/default/containers/([^/]+)/blobs/(.+)$")
_ACCOUNT_RE = re.compile(r"/storageAccounts/([a-z0-9]{3,24})$", re.IGNORECASE)


def target_of(event: func.EventGridEvent, source_account: str, source_container: str,
              configs: list[Config]) -> tuple[Config, str] | None:
    """The export and the blob to process, or None when the event is not a finished run of a configured export."""
    m = _SUBJECT_RE.match(event.subject or "")
    acct = _ACCOUNT_RE.search(event.topic or "")
    if not m or not acct:
        logging.warning("Ignoring event with unexpected subject/topic: %s %s", event.subject, event.topic)
        return None
    if acct.group(1).lower() != source_account.lower() or m.group(1).lower() != source_container.lower():
        logging.warning("Ignoring event from %s/%s: not the configured export", acct.group(1), m.group(1))
        return None
    data = event.get_json() if hasattr(event, "get_json") else {}
    if isinstance(data, dict) and data.get("api") == "CreateFile":
        return None  # hierarchical namespace: the empty file before its data; FlushWithClose follows
    blob = m.group(2)
    cfg = config_for(configs, blob)
    if cfg is None:
        # Data parts land here too; a wrong SOURCE_PREFIX shows up as only these lines.
        logging.info("Not a finished run under %s: %s", [c.source_prefix for c in configs], blob)
        return None
    return cfg, blob


@app.event_grid_trigger(arg_name="event")
def on_export_blob(event: func.EventGridEvent) -> None:
    configs = load_configs()
    account, container = os.environ["SOURCE_ACCOUNT"], os.environ["SOURCE_CONTAINER"]
    target = target_of(event, account, container, configs)
    if target is None:
        return
    cfg, blob = target
    source, dest = build_clients(account, container)
    # LockBusy, PointerConflict and every other failure raise, so Event Grid redelivers with backoff.
    process_manifest(source, dest, cfg, blob, source.modified(blob))
