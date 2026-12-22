"""Always-available archival API. The booth still owns live capture and Admin."""

import hmac
import json
import os
import sqlite3
from pathlib import Path
from typing import Any

from fastapi import FastAPI, Header, HTTPException
from fastapi.responses import JSONResponse

from hosted_api import load_producer_grants, make_hosted_router
from hosted_archive import ArchiveTransfer
from hosted_editorial import HostedStore
from invitation_authority import DEFAULT_VERIFIER_ORIGIN, configured_origin, invitation_key_settings
from service_api import make_service_router
from service_store import DomainError, ServiceStore


class ArchiveServiceStore(ServiceStore):
    """Use the common access rules once the required text and access receipts exist."""

    @staticmethod
    def _ready(connection: sqlite3.Connection, service_id: str) -> bool:
        return connection.execute(
            """SELECT COUNT(*) FROM hosted_receipts
               WHERE service_id=? AND component IN ('transcript','eligibility')""", (service_id,),
        ).fetchone()[0] == 2

    def authorize_reader(
        self, identity: str | None, service_id: str, connection: sqlite3.Connection | None = None,
    ) -> str:
        if connection is None:
            with self.transaction(write=False) as db:
                return self.authorize_reader(identity, service_id, db)
        reader = super().authorize_reader(identity, service_id, connection)
        if not self._ready(connection, service_id):
            raise DomainError(404, "Service access unavailable.")
        service = self._service(connection, service_id)
        latest_day = connection.execute("SELECT MAX(day) FROM hosted_day_checkpoints").fetchone()[0]
        if latest_day and service["day"] < latest_day:
            association = connection.execute(
                """SELECT 1 FROM attendance WHERE reader_id=? AND service_id=? UNION ALL
                   SELECT 1 FROM archive_grants WHERE reader_id=? AND service_id=?""",
                (reader, service_id, reader, service_id),
            ).fetchone()
            if association is None:
                raise DomainError(404, "Service access unavailable.")
        return reader

    def resolve_reader(
        self, identity: str | None, service_id: str | None = None, *, join: bool = False,
    ) -> dict[str, Any]:
        with self.transaction(write=False) as connection:
            reader_id = self._reader(connection, identity)
            day = connection.execute(
                """SELECT d.*, c.service_state FROM service_days d
                   LEFT JOIN hosted_day_checkpoints c USING(day) ORDER BY d.day DESC LIMIT 1""",
            ).fetchone()
            if day and service_id is None:
                attended = connection.execute(
                    """SELECT 1 FROM attendance a JOIN services s USING(service_id)
                       WHERE a.reader_id=? AND s.day=?""", (reader_id, day["day"]),
                ).fetchone()
                if not attended:
                    if day["final_service_id"] and not self._ready(connection, day["final_service_id"]):
                        return {"phase": "pending", "service": None, "services": [], "current_service": None}
                    if not day["final_service_id"] and day["service_state"]:
                        phase = "waiting" if day["service_state"] == "ended" else "pending"
                        return {"phase": phase, "service": None, "services": [], "current_service": None}
        result = super().resolve_reader(identity, service_id, join=join)
        with self.transaction(write=False) as connection:
            result["services"] = [service for service in result["services"]
                                  if self._ready(connection, service["service_id"])]
            selected = result["service"]
            if selected and not self._ready(connection, selected["service_id"]):
                return {"phase": "pending", "service": None, "services": result["services"], "current_service": None}
            if selected:
                # Only this archive origin can offer the hosted edition endpoint.
                selected["archive_editions"] = True
        return result

    def _verifier_services(self, db: sqlite3.Connection) -> list[dict[str, Any]]:
        return [service for service in super()._verifier_services(db) if self._ready(db, service["service_id"])]

    def verifier_assignment(
        self, token: str | None, service_id: str | None = None,
        connection: sqlite3.Connection | None = None,
    ) -> dict[str, Any]:
        if connection is None:
            with self.transaction(write=False) as db:
                return self.verifier_assignment(token, service_id, db)
        assignment = super().verifier_assignment(token, service_id, connection)
        if assignment["service_id"] and not self._ready(connection, assignment["service_id"]):
            raise DomainError(404, "The service transfer is pending.")
        return assignment

    def _check_invitation_service(self, db: sqlite3.Connection, service_id: str) -> None:
        if not self._ready(db, service_id):
            raise DomainError(503, "The service transfer is pending.")


    def flag_cases(self, token: str | None, service_id: str) -> list[dict[str, Any]]:
        cases = super().flag_cases(token, service_id)
        with self.connection() as connection:
            edition = connection.execute(
                "SELECT passages FROM hosted_editions WHERE service_id=? ORDER BY number DESC LIMIT 1", (service_id,),
            ).fetchone()
        if edition:
            current = {row["passage_id"]: row for row in json.loads(edition["passages"])}
            for case in cases:
                if case["passage_id"] in current:
                    case["current"] = current[case["passage_id"]]
        return cases


def create_app(
    data_dir: Path,
    *,
    passphrase: str | None,
    transfer_key: bytes | None = None,
    maintainer_token: str | None = None,
    invitation_keys: dict[str, bytes] | None = None,
    invitation_key_id: str | None = None,
    revoked_invitation_key_ids: set[str] | None = None,
    verifier_base_url: str = DEFAULT_VERIFIER_ORIGIN,
) -> FastAPI:
    if transfer_key is not None and len(transfer_key) < 32:
        raise ValueError("HARMONI_ARCHIVE_KEY must be at least 32 bytes.")
    services = ArchiveServiceStore(
        data_dir / "harmoni.sqlite3", invitation_keys=invitation_keys, invitation_key_id=invitation_key_id,
        revoked_invitation_key_ids=revoked_invitation_key_ids,
    )
    hosted = HostedStore(services, archive_authority=True)
    archive = ArchiveTransfer(hosted)
    application = FastAPI(title="GPBB Harmoni archive", docs_url=None, redoc_url=None, openapi_url=None)
    application.state.services = services
    application.state.hosted = hosted
    application.state.archive = archive

    def authorize_maintenance(authorization: str | None = Header(None)) -> None:
        expected = f"Bearer {maintainer_token}".encode()
        if not maintainer_token or not authorization or not hmac.compare_digest(authorization.encode(), expected):
            raise HTTPException(404, "Archive operation unavailable.")

    @application.get("/health", include_in_schema=False)
    def health() -> JSONResponse:
        return JSONResponse({"status": "ok", "role": "archive", "protocol": 1}, headers={"Cache-Control": "no-store"})

    # The archive overrides flag validation so it can validate the edition a
    # reader actually saw. Other routes retain their established wire shape.
    application.include_router(make_hosted_router(
        hosted, archive=archive, transfer_key=transfer_key, reader_flags=True,
        producer_grants=load_producer_grants(),
    ))
    service_routes = make_service_router(
        services, authorize_maintenance, lambda: passphrase, lambda: "archive", clip_provider=archive.clip, variable_clip_context=False,
        email_delivery=hosted.email_delivery, verifier_base_url=configured_origin(verifier_base_url),
    )
    allowed_maintenance = {
        "/api/admin/services/{service_id}/invitations",
        "/api/admin/services/{service_id}/invitations/{invitation_id}",
        "/api/admin/services/{service_id}/invitations/{invitation_id}/reveal",
        "/api/admin/services/{service_id}/invitations/{invitation_id}/replace",
        "/api/admin/services/{service_id}/verifiers/{verifier_id}/list-entry",
        "/api/admin/services/{service_id}/assignments/{assignment_id}",
        "/api/admin/services/{service_id}/assignments/{assignment_id}/sessions/{session_id}",
    }
    for route in service_routes.routes:
        if route.path == "/api/viewer/services/{service_id}/passages/{passage_id}/flags":
            continue
        roster_read = route.path == "/api/admin/verifiers" and "GET" in route.methods
        if roster_read or route.path.startswith(("/api/viewer/", "/api/verifier/")) or route.path in allowed_maintenance:
            application.router.routes.append(route)
    return application


def app_from_environment() -> FastAPI:
    target = Path(os.environ.get("HARMONI_ARCHIVE_DATA_DIR", "harmoni_data/archive"))
    raw_key = os.environ.get("HARMONI_ARCHIVE_KEY")
    return create_app(target, passphrase=os.environ.get("HARMONI_AUDIENCE_PASSPHRASE"),
                      transfer_key=raw_key.encode() if raw_key else None,
                      maintainer_token=os.environ.get("HARMONI_ARCHIVE_MAINTAINER_TOKEN"),
                      verifier_base_url=os.getenv("HARMONI_VERIFIER_ORIGIN", DEFAULT_VERIFIER_ORIGIN),
                      **invitation_key_settings())


# Build only when the ASGI server invokes the factory. A CLI sender can import
# the archive modules without initializing an archive database in the booth.
