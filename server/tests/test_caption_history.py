"""Admin caption replay across join, reconnect, and service boundaries."""

import asyncio
from unittest.mock import AsyncMock

import pytest

from models import ActiveSession, ConnectionManager


def final_token(text: str) -> dict:
    return {"text": text, "is_final": True, "translation_status": "translation"}


async def admin_snapshot(manager: ConnectionManager, session: ActiveSession) -> dict:
    socket = AsyncMock()
    await manager.connect_admin_captions(socket, session)
    status, history, health = [call.args[0] for call in socket.send_json.await_args_list]
    assert status == session.caption_status_message()
    assert health["type"] == "health"
    await manager.disconnect_admin_captions(socket)
    return history


@pytest.mark.asyncio
async def test_admin_replay_includes_service_opening_and_excludes_drafts(
    manager: ConnectionManager, session: ActiveSession
) -> None:
    session.session_start_ts = 1000.0
    session.soniox_activated = session.soniox_connected = True
    await manager.broadcast(session.caption_status_message())
    opening = {**final_token("opening line"), "start_ms": 0, "end_ms": 1200}
    await manager.broadcast({"tokens": [opening, final_token("<end>")]})

    recent_part = {**final_token("first part"), "start_ms": 3_600_000, "end_ms": 3_601_000}
    await manager.broadcast({"tokens": [recent_part, {"text": "draft", "is_final": False}]})
    history = await admin_snapshot(manager, session)
    assert history == {
        "type": "caption_history",
        "session_started_at": 1000.0,
        "caption_sequence": 2,
        "discontinuity": False,
        "tokens": [opening, final_token("<end>"), recent_part],
    }

    await manager.broadcast({"tokens": [final_token(" of the line")]})
    replay = await admin_snapshot(manager, session)
    assert replay["tokens"] == [*history["tokens"], final_token(" of the line")]
    assert replay["caption_sequence"] == 3


@pytest.mark.asyncio
async def test_admin_replay_resets_for_the_next_service(
    manager: ConnectionManager, session: ActiveSession
) -> None:
    session.session_start_ts = 1000.0
    session.soniox_activated = session.soniox_connected = True
    await manager.broadcast(session.caption_status_message())
    await manager.broadcast({"tokens": [final_token("previous service")]})

    session.soniox_connected = False
    session.soniox_reconnecting = True
    await manager.broadcast(session.caption_status_message())
    replay = await admin_snapshot(manager, session)
    assert [token["text"] for token in replay["tokens"]] == ["previous service", "<end>"]

    session.soniox_activated = session.soniox_reconnecting = False
    await manager.broadcast(session.caption_status_message())
    assert await admin_snapshot(manager, session) == replay

    session.session_start_ts = 2000.0
    session.soniox_activated = True
    # A dashboard can join just before the new service's first status packet.
    assert (await admin_snapshot(manager, session))["tokens"] == []
    await manager.broadcast(session.caption_status_message())
    replay = await admin_snapshot(manager, session)
    assert replay["session_started_at"] == 2000.0
    assert replay["caption_sequence"] == 0
    assert not replay["tokens"]


@pytest.mark.asyncio
async def test_new_live_packet_waits_until_snapshot_is_sent(
    manager: ConnectionManager, session: ActiveSession
) -> None:
    session.session_start_ts = 1000.0
    session.soniox_activated = session.soniox_connected = True
    await manager.broadcast(session.caption_status_message())

    sending_status = asyncio.Event()
    release_status = asyncio.Event()
    messages: list[dict] = []

    async def send_json(message: dict) -> None:
        if message.get("type") == "status":
            sending_status.set()
            await release_status.wait()
        messages.append(message)

    joined = AsyncMock()
    joined.send_json.side_effect = send_json
    async with asyncio.timeout(2), asyncio.TaskGroup() as tasks:
        tasks.create_task(manager.connect_admin_captions(joined, session))
        await sending_status.wait()
        tasks.create_task(manager.broadcast({"tokens": [final_token("new live line")]}))
        release_status.set()

    assert [message.get("type") for message in messages] == ["status", "caption_history", "health", None]
    assert messages[1]["tokens"] == []
    assert messages[3]["caption_sequence"] == 1
