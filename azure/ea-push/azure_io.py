"""Azure Blob adapters for splitter.Source / splitter.Destination, and settings from the environment."""

from __future__ import annotations

import io
import os
import tempfile

from azure.core.exceptions import ResourceNotFoundError
from azure.identity import CertificateCredential, ClientSecretCredential, DefaultAzureCredential
from azure.storage.blob import BlobServiceClient, ContainerClient


class BlobSource:
    """The customer's own export container, read with the Function's managed identity by default."""

    def __init__(self, container: ContainerClient):
        self.container = container

    def list(self, prefix: str) -> list[str]:
        return [b.name for b in self.container.list_blobs(name_starts_with=prefix)]

    def open(self, name: str) -> io.BufferedIOBase:
        # Spool to disk so a large part never sits in memory whole.
        tmp = tempfile.TemporaryFile()
        self.container.get_blob_client(name).download_blob(max_concurrency=4).readinto(tmp)
        tmp.seek(0)
        return tmp

    def modified(self, name: str) -> str:
        return self.container.get_blob_client(name).get_blob_properties().last_modified.isoformat()


class BlobDestination:
    """LumiTure's container. Writes need Storage Blob Data Contributor on the tenant's folder."""

    def __init__(self, container: ContainerClient):
        self.container = container

    def upload(self, name: str, data: bytes, overwrite: bool = True) -> None:
        self.container.get_blob_client(name).upload_blob(data, overwrite=overwrite)

    def read(self, name: str) -> bytes | None:
        try:
            return self.container.get_blob_client(name).download_blob().readall()
        except ResourceNotFoundError:
            return None


def _destination_credential():
    tenant = os.getenv("LUMITURE_AUTH_TENANT_ID")
    client = os.getenv("LUMITURE_AUTH_CLIENT_ID")
    if tenant and client and os.getenv("LUMITURE_AUTH_CERT_PATH"):
        return CertificateCredential(tenant, client, os.environ["LUMITURE_AUTH_CERT_PATH"])
    if tenant and client and os.getenv("LUMITURE_AUTH_CLIENT_SECRET"):
        return ClientSecretCredential(tenant, client, os.environ["LUMITURE_AUTH_CLIENT_SECRET"])
    return DefaultAzureCredential()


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


def allowed_subscriptions() -> set[str] | None:
    raw = os.getenv("ALLOWED_SUBSCRIPTION_IDS", "").strip()
    return {s.strip().lower() for s in raw.split(",") if s.strip()} or None
