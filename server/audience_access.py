"""Protect the booth's recoverable audience passphrase in the local service database."""

import ctypes
import os
import secrets
from ctypes import wintypes


class AudiencePassphraseUnreadable(OSError):
    """The saved audience passphrase cannot be opened on this booth profile."""


def default_passphrase() -> str:
    # Avoid easily confused characters when announcing the booth-specific code.
    alphabet = "23456789abcdefghjkmnpqrstuvwxyz"
    return "-".join("".join(secrets.choice(alphabet) for _ in range(4)) for _ in range(2))


def _windows_dpapi(value: bytes, *, decrypt: bool) -> bytes:
    class Blob(ctypes.Structure):
        _fields_ = [("size", wintypes.DWORD), ("data", ctypes.c_void_p)]

    data = ctypes.create_string_buffer(value)
    source = Blob(len(value), ctypes.cast(data, ctypes.c_void_p))
    result = Blob()
    # Current-user DPAPI uses the same Windows identity as the booth Control Panel.
    crypt = ctypes.WinDLL("crypt32", use_last_error=True)
    transform = crypt.CryptUnprotectData if decrypt else crypt.CryptProtectData
    transform.argtypes = [ctypes.POINTER(Blob), ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p,
                          ctypes.c_void_p, wintypes.DWORD, ctypes.POINTER(Blob)]
    transform.restype = wintypes.BOOL
    if not transform(ctypes.byref(source), None, None, None, None, 1, ctypes.byref(result)):
        raise ctypes.WinError(ctypes.get_last_error())
    try:
        return ctypes.string_at(result.data, result.size)
    finally:
        free = ctypes.WinDLL("kernel32").LocalFree
        free.argtypes = [ctypes.c_void_p]
        free.restype = ctypes.c_void_p
        free(result.data)


def protect_passphrase(value: str) -> bytes:
    data = value.encode()
    return _windows_dpapi(data, decrypt=False) if os.name == "nt" else data


def read_passphrase(value: bytes) -> str:
    if not isinstance(value, bytes) or not value:
        raise AudiencePassphraseUnreadable("The saved audience passphrase is invalid.")
    try:
        data = _windows_dpapi(value, decrypt=True) if os.name == "nt" else value
        passphrase = data.decode()
    except (OSError, UnicodeError) as error:
        raise AudiencePassphraseUnreadable("The saved audience passphrase cannot be opened on this booth profile.") from error
    if not passphrase:
        raise AudiencePassphraseUnreadable("The saved audience passphrase is invalid.")
    return passphrase
