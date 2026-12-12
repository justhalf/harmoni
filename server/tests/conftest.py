"""Shared test fixtures for GPBB Harmoni server tests."""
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
    environment.setenv("HARMONI_DATA_DIR", str(Path(directory.name) / "data"))
    environment.setenv("HARMONI_RECORDINGS_DIR", str(Path(directory.name) / "recordings"))
    environment.setenv("HARMONI_ARCHIVE_URL", "")
    environment.setenv("HARMONI_INVITATION_KEY", base64.b64encode(b"i" * 32).decode("ascii"))
    environment.delenv("HARMONI_INVITATION_KEYS", raising=False)
    environment.delenv("HARMONI_INVITATION_KEY_ID", raising=False)
    config.add_cleanup(directory.cleanup)
    config.add_cleanup(environment.undo)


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
