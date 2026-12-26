"""Exercise the packaged helper with synthetic samples, never a real input."""

import io
import os
import runpy
import sys
import time
from pathlib import Path
from typing import Any
from unittest.mock import patch

assert not os.environ.get("HARMONI_D1_PROFILE"), "Audio helper inherited archive settings"

paInt16 = 8
NAMES = ("Mixer \u03bb", "Busy", "Unplugged")


class FakeStream:
    def __init__(self, index: int) -> None:
        self.index = index
        self.first = True
        self.stopped = self.closed = False

    def read(self, size: int, exception_on_overflow: bool) -> bytes:
        assert not exception_on_overflow
        time.sleep(0.04)
        if self.index == 2:
            raise OSError("Disconnected")
        # Signal on the second channel only, then silence.
        frame = b"\0\0\0\xc0" if self.first else bytes(4)
        self.first = False
        return frame * size

    def stop_stream(self) -> None:
        self.stopped = True
        if self.index == 2:
            raise OSError("Already disconnected")

    def close(self) -> None:
        assert self.stopped
        self.closed = True


class PyAudio:
    stream: FakeStream | None = None

    def get_default_input_device_info(self) -> dict[str, int]:
        return {"index": 0}

    def get_device_count(self) -> int:
        return len(NAMES)

    def get_device_info_by_index(self, index: int) -> dict[str, Any]:
        return {
            "name": NAMES[index], "hostApi": 0, "maxInputChannels": 2,
            "defaultSampleRate": 48000,
        }

    def get_host_api_info_by_index(self, index: int) -> dict[str, str]:
        return {"name": "Windows WASAPI"}

    def open(self, **options: Any) -> FakeStream:
        index = options["input_device_index"]
        if index == 1:
            raise OSError("Device busy")
        self.stream = FakeStream(index)
        return self.stream

    def terminate(self) -> None:
        assert self.stream is None or self.stream.closed


if __name__ == "__main__":
    sys.modules["pyaudio"] = sys.modules[__name__]
    launcher = Path(__file__).resolve().parents[2] / "deploy/windows/launcher"
    helper = runpy.run_path(str(launcher / "audio_setup.py"))
    if sys.argv[1] == "list":
        # Reproduce the PS 5.1 preamble even on hosts with a different code page.
        with patch("sys.stdin", io.TextIOWrapper(io.BytesIO(b'\xef\xbb\xbf{"index": 1}\r\n'))):
            assert helper["read_request"]() == {"index": 1}
    helper["main"](sys.argv[1])
