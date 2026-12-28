"""Azure Blob adapters for splitter.Source / splitter.Destination, and settings from the environment."""

from __future__ import annotations

import logging
import os
import tempfile
import threading
import time
from contextlib import contextmanager
from datetime import datetime
from typing import BinaryIO, Callable, Iterator

from azure.core import MatchConditions
from azure.core.exceptions import AzureError, HttpResponseError, ResourceExistsError, ResourceNotFoundError
from azure.identity import ClientSecretCredential, DefaultAzureCredential
from azure.storage.blob import BlobServiceClient, ContainerClient

from splitter import BlobInfo, Config, LockBusy, parse_configs

log = logging.getLogger("ea_export_push")

LOCK_LEASE_SECONDS = 60
LOCK_RENEW_SECONDS = 20
LOCK_WAIT_SECONDS = 20  # below Event Grid's delivery timeout, so a busy lock fails fast and is redelivered
LOCK_POLL_SECONDS = 3


class BlobSource:
    """The customer's own export container, read with the Function's managed identity by default."""

    def __init__(self, container: ContainerClient):
        self.container = container

    def list(self, prefix: str) -> list[str]:
        return [b.name for b in self.container.list_blobs(name_starts_with=prefix)]

    def open(self, name: str) -> BinaryIO:
        # Spool to disk so a large part never sits in memory whole.
        tmp = tempfile.TemporaryFile()
        self.container.get_blob_client(name).download_blob(max_concurrency=4).readinto(tmp)
        tmp.seek(0)
        return tmp

    def modified(self, name: str) -> datetime:
        return self.container.get_blob_client(name).get_blob_properties().last_modified


class BlobDestination:
    """LumiTure's container. The identity LumiTure issues can write only under this tenant's prefix."""

    def __init__(self, container: ContainerClient):
        self.container = container

    def read(self, name: str) -> tuple[bytes | None, str | None]:
        try:
            downloader = self.container.get_blob_client(name).download_blob()
        except ResourceNotFoundError:
            return None, None
        return downloader.readall(), downloader.properties.etag

    def put_part(self, name: str, data: BinaryIO) -> bool:
        try:
            self.container.get_blob_client(name).upload_blob(data, overwrite=False, max_concurrency=4)
        except ResourceExistsError:
            return False  # a published part is never rewritten under a reader
        return True

    def put_pointer(self, name: str, data: bytes, etag: str | None) -> bool:
        blob = self.container.get_blob_client(name)
        try:
            if etag is None:
                blob.upload_blob(data, overwrite=False)
            else:
                blob.upload_blob(data, overwrite=True, etag=etag, match_condition=MatchConditions.IfNotModified)
        except HttpResponseError as e:
            if e.status_code in (409, 412):
                return False
            raise
        return True

    def list(self, prefix: str) -> list[BlobInfo]:
        return [BlobInfo(b.name, b.creation_time) for b in self.container.list_blobs(name_starts_with=prefix)]

    def delete(self, name: str) -> None:
        try:
            self.container.delete_blob(name)
        except ResourceNotFoundError:
            pass

    @contextmanager
    def lock(self, name: str) -> Iterator[Callable[[], None]]:
        """Hold a lease on name for the whole run; yields renew(), which fails if the lease was lost."""
        blob = self.container.get_blob_client(name)
        try:
            blob.upload_blob(b"", overwrite=False)
        except HttpResponseError as e:
            if e.status_code not in (409, 412):  # already exists, possibly leased
                raise
        deadline = time.monotonic() + LOCK_WAIT_SECONDS
        while True:
            try:
                lease = blob.acquire_lease(lease_duration=LOCK_LEASE_SECONDS)
                break
            except HttpResponseError as e:
                if e.status_code != 409:
                    raise
                if time.monotonic() >= deadline:
                    raise LockBusy(name) from e
                time.sleep(LOCK_POLL_SECONDS)

        stop = threading.Event()
        keeper = threading.Thread(target=_keep_renewing, args=(lease, stop, name), daemon=True)
        keeper.start()

        def renew() -> None:
            try:
                lease.renew()
            except HttpResponseError as e:
                raise LockBusy(f"lost the lease on {name}: {e}") from e

        try:
            yield renew
        finally:
            stop.set()
            keeper.join(timeout=LOCK_RENEW_SECONDS)
            try:
                lease.release()
            except AzureError as e:
                log.warning("Could not release %s (it expires on its own): %s", name, e)


def _keep_renewing(lease, stop: threading.Event, name: str) -> None:
    while not stop.wait(LOCK_RENEW_SECONDS):
        try:
            lease.renew()
        except AzureError as e:
            log.warning("Could not renew %s: %s", name, e)


def _destination_credential():
    """The per-customer identity LumiTure issued. No silent fallback: a missing secret must not send another identity."""
    names = ("LUMITURE_AUTH_TENANT_ID", "LUMITURE_AUTH_CLIENT_ID", "LUMITURE_AUTH_CLIENT_SECRET")
    if os.getenv("LUMITURE_AUTH_USE_DEFAULT_CREDENTIAL", "").lower() == "true":
        return DefaultAzureCredential()  # testing against your own storage only
    values = [os.getenv(n, "").strip() for n in names]
    missing = [n for n, v in zip(names, values) if not v]
    if missing:
        raise RuntimeError(f"Missing setting(s) {missing}: set the identity LumiTure gave you")
    return ClientSecretCredential(*values)


def build_clients(source_account: str, source_container: str) -> tuple[BlobSource, BlobDestination]:
    src = BlobServiceClient(f"https://{source_account}.blob.core.windows.net", credential=DefaultAzureCredential())
    dst = BlobServiceClient(
        f"https://{os.environ['LUMITURE_STORAGE_ACCOUNT']}.blob.core.windows.net",
        credential=_destination_credential(),
    )
    return (
        BlobSource(src.get_container_client(source_container)),
        BlobDestination(dst.get_container_client(os.environ["LUMITURE_CONTAINER"])),
    )


def load_configs() -> list[Config]:
    return parse_configs(
        os.getenv("CUSTOMER_TENANT_ID", ""),
        os.getenv("SOURCE_PREFIX", ""),
        os.getenv("FOCUS_SOURCE_PREFIX", ""),
        os.getenv("ALLOWED_SUBSCRIPTION_IDS", ""),
    )
