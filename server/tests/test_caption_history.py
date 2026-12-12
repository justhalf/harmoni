"""Live caption replay across join, reconnect, and service boundaries."""

import asyncio
from unittest.mock import AsyncMock

import pytest

from models import ActiveSession, CaptionSubscription, ConnectionManager


def final_token(text: str) -> dict:
    return {"text": text, "is_final": True, "translation_status": "translation"}


def connect_message(session: ActiveSession, **options: object) -> CaptionSubscription:
    return CaptionSubscription(token=session.admin_token, caption_history=True, **options)


@pytest.mark.asyncio
async def test_replay_includes_service_opening_excludes_drafts_and_resumes_by_cursor(
    manager: ConnectionManager, session: ActiveSession
) -> None:
    session.session_start_ts = 1000.0
    session.soniox_activated = session.soniox_connected = True
    await manager.broadcast(session.caption_status_message())
    opening = {**final_token("opening line"), "start_ms": 0, "end_ms": 1200}
    await manager.broadcast({"tokens": [opening, final_token("<end>")]})

    recent_part = {**final_token("first part"), "start_ms": 3_600_000, "end_ms": 3_601_000}
    await manager.broadcast({"tokens": [recent_part, {"text": "draft", "is_final": False}]})
    fresh = AsyncMock()
    await manager.connect_caption_stream(fresh, session, connect_message(session))
    initial, history = [call.args[0] for call in fresh.send_json.await_args_list]
    assert initial["caption_state"] == "live"
    assert history == {
        "type": "caption_history",
        "session_started_at": 1000.0,
        "caption_sequence": 2,
        "discontinuity": False,
        "tokens": [opening, final_token("<end>"), recent_part],
    }

    await manager.broadcast({"tokens": [final_token(" of the line")]})
    assert fresh.send_json.await_args.args[0]["caption_sequence"] == 3
    resumed = AsyncMock()
    await manager.connect_caption_stream(
        resumed, session,
        connect_message(session, caption_history_session=1000.0, caption_history_after=2),
    )
    replay = resumed.send_json.await_args.args[0]
    assert replay["tokens"] == [final_token(" of the line")]
    assert replay["caption_sequence"] == 3
    assert replay["discontinuity"] is False

    missed = AsyncMock()
    await manager.connect_caption_stream(
        missed, session,
        connect_message(session, caption_history_session=1000.0, caption_history_after=1),
    )
    replay = missed.send_json.await_args.args[0]
    assert replay["tokens"] == [recent_part, final_token(" of the line")]
    assert replay["discontinuity"] is False


@pytest.mark.asyncio
async def test_replay_requires_passphrase_and_resets_for_the_next_service(
    manager: ConnectionManager, session: ActiveSession
) -> None:
    session.session_start_ts = 1000.0
    session.soniox_activated = session.soniox_connected = True
    await manager.broadcast(session.caption_status_message())
    await manager.broadcast({"tokens": [final_token("previous service")]})

    rejected = AsyncMock()
    assert not await manager.connect_caption_stream(
        rejected, session, CaptionSubscription(token="incorrect", caption_history=True)
    )
    rejected.send_json.assert_not_awaited()
    rejected.close.assert_awaited_once()

    session.soniox_connected = False
    session.soniox_reconnecting = True
    await manager.broadcast(session.caption_status_message())
    joined = AsyncMock()
    await manager.connect_caption_stream(joined, session, connect_message(session))
    replay = joined.send_json.await_args.args[0]
    assert [token["text"] for token in replay["tokens"]] == ["previous service", "<end>"]

    session.soniox_activated = session.soniox_reconnecting = False
    await manager.broadcast(session.caption_status_message())
    joined_after_end = AsyncMock()
    await manager.connect_caption_stream(joined_after_end, session, connect_message(session))
    assert joined_after_end.send_json.await_args.args[0] == replay

    session.session_start_ts = 2000.0
    session.soniox_activated = True
    await manager.broadcast(session.caption_status_message())
    joined_later = AsyncMock()
    await manager.connect_caption_stream(joined_later, session, connect_message(session))
    replay = joined_later.send_json.await_args.args[0]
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
        tasks.create_task(manager.connect_caption_stream(joined, session, connect_message(session)))
        await sending_status.wait()
        tasks.create_task(manager.broadcast({"tokens": [final_token("new live line")]}))
        release_status.set()

    assert [message.get("type") for message in messages] == ["status", "caption_history", None]
    assert messages[1]["tokens"] == []
    assert messages[2]["caption_sequence"] == 1
