"""Offline tests with synthetic data: python -m pytest -q"""

import csv
import gzip
import io
import json
import re

import pytest

import splitter
from splitter import process_manifest

TENANT = "11111111-2222-3333-4444-555555555555"
SUB_A = "aaaaaaaa-0000-0000-0000-000000000001"
SUB_B = "bbbbbbbb-0000-0000-0000-000000000002"
HEADER = ["InvoiceSectionName", "AccountName", "SubscriptionId", "SubscriptionName", "Date",
          "ResourceGroup", "CostInBillingCurrency", "BillingCurrencyCode"]
RUN = "exports/ea-daily/20261201-20261231/run-abc"
MANIFEST = f"{RUN}/manifest.json"


class MemSource:
    def __init__(self, blobs):
        self.blobs = blobs

    def list(self, prefix):
        return [n for n in self.blobs if n.startswith(prefix)]

    def open(self, name):
        return io.BytesIO(self.blobs[name])


class MemDest:
    def __init__(self):
        self.blobs = {}
        self.order = []

    def upload(self, name, data, overwrite=True):
        self.blobs[name] = data
        self.order.append(name)

    def read(self, name):
        return self.blobs.get(name)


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


def _source(extra_manifest_blobs=None):
    part0 = f"{RUN}/part_0_0001.csv.gz"
    part1 = f"{RUN}/part_1_0001.csv"
    blobs = {
        part0: _csv([_row(SUB_A, 1, "rg-a", 10), _row(SUB_B, 1, "rg-b", 5),
                     _row("", 1, "", 99)], gz=True, bom=True),
        part1: _csv([_row(SUB_A.upper(), 2, "rg-a", 11)]),
        "exports/ea-daily/20261201-20261231/run-old/part_0_0001.csv.gz": _csv([_row(SUB_A, 1, "x", 1)], gz=True),
    }
    names = extra_manifest_blobs or [part0, part1]
    blobs[MANIFEST] = json.dumps({"dataRowCount": 4, "blobs": [{"blobName": n} for n in names]}).encode()
    return MemSource(blobs)


def _loader_accepts(pointer_name, part):
    # Same part-path pattern LumiTure's loader accepts.
    prefix = pointer_name.rsplit("/", 1)[0] + "/"
    generations = f'{prefix.rsplit("/", 2)[0]}/_generations/daily-actual-cost/'
    part_re = re.compile(rf'{re.escape(generations)}[0-9A-Za-z-]+/'
                         rf'{re.escape("daily-actual-cost")}_part_\d{{4}}\.csv(\.gz)?')
    return part_re.fullmatch(part) is not None


def test_splits_by_subscription_and_publishes_pointer_last():
    dest = MemDest()
    summary = process_manifest(_source(), dest, TENANT, MANIFEST, "2026-12-17T01:00:00+00:00")

    assert summary["month"] == "202612"
    assert summary["rows_without_subscription"] == 1
    assert set(summary["subscriptions"]) == {SUB_A, SUB_B}
    for sub, rows in ((SUB_A, 2), (SUB_B, 1)):
        pointer_name = f"{TENANT}/{sub}/202612/daily-actual-cost/_current.json"
        pointer = json.loads(dest.blobs[pointer_name])
        assert pointer["parts"], pointer
        for part in pointer["parts"]:
            assert _loader_accepts(pointer_name, part)
            # every part of this subscription is uploaded before its pointer
            assert dest.order.index(part) < dest.order.index(pointer_name)
        body = [r for p in pointer["parts"] for r in _rows_of(dest.blobs[p])[1:]]
        assert len(body) == rows
        assert {r[2].lower() for r in body} == {sub}
        assert _rows_of(dest.blobs[pointer["parts"][0]])[0] == HEADER  # BOM stripped, header kept


def test_old_run_in_same_month_is_not_mixed_in():
    dest = MemDest()
    process_manifest(_source(), dest, TENANT, MANIFEST, "2026-12-17T01:00:00+00:00")
    pointer = json.loads(dest.blobs[f"{TENANT}/{SUB_A}/202612/daily-actual-cost/_current.json"])
    costs = sorted(r[6] for p in pointer["parts"] for r in _rows_of(dest.blobs[p])[1:])
    assert costs == ["10", "11"]


def test_redelivery_is_idempotent_and_older_run_does_not_overwrite():
    dest = MemDest()
    process_manifest(_source(), dest, TENANT, MANIFEST, "2026-12-17T01:00:00+00:00")
    again = process_manifest(_source(), dest, TENANT, MANIFEST, "2026-12-17T01:00:00+00:00")
    assert set(again["subscriptions"].values()) == {"already published"}
    older = process_manifest(_source(), dest, TENANT, MANIFEST, "2026-12-16T01:00:00+00:00")
    assert all(v.startswith("skipped: pointer holds newer run") for v in older["subscriptions"].values())


def test_manifest_listing_a_missing_part_fails_before_upload():
    dest = MemDest()
    with pytest.raises(ValueError, match="not present"):
        process_manifest(_source([f"{RUN}/part_0_0001.csv.gz", f"{RUN}/part_9.csv.gz"]),
                         dest, TENANT, MANIFEST, "2026-12-17T01:00:00+00:00")
    assert dest.blobs == {}


def test_allowlist_limits_what_is_sent():
    dest = MemDest()
    summary = process_manifest(_source(), dest, TENANT, MANIFEST, "2026-12-17T01:00:00+00:00",
                               allowed_subscriptions={SUB_B})
    assert set(summary["subscriptions"]) == {SUB_B}
    assert not any(SUB_A in n for n in dest.blobs)


def test_large_subscription_rolls_into_several_parts(monkeypatch):
    monkeypatch.setattr(splitter, "ROWS_PER_PART", 1)
    dest = MemDest()
    process_manifest(_source(), dest, TENANT, MANIFEST, "2026-12-17T01:00:00+00:00")
    pointer = json.loads(dest.blobs[f"{TENANT}/{SUB_A}/202612/daily-actual-cost/_current.json"])
    assert [p.rsplit("_", 1)[-1] for p in pointer["parts"]] == ["0000.csv.gz", "0001.csv.gz"]


def test_missing_subscription_column_fails():
    src = MemSource({f"{RUN}/p.csv": b"Date,Cost\n2026-12-01,1\n", MANIFEST: b"{}"})
    with pytest.raises(ValueError, match="No SubscriptionId column"):
        process_manifest(src, MemDest(), TENANT, MANIFEST, "2026-12-17T01:00:00+00:00")


def test_row_count_mismatch_with_manifest_publishes_nothing():
    src = _source()
    src.blobs[MANIFEST] = json.dumps({"dataRowCount": 5, "blobs": [
        {"blobName": f"{RUN}/part_0_0001.csv.gz"}, {"blobName": f"{RUN}/part_1_0001.csv"}]}).encode()
    dest = MemDest()
    with pytest.raises(ValueError, match="manifest declares 5"):
        process_manifest(src, dest, TENANT, MANIFEST, "2026-12-17T01:00:00+00:00")
    assert dest.blobs == {}


def test_unpartitioned_single_csv_is_a_whole_run():
    flat = "cost/daily-actual-cost/20261201-20261231/daily-actual-cost_0ab5.csv"
    src = MemSource({flat: _csv([_row(SUB_A, 1, "rg-a", 3), _row(SUB_B, 1, "rg-b", 4)])})
    dest = MemDest()
    summary = process_manifest(src, dest, TENANT, flat, "2026-12-17T01:00:00+00:00")
    assert summary["month"] == "202612" and summary["manifest_rows"] is None
    assert set(summary["subscriptions"]) == {SUB_A, SUB_B}


@pytest.mark.parametrize("name,expected", [
    ("cost/x/20261201-20261231/run/abc/manifest.json", True),
    ("cost/x/20261201-20261231/daily-actual-cost_1.csv", True),
    ("cost/x/20261201-20261231/run/abc/part_0_0001.csv", False),
    ("cost/x/notamonth/a.csv", False),
])
def test_run_trigger(name, expected):
    assert splitter.is_run_trigger(name) is expected


class TempFileSource(MemSource):
    """Hands out real temp files, like azure_io.BlobSource; their 'w+b' mode once fooled GzipFile."""

    def open(self, name):
        import tempfile
        tmp = tempfile.TemporaryFile()
        tmp.write(self.blobs[name])
        tmp.seek(0)
        return tmp


def test_gzip_parts_read_from_temp_files():
    src = TempFileSource(_source().blobs)
    summary = process_manifest(src, MemDest(), TENANT, MANIFEST, "2026-12-17T01:00:00+00:00")
    assert summary["rows_read"] == 4
