"""Enumerate and monitor the booth input outside the service runtime."""

import asyncio
import base64
import json
import os
import sys
from array import array
from pathlib import Path
from threading import Event, Thread
from typing import Any


def read_request() -> dict[str, Any]:
    # Windows PowerShell 5.1 can prepend a UTF-8 BOM to redirected stdin.
    # json.loads detects that marker on bytes but rejects it on decoded text.
    request = json.loads(sys.stdin.buffer.readline())
    if not isinstance(request, dict):
        raise ValueError("Expected a JSON object.")
    return request


def emit(value: Any) -> None:
    print(json.dumps(value), flush=True)


def devices(interface: Any) -> list[dict[str, Any]]:
    result = []
    try:
        default = interface.get_default_input_device_info()["index"]
    except OSError:
        default = None
    for index in range(interface.get_device_count()):
        device = interface.get_device_info_by_index(index)
        channels = device["maxInputChannels"]
        host = interface.get_host_api_info_by_index(device["hostApi"])["name"]
        if channels > 0 and host != "Windows WDM-KS":
            result.append({
                "index": index, "name": device["name"], "host_api": host,
                "channels": channels, "sample_rate": round(device["defaultSampleRate"]),
                "default": index == default,
            })
    return result


def match_device(descriptor: dict[str, Any], candidates: list[dict[str, Any]]) -> list[dict[str, Any]]:
    keys = ("name", "host_api", "channels", "sample_rate")
    return [device for device in candidates if all(device[key] == descriptor[key] for key in keys)]


def monitor(pyaudio: Any, descriptor: dict[str, Any]) -> None:
    stop = Event()

    def watch_stdin() -> None:
        # A raw read cannot hold Python's buffered stdin lock at shutdown.
        try:
            os.read(sys.stdin.fileno(), 1)
        finally:
            stop.set()

    Thread(target=watch_stdin, daemon=True).start()
    while not stop.is_set():
        try:
            interface = pyaudio.PyAudio()
            try:
                candidates = match_device(descriptor, devices(interface))
                if len(candidates) == 1 and not stop.is_set():
                    monitor_frames(interface, candidates[0], pyaudio.paInt16, stop)
                elif not stop.is_set():
                    emit({"state": "Disconnected" if not candidates else "Ambiguous input", "level": 0})
            finally:
                interface.terminate()
        except OSError:
            # Devices can disappear during enumeration, reading or cleanup.
            emit({"state": "Disconnected", "level": 0})
        stop.wait(0.8)


def monitor_frames(interface: Any, device: dict[str, Any], sample_format: int, stop: Event) -> None:
    size = max(256, device["sample_rate"] // 12)
    try:
        stream = interface.open(
            format=sample_format, channels=device["channels"], rate=device["sample_rate"],
            input=True, input_device_index=device["index"], frames_per_buffer=size,
        )
    except OSError as error:
        detail = str(error).lower()
        if "permission" in detail or "access denied" in detail:
            state = "Permission denied"
        elif "busy" in detail:
            state = "Busy"
        else:
            state = "Input unavailable"
        emit({"state": state, "level": 0})
        return
    try:
        while not stop.is_set():
            samples = array("h", stream.read(size, exception_on_overflow=False))
            peak = max((abs(sample) for sample in samples), default=0)
            emit({"state": "Listening" if peak > 250 else "No signal", "level": round(100 * peak / 32768)})
    finally:
        try:
            stream.stop_stream()
        finally:
            stream.close()


async def check_key(key: str, region: str) -> None:
    os.environ.update(SONIOX_API_KEY=key, SONIOX_REGION=region)
    from soniox_client import _make_soniox_client, _translation_config

    try:
        async with asyncio.timeout(12):
            async with _make_soniox_client() as client:
                async with client.realtime.stt.connect(config=_translation_config(16000, 1)) as stream:
                    await stream.send_byte_chunk(b"\x00\x00" * 1600)
                    await stream.finish()
                    async for event in stream.receive_events():
                        if event.error_code:
                            emit({"state": "Key or project permission rejected"})
                            return
                        if event.finished:
                            emit({"state": "Real-time access verified", "verified": True, "region": region})
                            return
        emit({"state": "Verification stream ended before confirmation"})
    except TimeoutError:
        emit({"state": "Soniox verification timed out"})
    except Exception as error:
        status = getattr(error, "status_code", None) or getattr(getattr(error, "response", None), "status_code", None)
        emit({"state": "Key rejected. Check the project region and permissions." if status in (401, 403)
              else "Soniox is unavailable. Check your connection and project region."})


def main(action: str) -> None:
    if action in ("get-passphrase", "set-passphrase", "replace-unreadable-passphrase"):
        from audience_access import AudiencePassphraseUnreadable
        from service_store import DomainError, ServiceStore

        value = base64.b64decode(read_request()["value"], validate=True).decode()
        store = ServiceStore(Path(os.environ["HARMONI_DATA_DIR"]) / "harmoni.sqlite3")
        try:
            if action != "get-passphrase":
                store.set_booth_passphrase(value, replace_unreadable=action == "replace-unreadable-passphrase")
            emit({"state": "ready", "passphrase": store.booth_passphrase(value)})
        except AudiencePassphraseUnreadable:
            emit({"state": "unreadable"})
        except DomainError as error:
            if error.status != 409:
                raise
            emit({"state": "changed"})
        return
    if action == "qr":
        import qrcode
        from urllib.parse import urlencode

        payload = read_request()
        qrcode.make("https://wa.me/?" + urlencode({"text": payload["message"]})).save(Path(payload["file"]))
        return
    if action == "check-key":
        payload = read_request()
        asyncio.run(check_key(payload["key"], payload["region"]))
        return

    try:
        import pyaudio

        if action == "monitor":
            monitor(pyaudio, read_request())
        elif action == "list":
            audio = pyaudio.PyAudio()
            try:
                emit(devices(audio))
            finally:
                audio.terminate()
        return
    except ImportError:
        emit({"error": "Harmoni could not load its audio component. Repair the installation."})
    except (KeyError, TypeError, ValueError):
        emit({"error": "The input selection could not be read. Refresh devices and select the mixer again."})
    except OSError:
        emit({"error": "Windows could not list the inputs. Check the audio driver and refresh devices."})
    raise SystemExit(1)


if __name__ == "__main__":
    main(sys.argv[1])
