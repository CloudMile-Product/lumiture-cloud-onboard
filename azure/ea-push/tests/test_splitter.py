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
from splitter import FOCUS, BlobInfo, LockBusy, PointerConflict, parse_config, parse_configs, process_manifest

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
    ({"dataRowCount": True, "blobs": [{"blobName": f"{RUN}/part_0_0001.csv.gz"}]}, "no dataRowCount"),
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
    assert again["subscriptions"] == "already published"
    older = process_manifest(_source(), dest, CFG, MANIFEST, T0 - timedelta(microseconds=500))
    assert older["subscriptions"].startswith("skipped: a newer run")


class CountingSource(MemSource):
    def __init__(self, blobs):
        super().__init__(blobs)
        self.opened = []

    def open(self, name):
        self.opened.append(name)
        return super().open(name)


def test_redelivered_event_downloads_no_data_and_takes_no_lock():
    dest = MemDest()
    process_manifest(_source(), dest, CFG, MANIFEST, T0)
    src = CountingSource(_source().blobs)
    dest.locked = True  # another run holds the lock: a done run must not wait for it
    assert process_manifest(src, dest, CFG, MANIFEST, T0)["subscriptions"] == "already published"
    assert src.opened == [MANIFEST]


def test_newly_allowed_subscription_is_published_from_an_already_published_run():
    dest = MemDest()
    process_manifest(_source(), dest, parse_config(TENANT, PREFIX, SUB_A), MANIFEST, T0)
    assert not any(f"/{SUB_B}/" in n for n in dest.blobs)
    out = process_manifest(_source(), dest, CFG, MANIFEST, T0)  # SUB_B added to the allowlist
    assert out["subscriptions"] == {SUB_A: "already published", SUB_B: "published 1 part(s), 1 rows"}
    assert process_manifest(_source(), dest, CFG, MANIFEST, T0)["subscriptions"] == "already published"


def test_late_older_run_still_publishes_a_subscription_the_newer_run_lacked():
    dest = MemDest()
    newer_run = f"{PREFIX}20261201-20261231/run-new"
    newer = _source(run=newer_run, manifest={"dataRowCount": 1, "blobs": [{"blobName": f"{newer_run}/part_1_0001.csv"}]})
    out = process_manifest(newer, dest, CFG, f"{newer_run}/manifest.json", T0 + timedelta(hours=1))  # SUB_A only
    assert out["subscriptions_absent"] == [SUB_B]
    late = process_manifest(_source(), dest, CFG, MANIFEST, T0)  # older, has SUB_B
    assert late["subscriptions"][SUB_B].startswith("published")
    assert late["subscriptions"][SUB_A].startswith("skipped: pointer holds newer run")
    assert _pointer(dest, SUB_A)["source"] == f"{newer_run}/manifest.json"


def test_prune_stops_when_the_lease_is_lost():
    dest = MemDest()
    pointer = f"{TENANT}/{SUB_A}/202612/daily-actual-cost/_current.json"
    generations = f"{TENANT}/{SUB_A}/202612/_generations/daily-actual-cost/"
    for g in ("g0", "g1", "g2"):
        dest._put(f"{generations}{g}/daily-actual-cost_part_0001.csv.gz", b"x")
    dest._put(pointer, json.dumps({"generation": "g2"}).encode())
    calls = []

    def renew():
        calls.append(1)
        if len(calls) > 1:
            raise LockBusy("lease lost")

    before = set(dest.blobs)
    splitter._prune(dest, pointer, generations, "g2", None, renew)
    assert set(dest.blobs) == before  # g0/g1 kept: we could no longer prove nobody else published


def test_per_subscription_check_still_guards_without_a_run_record():
    dest = MemDest()
    process_manifest(_source(), dest, CFG, MANIFEST, T0)

    def drop_run_record():
        for name in [n for n in dest.blobs if "/_runs/" in n]:
            dest.blobs.pop(name); dest.etags.pop(name)

    drop_run_record()
    again = process_manifest(_source(), dest, CFG, MANIFEST, T0)
    assert set(again["subscriptions"].values()) == {"already published"}
    drop_run_record()
    older = process_manifest(_source(), dest, CFG, MANIFEST, T0 - timedelta(seconds=1))
    assert all(v.startswith("skipped: pointer holds newer run") for v in older["subscriptions"].values())


def test_same_timestamp_runs_are_ordered_by_name():
    dest = MemDest()
    run_b = f"{PREFIX}20261201-20261231/run-b"
    process_manifest(_source(run=run_b), dest, CFG, f"{run_b}/manifest.json", T0)
    run_a = f"{PREFIX}20261201-20261231/run-a"
    out = process_manifest(_source(run=run_a), dest, CFG, f"{run_a}/manifest.json", T0)
    assert out["subscriptions"].startswith("skipped: a newer run")
    assert _pointer(dest, SUB_A)["source"] == f"{run_b}/manifest.json"


def test_pointer_written_by_lumiture_copier_is_replaced_with_a_warning(caplog):
    dest = MemDest()
    name = f"{TENANT}/{SUB_A}/202612/daily-actual-cost/_current.json"
    dest._put(name, json.dumps({"generation": "copier1", "parts": [], "source": [["x", "e"]]}).encode())
    process_manifest(_source(), dest, CFG, MANIFEST, T0)
    assert _pointer(dest, SUB_A)["source"] == MANIFEST
    assert "do not run both" in caplog.text


def test_lease_is_renewed_while_splitting(monkeypatch):
    def renewals(tick_rows):
        monkeypatch.setattr(splitter, "TICK_ROWS", tick_rows)
        ticks = []

        class RenewDest(MemDest):
            @contextmanager
            def lock(self, name):
                yield lambda: ticks.append(1)

        process_manifest(_source(), RenewDest(), CFG, MANIFEST, T0)
        return len(ticks)

    assert renewals(1) - renewals(10**9) == 5  # one per row read while splitting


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
    with pytest.raises(PointerConflict):  # failing makes Event Grid redeliver instead of dropping the run
        process_manifest(_source(), dest, CFG, MANIFEST, T0)
    assert _pointer(dest, SUB_A)["source"] == f"{newer_run}/manifest.json"
    redelivered = process_manifest(_source(), dest, CFG, MANIFEST, T0)
    assert redelivered["subscriptions"].startswith("skipped: a newer run")


def test_conflict_does_not_stop_other_subscriptions():
    class OneConflict(MemDest):
        def put_pointer(self, name, data, etag):
            if f"/{SUB_A}/" in name and "/_current.json" in name:
                return False
            return super().put_pointer(name, data, etag)

    dest = OneConflict()
    with pytest.raises(PointerConflict, match=SUB_A):
        process_manifest(_source(), dest, CFG, MANIFEST, T0)
    assert _pointer(dest, SUB_B)["source"] == MANIFEST
    assert not any("/_runs/" in n for n in dest.blobs)  # not recorded as done, so the retry runs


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


def test_prune_does_nothing_once_someone_else_published():
    dest = MemDest()
    pointer = f"{TENANT}/{SUB_A}/202612/daily-actual-cost/_current.json"
    generations = f"{TENANT}/{SUB_A}/202612/_generations/daily-actual-cost/"
    for g in ("g0", "g1", "g2"):
        dest._put(f"{generations}{g}/daily-actual-cost_part_0001.csv.gz", b"x")
    dest._put(pointer, json.dumps({"generation": "g2"}).encode())  # a newer run already took over
    before = set(dest.blobs)
    splitter._prune(dest, pointer, generations, "g1", None)
    assert set(dest.blobs) == before
    dest._put(pointer, json.dumps({"generation": "g1"}).encode())
    splitter._prune(dest, pointer, generations, "g1", None)  # still live: g0 goes
    assert not any("/g0/" in n for n in dest.blobs)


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
    (f"{PREFIX}20261201-20261231/run/_manifest.json", True),     # same rule as LumiTure's copier
])
def test_run_trigger(name, expected):
    assert splitter.is_run_trigger(name, PREFIX) is expected


# --- configuration -----------------------------------------------------------

@pytest.mark.parametrize("tenant,prefix,subs,match", [
    ("not-a-guid", PREFIX, SUB_A, "tenant GUID"),
    (TENANT, "", SUB_A, "SOURCE_PREFIX is required"),
    (TENANT, PREFIX, "", "ALLOWED_SUBSCRIPTION_IDS is required"),
    (TENANT, PREFIX, f"{SUB_A},nope", "non-GUID"),
    (TENANT, PREFIX, f"{SUB_A},{SUB_A.upper()}", "more than once"),
])
def test_config_is_validated(tenant, prefix, subs, match):
    with pytest.raises(ValueError, match=match):
        parse_config(tenant, prefix, subs)


def test_prefix_gets_a_trailing_slash():
    assert parse_config(TENANT, "/cost/daily-actual-cost", SUB_A).source_prefix == PREFIX


# --- Function event filter ---------------------------------------------------

def _event(path, container="export-src", account="custexport01", api="PutBlob"):
    return SimpleNamespace(
        subject=f"/blobServices/default/containers/{container}/blobs/{path}",
        topic=f"/subscriptions/x/resourceGroups/rg/providers/Microsoft.Storage/storageAccounts/{account}",
        get_json=lambda: {"api": api},
    )


@pytest.mark.parametrize("event,expected", [
    (_event(MANIFEST), MANIFEST),
    (_event(MANIFEST, account="CustExport01"), MANIFEST),
    (_event(MANIFEST, container="Export-Src"), MANIFEST),
    (_event(MANIFEST, api="CreateFile"), None),                  # hierarchical namespace: empty file first
    (_event(MANIFEST, api="FlushWithClose"), MANIFEST),
    (_event(f"{RUN}/part_0_0001.csv.gz"), None),
    (_event(MANIFEST, container="other"), None),
    (_event(MANIFEST, account="someoneelse"), None),
    (_event("cost/daily-amortized-cost/20261201-20261231/run/manifest.json"), None),
    (SimpleNamespace(subject="garbage", topic="garbage"), None),
])
def test_function_only_acts_on_finished_runs_of_the_configured_export(event, expected):
    import function_app
    target = function_app.target_of(event, "custexport01", "export-src", [CFG])
    assert target == (expected and (CFG, expected))


def test_non_trigger_under_the_prefix_is_logged(caplog):
    import function_app
    caplog.set_level("INFO")
    assert function_app.target_of(_event(f"{RUN}/part_0_0001.csv.gz"), "custexport01", "export-src", [CFG]) is None
    assert "Not a finished run" in caplog.text


# --- CLI scheduled mode ------------------------------------------------------

def test_scheduled_cli_takes_the_newest_run_of_each_month():
    stamps = {
        f"{PREFIX}20261101-20261130/r1/manifest.json": T0 - timedelta(days=20),
        f"{PREFIX}20261101-20261130/r2/manifest.json": T0 - timedelta(days=15),  # November's final export
        f"{PREFIX}20261201-20261231/r3/manifest.json": T0 - timedelta(days=1),
        f"{PREFIX}20261201-20261231/r4/manifest.json": T0,
        f"{PREFIX}20261201-20261231/r4/part_0_0001.csv.gz": T0 + timedelta(hours=1),
    }
    assert splitter.latest_runs_per_month(stamps, stamps.__getitem__, PREFIX) == [
        f"{PREFIX}20261101-20261130/r2/manifest.json", f"{PREFIX}20261201-20261231/r4/manifest.json"]


# --- FOCUS export -------------------------------------------------------------

FOCUS_PREFIX = "cost/daily-focus-cost/"
FOCUS_RUN = f"{FOCUS_PREFIX}20261201-20261231/run-f"
FOCUS_MANIFEST = f"{FOCUS_RUN}/manifest.json"
BOTH = parse_configs(TENANT, PREFIX, FOCUS_PREFIX, f"{SUB_A},{SUB_B}")
FOCUS_CFG = BOTH[1]


def _focus_source(sub_ids, header=("BilledCost", "SubAccountId", "x_ResourceGroupName")):
    buf = io.StringIO()
    w = csv.writer(buf)
    w.writerow(header)
    w.writerows([i, sub, "rg"] for i, sub in enumerate(sub_ids))
    part = f"{FOCUS_RUN}/part_0_0001.csv"
    return MemSource({part: buf.getvalue().encode(), FOCUS_MANIFEST: json.dumps(
        {"dataRowCount": len(sub_ids), "blobs": [{"blobName": part}]}).encode()})


def test_focus_is_split_by_sub_account_into_its_own_folder():
    dest = MemDest()
    src = _focus_source([f"/subscriptions/{SUB_A}", f"/subscriptions/{SUB_A.upper()}", SUB_B,
                         f"/subscriptions/{SUB_C}", "", "/providers/Microsoft.Billing/billingAccounts/1"])
    summary = process_manifest(src, dest, FOCUS_CFG, FOCUS_MANIFEST, T0)
    assert summary["cost_type"] == FOCUS
    assert summary["subscriptions"] == {SUB_A: "published 1 part(s), 2 rows", SUB_B: "published 1 part(s), 1 rows"}
    assert (summary["rows_not_allowed"], summary["rows_without_subscription"]) == (1, 2)
    pointer = json.loads(dest.blobs[f"{TENANT}/{SUB_A}/202612/daily-focus-cost/_current.json"])
    # Same part-path pattern LumiTure's loader accepts for FOCUS.
    assert all(re.fullmatch(rf"{TENANT}/{SUB_A}/202612/_generations/daily-focus-cost/[0-9A-Za-z-]+/"
                            r"daily-focus-cost_part_\d{4}\.csv(\.gz)?", p) for p in pointer["parts"])
    assert not any("daily-actual-cost" in n for n in dest.blobs)


def test_both_exports_publish_without_touching_each_other():
    dest = MemDest()
    process_manifest(_source(), dest, BOTH[0], MANIFEST, T0)
    actual = {n: b for n, b in dest.blobs.items()}
    out = process_manifest(_focus_source([SUB_A, SUB_B]), dest, FOCUS_CFG, FOCUS_MANIFEST, T0 - timedelta(hours=1))
    assert all(v.startswith("published") for v in out["subscriptions"].values())  # not "a newer run"
    assert all(dest.blobs[n] == b for n, b in actual.items())
    again = process_manifest(_source(), dest, BOTH[0], MANIFEST, T0)
    assert again["subscriptions"] == "already published"


@pytest.mark.parametrize("cfg,src,trigger", [
    (FOCUS_CFG, _focus_source([SUB_A], header=("Cost", "SubscriptionId", "rg")), FOCUS_MANIFEST),
    (parse_config(TENANT, FOCUS_PREFIX, SUB_A), _focus_source([SUB_A]), FOCUS_MANIFEST),
])
def test_wrong_export_type_under_a_prefix_publishes_nothing(cfg, src, trigger):
    dest = MemDest()
    with pytest.raises(ValueError, match="so it is not a daily-(actual|focus)-cost export"):
        process_manifest(src, dest, cfg, trigger, T0)
    assert not any("_current.json" in n for n in dest.blobs)


def test_focus_is_optional_and_folders_must_not_overlap():
    assert [c.cost_type for c in parse_configs(TENANT, PREFIX, "", SUB_A)] == ["daily-actual-cost"]
    for focus in (PREFIX, "cost/", f"{PREFIX}focus"):
        with pytest.raises(ValueError, match="separate folders"):
            parse_configs(TENANT, PREFIX, focus, SUB_A)


def test_function_routes_each_event_to_its_export():
    import function_app
    route = lambda path: function_app.target_of(_event(path), "custexport01", "export-src", BOTH)
    assert route(MANIFEST) == (BOTH[0], MANIFEST)
    assert route(FOCUS_MANIFEST) == (FOCUS_CFG, FOCUS_MANIFEST)
    assert route("cost/daily-amortized-cost/20261201-20261231/run/manifest.json") is None


def test_settings_without_focus_keep_working(monkeypatch):
    import azure_io
    monkeypatch.setenv("CUSTOMER_TENANT_ID", TENANT)
    monkeypatch.setenv("SOURCE_PREFIX", PREFIX)
    monkeypatch.setenv("ALLOWED_SUBSCRIPTION_IDS", SUB_A)
    monkeypatch.delenv("FOCUS_SOURCE_PREFIX", raising=False)
    assert [c.source_prefix for c in azure_io.load_configs()] == [PREFIX]
    monkeypatch.setenv("FOCUS_SOURCE_PREFIX", FOCUS_PREFIX)
    assert [c.cost_type for c in azure_io.load_configs()] == ["daily-actual-cost", FOCUS]


def _with_times(*sources):
    src = MemSource({n: b for s in sources for n, b in s.blobs.items()})
    src.modified = lambda name: T0
    return src


def test_scheduled_cli_runs_both_exports():
    import cli
    dest = MemDest()
    cli.run_scheduled(_with_times(_source(), _focus_source([SUB_A, SUB_B])), dest, BOTH)
    for cost_type in ("daily-actual-cost", FOCUS):
        assert f"{TENANT}/{SUB_A}/202612/{cost_type}/_current.json" in dest.blobs


def test_scheduled_cli_continues_after_a_failed_run_and_exits_non_zero():
    import cli
    bad_actual = _source({"dataRowCount": 6, "blobs": [{"blobName": f"{RUN}/part_1_0001.csv"}]})
    dest = MemDest()
    with pytest.raises(SystemExit, match=MANIFEST):
        cli.run_scheduled(_with_times(bad_actual, _focus_source([SUB_A])), dest, BOTH)
    assert f"{TENANT}/{SUB_A}/202612/daily-focus-cost/_current.json" in dest.blobs
    assert not any("daily-actual-cost/_current" in n for n in dest.blobs)


def test_scheduled_cli_publishes_actual_but_fails_when_focus_has_no_runs():
    import cli
    dest = MemDest()
    with pytest.raises(SystemExit, match=FOCUS_PREFIX):
        cli.run_scheduled(_with_times(_source()), dest, BOTH)
    assert f"{TENANT}/{SUB_A}/202612/daily-actual-cost/_current.json" in dest.blobs


def test_scheduled_cli_continues_when_one_export_cannot_be_listed():
    import cli
    src = _with_times(_source(), _focus_source([SUB_A]))
    listing = src.list

    def flaky(prefix):
        if prefix == PREFIX:
            raise OSError("denied")
        return listing(prefix)

    src.list = flaky
    dest = MemDest()
    with pytest.raises(SystemExit, match=PREFIX):
        cli.run_scheduled(src, dest, BOTH)
    assert f"{TENANT}/{SUB_A}/202612/daily-focus-cost/_current.json" in dest.blobs


def test_each_export_has_its_own_lock():
    names = []

    class LockNames(MemDest):
        @contextmanager
        def lock(self, name):
            names.append(name)
            yield lambda: None

    process_manifest(_source(), LockNames(), BOTH[0], MANIFEST, T0)
    process_manifest(_focus_source([SUB_A]), LockNames(), FOCUS_CFG, FOCUS_MANIFEST, T0)
    assert names == [f"{TENANT}/_locks/daily-actual-cost.lock", f"{TENANT}/_locks/daily-focus-cost.lock"]


def test_focus_run_without_any_readable_id_is_downloaded_only_once():
    dest = MemDest()
    first = process_manifest(_focus_source(["", "unreadable"]), dest, FOCUS_CFG, FOCUS_MANIFEST, T0)
    assert first["rows_without_subscription"] == 2
    src = CountingSource(_focus_source(["", "unreadable"]).blobs)
    assert process_manifest(src, dest, FOCUS_CFG, FOCUS_MANIFEST, T0)["subscriptions"] == "already published"
    assert src.opened == [FOCUS_MANIFEST]


@pytest.mark.parametrize("trigger,cost_type", [(MANIFEST, "daily-actual-cost"), (FOCUS_MANIFEST, FOCUS)])
def test_cli_trigger_picks_the_matching_export(monkeypatch, trigger, cost_type):
    import cli
    dest = MemDest()
    monkeypatch.setenv("SOURCE_ACCOUNT", "acct")
    monkeypatch.setenv("SOURCE_CONTAINER", "c")
    monkeypatch.setattr(cli, "load_configs", lambda: BOTH)
    monkeypatch.setattr(cli, "build_clients", lambda *a: (_with_times(_source(), _focus_source([SUB_A])), dest))
    monkeypatch.setattr("sys.argv", ["cli.py", "--trigger", trigger])
    cli.main()
    assert {n.split("/")[3] for n in dest.blobs if n.endswith("_current.json")} == {cost_type}


def test_run_without_any_allowed_subscription_is_downloaded_only_once():
    dest = MemDest()
    process_manifest(_focus_source([SUB_C]), dest, FOCUS_CFG, FOCUS_MANIFEST, T0)
    src = CountingSource(_focus_source([SUB_C]).blobs)
    assert process_manifest(src, dest, FOCUS_CFG, FOCUS_MANIFEST, T0)["subscriptions"] == "already published"
    assert src.opened == [FOCUS_MANIFEST]


def test_blank_ids_beside_other_subscriptions_do_not_cause_a_second_download():
    part = f"{RUN}/part_0_0001.csv"
    blobs = {part: _csv([_row(SUB_C, 1, "rg", 1), _row("", 2, "", 9)]),
             MANIFEST: json.dumps({"dataRowCount": 2, "blobs": [{"blobName": part}]}).encode()}
    dest = MemDest()
    assert process_manifest(MemSource(blobs), dest, CFG, MANIFEST, T0)["rows_without_subscription"] == 1
    src = CountingSource(blobs)
    assert process_manifest(src, dest, CFG, MANIFEST, T0)["subscriptions"] == "already published"
    assert src.opened == [MANIFEST]


def test_newer_run_with_only_blank_ids_does_not_block_an_older_run():
    newer = f"{PREFIX}20261201-20261231/run-newer"
    blobs = {f"{newer}/part.csv": _csv([_row("", 1, "", 9)]),
             f"{newer}/manifest.json": json.dumps(
                 {"dataRowCount": 1, "blobs": [{"blobName": f"{newer}/part.csv"}]}).encode()}
    dest = MemDest()
    process_manifest(MemSource(blobs), dest, CFG, f"{newer}/manifest.json", T0 + timedelta(hours=1))
    process_manifest(_source(), dest, CFG, MANIFEST, T0)
    pointer = f"{TENANT}/{SUB_A}/202612/daily-actual-cost/_current.json"
    published = dest.blobs[pointer]
    src = CountingSource(blobs)
    process_manifest(src, dest, CFG, f"{newer}/manifest.json", T0 + timedelta(hours=1))
    assert src.opened == [f"{newer}/manifest.json"]
    assert dest.blobs[pointer] == published


def test_scheduled_cli_continues_to_later_months_of_the_same_export():
    import cli
    bad = f"{PREFIX}20261101-20261130/r/manifest.json"
    dest = MemDest()
    with pytest.raises(SystemExit, match=bad):
        cli.run_scheduled(_with_times(MemSource({bad: b"{}"}), _source()), dest, [BOTH[0]])
    assert f"{TENANT}/{SUB_A}/202612/daily-actual-cost/_current.json" in dest.blobs


def test_function_publishes_a_focus_event_as_focus(monkeypatch):
    import function_app
    dest = MemDest()
    monkeypatch.setenv("SOURCE_ACCOUNT", "custexport01")
    monkeypatch.setenv("SOURCE_CONTAINER", "export-src")
    monkeypatch.setattr(function_app, "load_configs", lambda: BOTH)
    monkeypatch.setattr(function_app, "build_clients", lambda *a: (_with_times(_focus_source([SUB_A])), dest))
    handler = function_app.on_export_blob
    getattr(handler, "_function", handler).get_user_function()(_event(FOCUS_MANIFEST))
    assert f"{TENANT}/{SUB_A}/202612/daily-focus-cost/_current.json" in dest.blobs


def test_focus_prefix_error_names_the_focus_setting():
    with pytest.raises(ValueError, match="^FOCUS_SOURCE_PREFIX"):
        parse_configs(TENANT, PREFIX, "/", SUB_A)


# --- destination credential ----------------------------------------------------

def test_missing_secret_fails_instead_of_sending_another_identity(monkeypatch):
    import azure_io
    monkeypatch.setenv("LUMITURE_AUTH_TENANT_ID", TENANT)
    monkeypatch.setenv("LUMITURE_AUTH_CLIENT_ID", SUB_A)
    monkeypatch.setenv("LUMITURE_AUTH_CLIENT_SECRET", "")
    monkeypatch.delenv("LUMITURE_AUTH_USE_DEFAULT_CREDENTIAL", raising=False)
    with pytest.raises(RuntimeError, match="LUMITURE_AUTH_CLIENT_SECRET"):
        azure_io._destination_credential()
    monkeypatch.setenv("LUMITURE_AUTH_CLIENT_SECRET", "s3cret")
    assert type(azure_io._destination_credential()).__name__ == "ClientSecretCredential"
    monkeypatch.setenv("LUMITURE_AUTH_USE_DEFAULT_CREDENTIAL", "true")
    assert type(azure_io._destination_credential()).__name__ == "DefaultAzureCredential"
