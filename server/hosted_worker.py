"""One-shot, provider-neutral archive upload and edition delivery worker."""

import argparse
import importlib
import json
import os
import sys
from pathlib import Path
from typing import Any
from urllib.parse import urlsplit

import httpx

from clip_result import PassageClip
from hosted_archive import AUDIO_CALLBACK, ArchiveTransfer, MAX_WIRE_BYTES, sign, verify
from hosted_editorial import HostedError, HostedStore, MailProvider, canonical_json
from service_store import ServiceStore


def _archive_url(raw: str) -> str:
    target = urlsplit(raw)
    is_loopback = target.scheme == "http" and target.hostname in {"127.0.0.1", "::1", "localhost"}
    if (target.scheme != "https" and not is_loopback) or not target.hostname or target.username or target.password:
        raise ValueError("Configure a secure archive origin.")
    if target.path not in ("", "/") or target.query or target.fragment:
        raise ValueError("Configure an archive origin without a path or query.")
    return raw.rstrip("/") + "/api/archive/v1/transfer"


def upload(
    archive: ArchiveTransfer, destination: str, key: bytes, clip_provider: AUDIO_CALLBACK | None = None,
) -> int:
    archive.scan(clip_provider)
    uploaded = 0
    after = 0
    endpoint = _archive_url(destination)
    with httpx.Client(timeout=30, follow_redirects=False) as client:
        while envelopes := archive.pending(after):
            for envelope in envelopes:
                after = envelope["sequence"]
                payload = canonical_json(envelope).encode()
                if len(payload) > MAX_WIRE_BYTES:
                    raise HostedError(413, "An archive item is too large to transfer.")
                response = client.post(endpoint, content=payload, headers={
                    "Content-Type": "application/json", "X-Harmoni-Signature": sign(key, "transfer", payload),
                })
                response.raise_for_status()
                verify(key, "receipt", response.content, response.headers.get("x-harmoni-signature", ""))
                archive.acknowledge(envelope, response.json())
                uploaded += 1
    return uploaded


def _provider() -> MailProvider:
    reference = os.environ["HARMONI_MAIL_FACTORY"]
    module, separator, name = reference.partition(":")
    if not separator:
        raise ValueError("HARMONI_MAIL_FACTORY must identify a module and callable.")
    return getattr(importlib.import_module(module), name)()


def _archive_hosted() -> HostedStore:
    root = Path(os.environ.get("HARMONI_ARCHIVE_DATA_DIR", "harmoni_data/archive"))
    return HostedStore(ServiceStore(root / "harmoni.sqlite3"))


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    actions = parser.add_subparsers(dest="action", required=True)
    upload_command = actions.add_parser("upload")
    upload_command.add_argument("--retry-audio-for", metavar="SERVICE_ID")
    jobs = actions.add_parser("jobs")
    jobs.add_argument("--limit", type=int, default=30)
    deliver = actions.add_parser("deliver")
    deliver.add_argument("--limit", type=int, default=25)
    reconcile = actions.add_parser("reconcile")
    reconcile.add_argument("edition_id")
    reconcile.add_argument("subscription_id")
    args = parser.parse_args()
    outcome: dict[str, Any]
    try:
        if args.action == "upload":
            root = Path(os.environ.get("HARMONI_DATA_DIR", "harmoni_data"))
            from recording import passage_clip

            services = ServiceStore(root / "harmoni.sqlite3")
            archive = ArchiveTransfer(HostedStore(services))

            def read_clip(service_id: str, passage_id: str, context: int) -> PassageClip | None:
                ranges = services.passage_detail(service_id, passage_id)["audio_ranges"]
                return passage_clip(service_id, ranges, context)

            clips_enabled = os.environ.get("HARMONI_ARCHIVE_CLIPS") == "1"
            if args.retry_audio_for:
                if not clips_enabled:
                    raise ValueError("Enable the approved audio transfer first.")
                archive.queue_service(args.retry_audio_for, read_clip)
            count = upload(archive, os.environ["HARMONI_ARCHIVE_URL"], os.environ["HARMONI_ARCHIVE_KEY"].encode(),
                           read_clip if clips_enabled else None)
            outcome = {"archive_items_acknowledged": count}
        elif args.action == "deliver":
            hosted = _archive_hosted()
            provider = _provider()
            sender = os.environ["HARMONI_MAIL_FROM"]
            count = 0
            while count < args.limit and hosted.process_delivery(provider, sender=sender):
                count += 1
            outcome = {"delivery_jobs_processed": count}
        elif args.action == "jobs":
            with _archive_hosted().services.connection() as connection:
                rows = connection.execute(
                    """SELECT edition_id,subscription_id,state,attempts FROM hosted_deliveries
                       WHERE state IN ('queued','failed','uncertain','sending')
                       ORDER BY updated_at DESC LIMIT ?""", (max(1, min(args.limit, 100)),),
                )
                outcome = {"delivery_jobs": [dict(row) for row in rows]}
        else:
            reconciled = _archive_hosted().reconcile_delivery(_provider(), args.edition_id, args.subscription_id)
            outcome = {"delivery_reconciled": reconciled}
    except (OSError, KeyError, ValueError, HostedError, httpx.HTTPError) as exc:
        print(f"Worker did not complete ({type(exc).__name__}). Pending work is retained.", file=sys.stderr)
        return 1
    print(json.dumps(outcome))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
