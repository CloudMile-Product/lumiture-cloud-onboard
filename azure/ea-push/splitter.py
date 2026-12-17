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
from contextlib import AbstractContextManager
from dataclasses import dataclass, field
from datetime import datetime, timezone
from typing import BinaryIO, Callable, Iterable, Iterator, Protocol

log = logging.getLogger("ea_export_push")

COST_TYPE = "daily-actual-cost"
POINTER = "_current.json"
GENERATIONS = "_generations"
LOCKS = "_locks"
ROWS_PER_PART = 500_000
MAX_PARTS = 9999  # the loader accepts a four-digit part index
SUBSCRIPTION_HEADERS = ("subscriptionid", "subscriptionguid")
_MONTH_FOLDER_RE = re.compile(r"^(\d{8})-(\d{8})$")
_GUID_RE = re.compile(r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")
_PART_FILE_RE = re.compile(r"^part_\d+_\d+\.csv(\.gz)?$", re.IGNORECASE)
# Mirrors the generation charset LumiTure's loader accepts in part paths.
_GENERATION_RE = re.compile(r"^[0-9A-Za-z-]+$")

# Cost exports can carry long tag/JSON fields; the csv module's default cap is 128 KiB.
csv.field_size_limit(2**31 - 1)


class LockBusy(Exception):
    """Another invocation is publishing for this tenant; Event Grid will redeliver."""


@dataclass
class BlobInfo:
    name: str
    created: datetime


class Source(Protocol):
    def list(self, prefix: str) -> list[str]: ...
    def open(self, name: str) -> BinaryIO: ...


class Destination(Protocol):
    def read(self, name: str) -> tuple[bytes | None, str | None]: ...  # (content, etag)
    def put_part(self, name: str, data: BinaryIO) -> bool: ...  # False if it already exists
    def put_pointer(self, name: str, data: bytes, etag: str | None) -> bool: ...  # False if changed since read
    def list(self, prefix: str) -> list[BlobInfo]: ...
    def delete(self, name: str) -> None: ...
    def lock(self, name: str) -> AbstractContextManager[Callable[[], None]]: ...  # yields renew()


@dataclass
class Config:
    tenant: str  # exactly as LumiTure registered it; the destination path root
    source_prefix: str  # export root, e.g. cost/daily-actual-cost/
    subscriptions: dict[str, str]  # lower-cased ID -> ID exactly as registered with LumiTure


def parse_config(tenant: str, source_prefix: str, allowed_subscription_ids: str) -> Config:
    tenant = (tenant or "").strip()
    if not _GUID_RE.match(tenant):
        raise ValueError("CUSTOMER_TENANT_ID must be a tenant GUID")
    prefix = (source_prefix or "").strip().lstrip("/")
    if not prefix:
        raise ValueError("SOURCE_PREFIX is required, e.g. cost/daily-actual-cost/")
    if not prefix.endswith("/"):
        prefix += "/"
    subs = [s.strip() for s in (allowed_subscription_ids or "").split(",") if s.strip()]
    if not subs:
        raise ValueError("ALLOWED_SUBSCRIPTION_IDS is required: the subscriptions agreed with LumiTure")
    bad = [s for s in subs if not _GUID_RE.match(s)]
    if bad:
        raise ValueError(f"ALLOWED_SUBSCRIPTION_IDS has non-GUID values: {bad}")
    return Config(tenant, prefix, {s.lower(): s for s in subs})


@dataclass
class RunInfo:
    trigger: str
    month: str  # YYYYMM
    parts: list[str]
    generation: str
    source_modified: datetime
    expected_rows: int | None = None


@dataclass
class SplitResult:
    files: dict[str, list[str]] = field(default_factory=dict)  # registered subscription ID -> local parts
    rows: dict[str, int] = field(default_factory=dict)
    rows_without_subscription: int = 0
    rows_not_allowed: int = 0

    @property
    def rows_read(self) -> int:
        return sum(self.rows.values()) + self.rows_without_subscription + self.rows_not_allowed


def month_folder(blob_name: str, prefix: str) -> str | None:
    """The single-month YYYYMMDD-YYYYMMDD folder directly under prefix, or None."""
    if not blob_name.startswith(prefix):
        return None
    folder, sep, _ = blob_name[len(prefix):].partition("/")
    m = _MONTH_FOLDER_RE.match(folder)
    if not sep or not m:
        return None
    try:
        start = datetime.strptime(m.group(1), "%Y%m%d")
        end = datetime.strptime(m.group(2), "%Y%m%d")
    except ValueError:
        return None
    if start.day != 1 or (start.year, start.month) != (end.year, end.month) or end < start:
        return None
    return folder


def is_run_trigger(blob_name: str, prefix: str) -> bool:
    """A blob that marks a complete run under the export root: a partitioned run's manifest.json,
    or an unpartitioned export's single CSV written straight into the month folder."""
    folder = month_folder(blob_name, prefix)
    if folder is None:
        return False
    rest = blob_name[len(prefix) + len(folder) + 1:]
    if rest.rsplit("/", 1)[-1] == "manifest.json":
        return True
    return "/" not in rest and rest.lower().endswith((".csv", ".csv.gz")) and not _PART_FILE_RE.match(rest)


def generation_for(trigger: str, source_modified: datetime) -> str:
    """Same source run -> same generation, so a redelivered event republishes identically."""
    return hashlib.sha256(f"{trigger}|{source_modified.isoformat()}".encode()).hexdigest()[:20]


def describe_run(source: Source, trigger: str, source_modified: datetime, prefix: str) -> RunInfo:
    folder = month_folder(trigger, prefix)
    if folder is None:
        raise ValueError(f"{trigger} is not under {prefix}<single-month YYYYMMDD-YYYYMMDD folder>/")
    month = folder[:6]
    generation = generation_for(trigger, source_modified)
    if trigger.rsplit("/", 1)[-1] != "manifest.json":
        return RunInfo(trigger, month, [trigger], generation, source_modified)

    run_dir = trigger.rsplit("/", 1)[0]
    declared, expected_rows = _read_manifest(source, trigger, run_dir)
    listed = set(source.list(run_dir + "/"))
    missing = sorted(set(declared) - listed)
    if missing:
        raise ValueError(f"Manifest lists parts that are not present: {missing}")
    return RunInfo(trigger, month, sorted(declared), generation, source_modified, expected_rows)


def _read_manifest(source: Source, manifest_name: str, run_dir: str) -> tuple[list[str], int]:
    """(part names, total dataRowCount). Anything unexpected fails the run: no unchecked publish."""
    try:
        with source.open(manifest_name) as fh:
            manifest = json.load(fh)
        blobs = manifest["blobs"]
        names = [b["blobName"] for b in blobs]
    except (KeyError, TypeError, ValueError) as e:
        raise ValueError(f"Manifest {manifest_name} is unreadable or has no blobs list: {e!r}") from e
    if not names:
        raise ValueError(f"Manifest {manifest_name} lists no data blobs")
    rows = manifest.get("dataRowCount")
    if not isinstance(rows, int):
        counts = [b.get("dataRowCount") for b in blobs]
        if not all(isinstance(c, int) for c in counts):
            raise ValueError(f"Manifest {manifest_name} has no dataRowCount to check the run against")
        rows = sum(counts)
    # blobName is container-relative; keep the run-relative tail in case a prefix differs.
    return [f"{run_dir}/{n.rsplit('/', 1)[-1]}" for n in names], rows


def _text_rows(raw: BinaryIO, name: str) -> Iterator[list[str]]:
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
        if len(self.paths) >= MAX_PARTS:
            raise ValueError(f"{self.subscription} needs more than {MAX_PARTS} parts; raise ROWS_PER_PART")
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


def split_run(source: Source, parts: Iterable[str], workdir: str, subscriptions: dict[str, str]) -> SplitResult:
    """Stream every part once; write one gzip CSV set per allowed subscription, same header as the source."""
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
                    raw_sub = row[sub_idx].strip() if sub_idx < len(row) else ""
                    if not _GUID_RE.match(raw_sub):
                        result.rows_without_subscription += 1
                        continue
                    sub = subscriptions.get(raw_sub.lower())
                    if sub is None:
                        result.rows_not_allowed += 1
                        continue
                    w = writers.get(sub)
                    if w is None:
                        w = writers[sub] = _PartWriter(workdir, sub.lower(), header)
                    w.write(row)
    finally:
        for w in writers.values():
            w.close()
    for sub, w in writers.items():
        result.files[sub] = w.paths
        result.rows[sub] = w.rows
    return result


def destination_paths(tenant: str, sub: str, month: str, generation: str, count: int) -> tuple[list[str], str, str]:
    """(part names, pointer name, generations prefix) of one subscription-month."""
    if not _GENERATION_RE.match(generation):
        raise ValueError(f"Generation {generation!r} must be letters, digits and hyphens")
    base = f"{tenant}/{sub}/{month}"
    generations = f"{base}/{GENERATIONS}/{COST_TYPE}/"
    parts = [f"{generations}{generation}/{COST_TYPE}_part_{i:04d}.csv.gz" for i in range(count)]
    return parts, f"{base}/{COST_TYPE}/{POINTER}", generations


def _parse_time(value: str | None) -> datetime | None:
    try:
        return datetime.fromisoformat(value) if value else None
    except ValueError:
        return None


def publish(dest: Destination, cfg: Config, run: RunInfo, split: SplitResult,
            renew: Callable[[], None] = lambda: None) -> dict[str, str]:
    """Per subscription: upload parts (immutable), then switch the pointer only if unchanged since read."""
    outcomes: dict[str, str] = {}
    for sub, local_parts in sorted(split.files.items()):
        part_names, pointer_name, generations = destination_paths(
            cfg.tenant, sub, run.month, run.generation, len(local_parts))
        data, etag = dest.read(pointer_name)
        current = _load_pointer(data, pointer_name)
        if current and current.get("generation") == run.generation:
            outcomes[sub] = "already published"
            continue
        live_time = _parse_time((current or {}).get("source_modified"))
        if live_time and live_time > run.source_modified:
            outcomes[sub] = f"skipped: pointer holds newer run {live_time.isoformat()}"
            continue
        for local, remote in zip(local_parts, part_names):
            renew()
            with open(local, "rb") as fh:
                dest.put_part(remote, fh)  # same generation -> same bytes; an existing part is kept
        renew()
        body = json.dumps({
            "generation": run.generation,
            "parts": part_names,
            "source": run.trigger,
            "source_modified": run.source_modified.isoformat(),
            "published_at": datetime.now(timezone.utc).isoformat(),
        }).encode()
        if not dest.put_pointer(pointer_name, body, etag):
            outcomes[sub] = "skipped: pointer changed during publish; the next event re-evaluates"
            continue
        outcomes[sub] = f"published {len(part_names)} part(s), {split.rows[sub]} rows"
        _prune(dest, generations, run.generation, (current or {}).get("generation"))
    return outcomes


def _load_pointer(data: bytes | None, name: str) -> dict | None:
    if data is None:
        return None
    try:
        return json.loads(data)
    except ValueError:
        log.warning("Unreadable pointer %s; replacing it", name)
        return None


def _prune(dest: Destination, generations: str, published: str, replaced: str | None) -> None:
    """Delete generations created before the published one, except the one it replaced (a load may be reading it).
    Age is the storage service's creation time, one clock for every writer."""
    try:
        by_generation: dict[str, list[BlobInfo]] = {}
        for blob in dest.list(generations):
            by_generation.setdefault(blob.name[len(generations):].split("/", 1)[0], []).append(blob)
        ours = by_generation.get(published)
        if not ours:
            return
        cutoff = min(b.created for b in ours)
        for generation, blobs in by_generation.items():
            if generation in (published, replaced) or max(b.created for b in blobs) >= cutoff:
                continue
            for blob in blobs:
                dest.delete(blob.name)
    except Exception as e:  # pruning is housekeeping; a failure must not fail a finished publish
        log.warning("Could not prune old generations under %s: %r", generations, e)


def process_manifest(source: Source, dest: Destination, cfg: Config, trigger: str,
                     source_modified: datetime) -> dict:
    """Whole pipeline for one finished export run."""
    run = describe_run(source, trigger, source_modified, cfg.source_prefix)
    with dest.lock(f"{cfg.tenant}/{LOCKS}/{COST_TYPE}.lock") as renew:
        with tempfile.TemporaryDirectory(prefix="ea-split-") as workdir:
            split = split_run(source, run.parts, workdir, cfg.subscriptions)
            if run.expected_rows is not None and split.rows_read != run.expected_rows:
                raise ValueError(
                    f"Read {split.rows_read} rows but the manifest declares {run.expected_rows}; nothing published")
            if split.rows_without_subscription:
                log.error("%d row(s) have no SubscriptionId and will not be sent", split.rows_without_subscription)
            absent = sorted(s for s in cfg.subscriptions.values() if s not in split.files)
            if absent:
                log.warning("Allowed subscription(s) with no rows in this run (their last snapshot stays): %s", absent)
            outcomes = publish(dest, cfg, run, split, renew)
    summary = {
        "trigger": trigger,
        "month": run.month,
        "generation": run.generation,
        "source_parts": len(run.parts),
        "rows_read": split.rows_read,
        "manifest_rows": run.expected_rows,
        "rows_without_subscription": split.rows_without_subscription,
        "rows_not_allowed": split.rows_not_allowed,
        "subscriptions_absent": absent,
        "subscriptions": outcomes,
    }
    log.info("Run summary: %s", json.dumps(summary))
    return summary
