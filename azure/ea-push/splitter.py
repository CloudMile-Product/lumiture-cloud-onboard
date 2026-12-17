"""Split an Azure Cost Management export run by subscription and publish it to LumiTure's Blob container.

Destination contract (what LumiTure's loader reads), per tenant T, subscription S, month YYYYMM:
  T/S/YYYYMM/_generations/daily-actual-cost/<G>/daily-actual-cost_part_0000.csv.gz   (all parts first)
  T/S/YYYYMM/daily-actual-cost/_current.json                                       (written last)
"""

from __future__ import annotations

import csv
import gzip
import hashlib
import io
import json
import logging
import os
import re
import tempfile
from dataclasses import dataclass, field
from datetime import datetime, timezone
from typing import Iterable, Iterator, Protocol

log = logging.getLogger("ea_export_push")

COST_TYPE = "daily-actual-cost"
POINTER = "_current.json"
GENERATIONS = "_generations"
ROWS_PER_PART = 500_000
SUBSCRIPTION_HEADERS = ("subscriptionid", "subscriptionguid")
_MONTH_FOLDER_RE = re.compile(r"(?:^|/)(\d{4})(\d{2})\d{2}-\d{8}(?:/|$)")
_GUID_RE = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
# Mirrors the part-path pattern LumiTure's loader accepts.
_GENERATION_RE = re.compile(r"^[0-9A-Za-z-]+$")


class Destination(Protocol):
    def upload(self, name: str, data: bytes, overwrite: bool = True) -> None: ...
    def read(self, name: str) -> bytes | None: ...


class Source(Protocol):
    def list(self, prefix: str) -> list[str]: ...
    def open(self, name: str) -> io.BufferedIOBase: ...


@dataclass
class RunInfo:
    manifest_name: str
    month: str  # YYYYMM
    parts: list[str]
    generation: str
    source_modified: str  # ISO time of the manifest, for out-of-order protection
    expected_rows: int | None = None  # manifest dataRowCount, checked before anything is published


@dataclass
class SplitResult:
    files: dict[str, list[str]] = field(default_factory=dict)  # subscription -> local part paths
    rows: dict[str, int] = field(default_factory=dict)
    rows_without_subscription: int = 0


def month_of(path: str) -> str | None:
    """YYYYMM from the export's YYYYMMDD-YYYYMMDD run folder."""
    m = _MONTH_FOLDER_RE.search(path)
    return f"{m.group(1)}{m.group(2)}" if m else None


def generation_for(manifest_name: str, source_modified: str) -> str:
    """Same source run -> same generation, so a redelivered event republishes identically."""
    return hashlib.sha256(f"{manifest_name}|{source_modified}".encode()).hexdigest()[:20]


def is_run_trigger(blob_name: str) -> bool:
    """A blob that marks a complete run: a partitioned run's manifest.json, or an unpartitioned
    export's single CSV written straight into the YYYYMMDD-YYYYMMDD folder."""
    if blob_name.endswith("/manifest.json"):
        return True
    folder, _, file = blob_name.rpartition("/")
    return file.lower().endswith((".csv", ".csv.gz")) and bool(re.search(r"(?:^|/)\d{8}-\d{8}$", folder))


def describe_run(source: Source, trigger_name: str, source_modified: str) -> RunInfo:
    """The parts of one finished run. Azure writes manifest.json after every data part."""
    month = month_of(trigger_name)
    if not month:
        raise ValueError(f"No YYYYMMDD-YYYYMMDD folder in {trigger_name}")
    generation = generation_for(trigger_name, source_modified)
    if not trigger_name.endswith("/manifest.json"):
        return RunInfo(trigger_name, month, [trigger_name], generation, source_modified)

    run_dir = trigger_name.rsplit("/", 1)[0] + "/"
    listed = sorted(
        n for n in source.list(run_dir)
        if n.rsplit("/", 1)[0] + "/" == run_dir and n.lower().endswith((".csv", ".csv.gz"))
    )
    declared, expected_rows = _read_manifest(source, trigger_name)
    if declared is not None:
        missing = sorted(set(declared) - set(listed))
        if missing:
            raise ValueError(f"Manifest lists parts that are not present: {missing}")
        parts = sorted(declared)
    else:
        parts = listed
    if not parts:
        raise ValueError(f"No CSV parts next to {trigger_name}")
    return RunInfo(trigger_name, month, parts, generation, source_modified, expected_rows)


def _read_manifest(source: Source, manifest_name: str) -> tuple[list[str] | None, int | None]:
    """(part names, total dataRowCount) the manifest declares; None for what it does not carry."""
    try:
        with source.open(manifest_name) as fh:
            manifest = json.load(fh)
        blobs = manifest.get("blobs") or []
        names = [b["blobName"] for b in blobs]
    except (KeyError, TypeError, ValueError, AttributeError):
        log.warning("Manifest %s is not in the expected shape; using the folder listing", manifest_name)
        return None, None
    rows = manifest.get("dataRowCount")
    if not isinstance(rows, int):
        counts = [b.get("dataRowCount") for b in blobs]
        rows = sum(counts) if counts and all(isinstance(c, int) for c in counts) else None
    # blobName is container-relative; keep the run-relative tail in case a prefix differs.
    run_dir = manifest_name.rsplit("/", 1)[0]
    return ([run_dir + "/" + n.rsplit("/", 1)[-1] for n in names] or None), rows


def _text_rows(raw: io.BufferedIOBase, name: str) -> Iterator[list[str]]:
    stream = gzip.GzipFile(fileobj=raw, mode="rb") if name.lower().endswith(".gz") else raw
    text = io.TextIOWrapper(stream, encoding="utf-8-sig", newline="")
    yield from csv.reader(text)


class _PartWriter:
    def __init__(self, workdir: str, subscription: str, header: list[str]):
        self.workdir, self.subscription, self.header = workdir, subscription, header
        self.paths: list[str] = []
        self.rows_in_part = 0
        self.rows = 0
        self._fh = None
        self._writer = None

    def _roll(self) -> None:
        self.close()
        path = os.path.join(self.workdir, f"{self.subscription}_{len(self.paths):04d}.csv.gz")
        self._fh = io.TextIOWrapper(gzip.open(path, "wb"), encoding="utf-8", newline="")
        self._writer = csv.writer(self._fh)
        self._writer.writerow(self.header)
        self.paths.append(path)
        self.rows_in_part = 0

    def write(self, row: list[str]) -> None:
        if self._writer is None or self.rows_in_part >= ROWS_PER_PART:
            self._roll()
        self._writer.writerow(row)
        self.rows_in_part += 1
        self.rows += 1

    def close(self) -> None:
        if self._fh is not None:
            self._fh.close()
            self._fh = self._writer = None


def split_run(source: Source, parts: Iterable[str], workdir: str) -> SplitResult:
    """Stream every part once; write one gzip CSV set per subscription, same header as the source."""
    writers: dict[str, _PartWriter] = {}
    result = SplitResult()
    header: list[str] | None = None
    sub_idx = -1
    try:
        for name in parts:
            with source.open(name) as raw:
                rows = _text_rows(raw, name)
                part_header = next(rows, None)
                if part_header is None:
                    continue
                if header is None:
                    header = part_header
                    lowered = [h.strip().lower() for h in header]
                    sub_idx = next((lowered.index(h) for h in SUBSCRIPTION_HEADERS if h in lowered), -1)
                    if sub_idx < 0:
                        raise ValueError(f"No SubscriptionId column in {name}: {header[:10]}...")
                elif part_header != header:
                    raise ValueError(f"Header of {name} differs from the first part")
                for row in rows:
                    if not row:
                        continue
                    sub = row[sub_idx].strip().lower() if sub_idx < len(row) else ""
                    if not _GUID_RE.match(sub):
                        result.rows_without_subscription += 1
                        continue
                    w = writers.get(sub)
                    if w is None:
                        w = writers[sub] = _PartWriter(workdir, sub, header)
                    w.write(row)
    finally:
        for w in writers.values():
            w.close()
    for sub, w in writers.items():
        result.files[sub] = w.paths
        result.rows[sub] = w.rows
    return result


def destination_paths(tenant: str, sub: str, month: str, generation: str, count: int) -> tuple[list[str], str]:
    if not _GENERATION_RE.match(generation):
        raise ValueError(f"Generation {generation!r} must be letters, digits and hyphens")
    base = f"{tenant}/{sub}/{month}"
    parts = [
        f"{base}/{GENERATIONS}/{COST_TYPE}/{generation}/{COST_TYPE}_part_{i:04d}.csv.gz"
        for i in range(count)
    ]
    return parts, f"{base}/{COST_TYPE}/{POINTER}"


def publish(dest: Destination, tenant: str, run: RunInfo, split: SplitResult) -> dict[str, str]:
    """Upload each subscription's parts, then its pointer. Returns subscription -> outcome."""
    outcomes: dict[str, str] = {}
    for sub, local_parts in sorted(split.files.items()):
        part_names, pointer_name = destination_paths(tenant, sub, run.month, run.generation, len(local_parts))
        current = _read_json(dest, pointer_name)
        if current and current.get("generation") == run.generation:
            outcomes[sub] = "already published"
            continue
        if current and (current.get("source_modified") or "") > run.source_modified:
            outcomes[sub] = f"skipped: pointer holds newer run {current.get('source_modified')}"
            continue
        for local, remote in zip(local_parts, part_names):
            with open(local, "rb") as fh:
                dest.upload(remote, fh.read(), overwrite=True)
        dest.upload(pointer_name, json.dumps({
            "generation": run.generation,
            "parts": part_names,
            "source": run.manifest_name,
            "source_modified": run.source_modified,
            "published_at": datetime.now(timezone.utc).isoformat(),
        }).encode(), overwrite=True)
        outcomes[sub] = f"published {len(part_names)} part(s), {split.rows[sub]} rows"
    return outcomes


def _read_json(dest: Destination, name: str) -> dict | None:
    data = dest.read(name)
    if data is None:
        return None
    try:
        return json.loads(data)
    except ValueError:
        log.warning("Unreadable pointer %s; replacing it", name)
        return None


def process_manifest(source: Source, dest: Destination, tenant: str, manifest_name: str,
                     source_modified: str, allowed_subscriptions: set[str] | None = None) -> dict:
    """Whole pipeline for one finished export run."""
    run = describe_run(source, manifest_name, source_modified)
    with tempfile.TemporaryDirectory(prefix="ea-split-") as workdir:
        split = split_run(source, run.parts, workdir)
        read_rows = sum(split.rows.values()) + split.rows_without_subscription
        if run.expected_rows is not None and read_rows != run.expected_rows:
            raise ValueError(f"Read {read_rows} rows but the manifest declares {run.expected_rows}; nothing published")
        if allowed_subscriptions is not None:
            dropped = sorted(set(split.files) - allowed_subscriptions)
            for sub in dropped:
                split.files.pop(sub)
            if dropped:
                log.info("Not sending %d subscription(s) outside the allowlist", len(dropped))
        outcomes = publish(dest, tenant, run, split)
    summary = {
        "manifest": manifest_name,
        "month": run.month,
        "generation": run.generation,
        "source_parts": len(run.parts),
        "rows_read": read_rows,
        "manifest_rows": run.expected_rows,
        "subscriptions": outcomes,
        "rows_without_subscription": split.rows_without_subscription,
    }
    if split.rows_without_subscription:
        log.warning("%d row(s) had no SubscriptionId and were not sent", split.rows_without_subscription)
    log.info("Run summary: %s", json.dumps(summary))
    return summary
