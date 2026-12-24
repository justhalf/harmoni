"""Shared test fixtures for GPBB Harmoni server tests."""
import asyncio
import base64
import os
import sys
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import AsyncMock, MagicMock, patch

import pytest

# Add server directory to path so we can import modules directly
sys.path.insert(0, os.path.join(os.path.dirname(__file__), '..'))

# Set ADMIN_PASSWORD before importing main (it raises ValueError if unset)
os.environ["ADMIN_PASSWORD"] = "test-admin-password"

from models import ActiveSession, ConnectionManager


def pytest_configure(config: pytest.Config) -> None:
    # The app opens its SQLite database during import, before test fixtures run.
    directory = TemporaryDirectory(prefix="harmoni-tests-")
    environment = pytest.MonkeyPatch()
    environment.setenv("PYTHON_DOTENV_DISABLED", "1")
    environment.setenv("SONIOX_API_KEY", "local-test-key")
    environment.setenv("SONIOX_REGION", "jp")
    environment.setenv("HARMONI_DATA_DIR", str(Path(directory.name) / "data"))
    environment.setenv("HARMONI_RECORDINGS_DIR", str(Path(directory.name) / "recordings"))
    environment.delenv("HARMONI_D1_PROFILE", raising=False)
    environment.delenv("HARMONI_PRODUCER_GRANTS", raising=False)
    environment.setenv("HARMONI_INVITATION_KEY", base64.b64encode(b"i" * 32).decode("ascii"))
    environment.delenv("HARMONI_INVITATION_KEYS", raising=False)
    environment.delenv("HARMONI_INVITATION_KEY_ID", raising=False)
    config.add_cleanup(directory.cleanup)
    config.add_cleanup(environment.undo)


@pytest.fixture
def isolated_booth(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """Keep registered routes on the same store but isolate each booth's service day."""
    import main
    from service_store import ServiceStore

    fresh = ServiceStore(tmp_path / "booth.sqlite3")
    monkeypatch.setattr(main.store, "path", fresh.path)
    monkeypatch.setattr(main, "admin_sessions", {})
    # Each TestClient lifespan has its own event loop.
    monkeypatch.setattr(main, "service_controls_lock", asyncio.Lock())


@pytest.fixture
def session():
    """Fresh ActiveSession with default values."""
    return ActiveSession(admin_token="test-audience-passphrase")


@pytest.fixture
def manager():
    """Fresh ConnectionManager with no connections."""
    return ConnectionManager()


@pytest.fixture
def mock_websocket():
    """Creates a mock WebSocket that supports send_json, close, and receive_json."""
    ws = AsyncMock()
    ws.send_json = AsyncMock()
    ws.send_bytes = AsyncMock()
    ws.close = AsyncMock()
    ws.receive_json = AsyncMock()
    ws.receive_text = AsyncMock()
    return ws
