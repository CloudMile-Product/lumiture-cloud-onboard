"""Offline tests with synthetic data: python -m pytest -q tests"""

import csv
import gzip
import io
import itertools
import json
import re
import tempfile
from contextlib import contextmanager
from datetime import datetime, timedelta, timezone
from types import SimpleNamespace

import pytest

import splitter
from splitter import BlobInfo, LockBusy, parse_config, process_manifest

TENANT = "1111aaaa-2222-3333-4444-5555bbbbcccc"
SUB_A = "aaaaaaaa-0000-0000-0000-000000000001"
SUB_B = "bbbbbbbb-0000-0000-0000-000000000002"
SUB_C = "cccccccc-0000-0000-0000-000000000003"  # in the export, not allowed
PREFIX = "cost/daily-actual-cost/"
HEADER = ["InvoiceSectionName", "AccountName", "SubscriptionId", "SubscriptionName", "Date",
          "ResourceGroup", "CostInBillingCurrency", "BillingCurrencyCode"]
RUN = f"{PREFIX}20261201-20261231/run-abc"
MANIFEST = f"{RUN}/manifest.json"
T0 = datetime(2026, 12, 17, 1, 0, tzinfo=timezone.utc)
CFG = parse_config(TENANT, PREFIX, f"{SUB_A},{SUB_B}")


class MemSource:
    def __init__(self, blobs):
        self.blobs = blobs

    def list(self, prefix):
        return [n for n in self.blobs if n.startswith(prefix)]

    def open(self, name):
        return io.BytesIO(self.blobs[name])


class TempFileSource(MemSource):
    """Hands out real temp files, like azure_io.BlobSource; their 'w+b' mode once fooled GzipFile."""

    def open(self, name):
        tmp = tempfile.TemporaryFile()
        tmp.write(self.blobs[name])
        tmp.seek(0)
        return tmp


class MemDest:
    """Blob semantics the publisher relies on: etags, create-only parts, creation times, a lease."""

    def __init__(self):
        self.blobs, self.etags, self.created = {}, {}, {}
        self.order = []
        self.locked = False
        self._clock = itertools.count()

    def _put(self, name, data):
        self.blobs[name] = data
        self.etags[name] = f"e{next(self._clock)}"
        self.created.setdefault(name, datetime(2026, 1, 1, tzinfo=timezone.utc) + timedelta(seconds=next(self._clock)))
        self.order.append(name)

    def read(self, name):
        return self.blobs.get(name), self.etags.get(name)

    def put_part(self, name, data):
        if name in self.blobs:
            return False
        self._put(name, data.read())
        return True

    def put_pointer(self, name, data, etag):
        if self.etags.get(name) != etag:
            return False
        self._put(name, data)
        return True

    def list(self, prefix):
        return [BlobInfo(n, self.created[n]) for n in self.blobs if n.startswith(prefix)]

    def delete(self, name):
        self.blobs.pop(name, None)

    @contextmanager
    def lock(self, name):
        if self.locked:
            raise LockBusy(name)
        self.locked = True
        try:
            yield lambda: None
        finally:
            self.locked = False


def _csv(rows, gz=False, bom=False):
    buf = io.StringIO()
    w = csv.writer(buf)
    w.writerow(HEADER)
    w.writerows(rows)
    data = (("\ufeff" if bom else "") + buf.getvalue()).encode()
    return gzip.compress(data) if gz else data


def _row(sub, day, rg, cost):
    return ["Dept", "Acct", sub, f"name-{sub[:4]}", f"12/{day:02d}/2026", rg, str(cost), "TWD"]


def _rows_of(blob):
    return list(csv.reader(io.StringIO(gzip.decompress(blob).decode())))


def _source(manifest=None, run=RUN):
    part0 = f"{run}/part_0_0001.csv.gz"
    part1 = f"{run}/part_1_0001.csv"
    blobs = {
        part0: _csv([_row(SUB_A, 1, "rg-a", 10), _row(SUB_B, 1, "rg-b", 5), _row(SUB_C, 1, "rg-c", 7),
                     _row("", 1, "", 99)], gz=True, bom=True),
        part1: _csv([_row(SUB_A.upper(), 2, "rg-a", 11)]),
        f"{PREFIX}20261201-20261231/run-old/part_0_0001.csv.gz": _csv([_row(SUB_A, 1, "x", 1)], gz=True),
    }
    blobs[f"{run}/manifest.json"] = json.dumps(
        manifest if manifest is not None else {"dataRowCount": 5, "blobs": [{"blobName": part0}, {"blobName": part1}]}
    ).encode()
    return MemSource(blobs)


def _pointer(dest, sub, tenant=TENANT):
    return json.loads(dest.blobs[f"{tenant}/{sub}/202612/daily-actual-cost/_current.json"])


def _loader_accepts(pointer_name, part):
    # Same part-path pattern LumiTure's loader accepts.
    prefix = pointer_name.rsplit("/", 1)[0] + "/"
    generations = f'{prefix.rsplit("/", 2)[0]}/_generations/daily-actual-cost/'
    part_re = re.compile(rf'{re.escape(generations)}[0-9A-Za-z-]+/'
                         rf'{re.escape("daily-actual-cost")}_part_\d{{4}}\.csv(\.gz)?')
    return part_re.fullmatch(part) is not None


# --- split and publish -------------------------------------------------------

def test_splits_allowed_subscriptions_and_publishes_pointer_last():
    dest = MemDest()
    summary = process_manifest(_source(), dest, CFG, MANIFEST, T0)

    assert summary["month"] == "202612"
    assert summary["rows_read"] == summary["manifest_rows"] == 5
    assert summary["rows_without_subscription"] == 1
    assert summary["rows_not_allowed"] == 1
    assert set(summary["subscriptions"]) == {SUB_A, SUB_B}
    assert not any(SUB_C in n for n in dest.blobs)
    for sub, rows in ((SUB_A, 2), (SUB_B, 1)):
        pointer_name = f"{TENANT}/{sub}/202612/daily-actual-cost/_current.json"
        pointer = _pointer(dest, sub)
        for part in pointer["parts"]:
            assert _loader_accepts(pointer_name, part)
            assert dest.order.index(part) < dest.order.index(pointer_name)
        body = [r for p in pointer["parts"] for r in _rows_of(dest.blobs[p])[1:]]
        assert len(body) == rows
        assert {r[2].lower() for r in body} == {sub}
        assert _rows_of(dest.blobs[pointer["parts"][0]])[0] == HEADER  # BOM stripped, header kept


def test_paths_use_ids_exactly_as_registered():
    upper_tenant, upper_a = TENANT.upper(), SUB_A.upper()
    cfg = parse_config(upper_tenant, PREFIX, f"{upper_a},{SUB_B}")
    dest = MemDest()
    process_manifest(_source(), dest, cfg, MANIFEST, T0)
    assert f"{upper_tenant}/{upper_a}/202612/daily-actual-cost/_current.json" in dest.blobs
    assert not any(n.startswith(f"{TENANT}/") for n in dest.blobs)


def test_old_run_in_same_month_is_not_mixed_in():
    dest = MemDest()
    process_manifest(_source(), dest, CFG, MANIFEST, T0)
    pointer = _pointer(dest, SUB_A)
    costs = sorted(r[6] for p in pointer["parts"] for r in _rows_of(dest.blobs[p])[1:])
    assert costs == ["10", "11"]


def test_large_subscription_rolls_into_several_parts(monkeypatch):
    monkeypatch.setattr(splitter, "ROWS_PER_PART", 1)
    dest = MemDest()
    process_manifest(_source(), dest, CFG, MANIFEST, T0)
    assert [p.rsplit("_", 1)[-1] for p in _pointer(dest, SUB_A)["parts"]] == ["0000.csv.gz", "0001.csv.gz"]


def test_part_count_beyond_loader_limit_fails(monkeypatch):
    monkeypatch.setattr(splitter, "ROWS_PER_PART", 1)
    monkeypatch.setattr(splitter, "MAX_PARTS", 1)
    with pytest.raises(ValueError, match="more than 1 parts"):
        process_manifest(_source(), MemDest(), CFG, MANIFEST, T0)


def test_long_fields_are_accepted():
    run = f"{PREFIX}20261201-20261231/run-long"
    row = _row(SUB_A, 1, "rg-a", 1)
    row[3] = "x" * 200_000
    src = MemSource({f"{run}/p.csv": _csv([row]),
                     f"{run}/manifest.json": json.dumps({"dataRowCount": 1, "blobs": [{"blobName": f"{run}/p.csv"}]}).encode()})
    summary = process_manifest(src, MemDest(), CFG, f"{run}/manifest.json", T0)
    assert summary["subscriptions"][SUB_A].startswith("published")


def test_gzip_parts_read_from_temp_files():
    src = TempFileSource(_source().blobs)
    assert process_manifest(src, MemDest(), CFG, MANIFEST, T0)["rows_read"] == 5


def test_unpartitioned_single_csv_is_a_whole_run():
    flat = f"{PREFIX}20261201-20261231/daily-actual-cost_0ab5.csv"
    src = MemSource({flat: _csv([_row(SUB_A, 1, "rg-a", 3), _row(SUB_B, 1, "rg-b", 4)])})
    summary = process_manifest(src, MemDest(), CFG, flat, T0)
    assert summary["manifest_rows"] is None
    assert set(summary["subscriptions"]) == {SUB_A, SUB_B}


def test_allowed_subscription_missing_from_run_is_reported():
    flat = f"{PREFIX}20261201-20261231/daily-actual-cost_only_a.csv"
    src = MemSource({flat: _csv([_row(SUB_A, 1, "rg-a", 3)])})
    summary = process_manifest(src, MemDest(), CFG, flat, T0)
    assert summary["subscriptions_absent"] == [SUB_B]


def test_missing_subscription_column_fails():
    run = f"{PREFIX}20261201-20261231/r"
    src = MemSource({f"{run}/p.csv": b"Date,Cost\n2026-12-01,1\n",
                     f"{run}/manifest.json": json.dumps({"dataRowCount": 1, "blobs": [{"blobName": f"{run}/p.csv"}]}).encode()})
    with pytest.raises(ValueError, match="No SubscriptionId column"):
        process_manifest(src, MemDest(), CFG, f"{run}/manifest.json", T0)


# --- manifest checks fail closed --------------------------------------------

@pytest.mark.parametrize("manifest,match", [
    ({"dataRowCount": 6, "blobs": [{"blobName": f"{RUN}/part_0_0001.csv.gz"}, {"blobName": f"{RUN}/part_1_0001.csv"}]},
     "manifest declares 6"),
    ({"dataRowCount": 5, "blobs": [{"blobName": f"{RUN}/part_0_0001.csv.gz"}, {"blobName": f"{RUN}/part_9.csv.gz"}]},
     "not present"),
    ({"blobs": [{"blobName": f"{RUN}/part_0_0001.csv.gz"}]}, "no dataRowCount"),
    ({}, "no blobs list"),
    ({"dataRowCount": 0, "blobs": []}, "lists no data blobs"),
])
def test_bad_manifest_publishes_nothing(manifest, match):
    dest = MemDest()
    with pytest.raises(ValueError, match=match):
        process_manifest(_source(manifest), dest, CFG, MANIFEST, T0)
    assert not any("_current.json" in n for n in dest.blobs)


def test_unparseable_manifest_publishes_nothing():
    src = _source()
    src.blobs[MANIFEST] = b""
    dest = MemDest()
    with pytest.raises(ValueError, match="unreadable"):
        process_manifest(src, dest, CFG, MANIFEST, T0)
    assert dest.blobs == {}


# --- ordering, concurrency, retention ---------------------------------------

def test_redelivery_is_idempotent_and_older_run_does_not_overwrite():
    dest = MemDest()
    process_manifest(_source(), dest, CFG, MANIFEST, T0)
    again = process_manifest(_source(), dest, CFG, MANIFEST, T0)
    assert set(again["subscriptions"].values()) == {"already published"}
    older = process_manifest(_source(), dest, CFG, MANIFEST, T0 - timedelta(microseconds=500))
    assert all(v.startswith("skipped: pointer holds newer run") for v in older["subscriptions"].values())


def test_older_run_losing_a_race_does_not_replace_the_newer_pointer():
    newer_run = f"{PREFIX}20261201-20261231/run-new"
    newer = _source(run=newer_run)

    class RacingDest(MemDest):
        raced = False

        def put_pointer(self, name, data, etag):
            if not self.raced:  # the newer run publishes between our read and our pointer write
                self.raced = True
                self.locked = False
                process_manifest(newer, self, CFG, f"{newer_run}/manifest.json", T0 + timedelta(hours=1))
                self.locked = True
            return super().put_pointer(name, data, etag)

    dest = RacingDest()
    older = process_manifest(_source(), dest, CFG, MANIFEST, T0)
    assert older["subscriptions"][SUB_A].startswith("skipped: pointer changed")
    assert _pointer(dest, SUB_A)["source"] == f"{newer_run}/manifest.json"


def test_published_part_is_never_rewritten():
    dest = MemDest()
    process_manifest(_source(), dest, CFG, MANIFEST, T0)
    part = _pointer(dest, SUB_A)["parts"][0]
    assert dest.put_part(part, io.BytesIO(b"other bytes")) is False
    assert dest.blobs[part] != b"other bytes"


def test_old_generations_are_pruned_keeping_the_replaced_one():
    dest = MemDest()
    gens = []
    for hours in (0, 1, 2):
        run = f"{PREFIX}20261201-20261231/run-{hours}"
        process_manifest(_source(run=run), dest, CFG, f"{run}/manifest.json", T0 + timedelta(hours=hours))
        gens.append(_pointer(dest, SUB_A)["generation"])
    left = {n.split("/")[5] for n in dest.blobs if "/_generations/" in n and f"/{SUB_A}/" in n}
    assert left == {gens[1], gens[2]}


def test_busy_lock_fails_so_the_event_is_redelivered():
    dest = MemDest()
    dest.locked = True
    with pytest.raises(LockBusy):
        process_manifest(_source(), dest, CFG, MANIFEST, T0)
    assert dest.blobs == {}


# --- what counts as a finished run of this export ---------------------------

@pytest.mark.parametrize("name,expected", [
    (f"{PREFIX}20261201-20261231/run/manifest.json", True),
    (f"{PREFIX}20261201-20261231/202612162309/run/manifest.json", True),
    (f"{PREFIX}20261201-20261231/daily-actual-cost_1.csv", True),
    (f"{PREFIX}20261201-20261231/daily-actual-cost_1.csv.gz", True),
    (f"{PREFIX}20261201-20261231/run/part_0_0001.csv", False),   # partitioned data part
    (f"{PREFIX}20261201-20261231/part_0_0001.csv.gz", False),    # a part without a run folder
    (f"{PREFIX}20260101-20261231/x.csv", False),                 # not a single month
    (f"{PREFIX}20261202-20261231/x.csv", False),                 # does not start on the 1st
    (f"{PREFIX}20261301-20261331/x.csv", False),                 # not a date
    ("cost/daily-amortized-cost/20261201-20261231/run/manifest.json", False),  # another export
    ("cost/daily-focus-cost/20261201-20261231/run/manifest.json", False),
    (f"{PREFIX}notamonth/a.csv", False),
    ("cost/daily-ACTUAL-cost/20261201-20261231/run/manifest.json", False),  # same length, other root
])
def test_run_trigger(name, expected):
    assert splitter.is_run_trigger(name, PREFIX) is expected


# --- configuration -----------------------------------------------------------

@pytest.mark.parametrize("tenant,prefix,subs,match", [
    ("not-a-guid", PREFIX, SUB_A, "tenant GUID"),
    (TENANT, "", SUB_A, "SOURCE_PREFIX is required"),
    (TENANT, PREFIX, "", "ALLOWED_SUBSCRIPTION_IDS is required"),
    (TENANT, PREFIX, f"{SUB_A},nope", "non-GUID"),
])
def test_config_is_validated(tenant, prefix, subs, match):
    with pytest.raises(ValueError, match=match):
        parse_config(tenant, prefix, subs)


def test_prefix_gets_a_trailing_slash():
    assert parse_config(TENANT, "/cost/daily-actual-cost", SUB_A).source_prefix == PREFIX


# --- Function event filter ---------------------------------------------------

def _event(path, container="export-src", account="custexport01"):
    return SimpleNamespace(
        subject=f"/blobServices/default/containers/{container}/blobs/{path}",
        topic=f"/subscriptions/x/resourceGroups/rg/providers/Microsoft.Storage/storageAccounts/{account}",
    )


@pytest.mark.parametrize("event,expected", [
    (_event(MANIFEST), MANIFEST),
    (_event(MANIFEST, account="CustExport01"), MANIFEST),
    (_event(f"{RUN}/part_0_0001.csv.gz"), None),
    (_event(MANIFEST, container="other"), None),
    (_event(MANIFEST, account="someoneelse"), None),
    (_event("cost/daily-amortized-cost/20261201-20261231/run/manifest.json"), None),
    (SimpleNamespace(subject="garbage", topic="garbage"), None),
])
def test_function_only_acts_on_finished_runs_of_the_configured_export(event, expected):
    function_app = pytest.importorskip("function_app")
    assert function_app.target_of(event, "custexport01", "export-src", PREFIX) == expected
