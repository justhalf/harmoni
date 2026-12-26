"""Verifier invitation keys and the public sign-in origin."""

import base64
import binascii
from hashlib import sha256
import json
import os
import re
from typing import TypedDict
from urllib.parse import urlsplit


DEFAULT_VERIFIER_ORIGIN = "https://harmoni-verifier-gpbb.justhalf.page"


class InvitationKeySettings(TypedDict):
    invitation_keys: dict[str, bytes]
    invitation_key_id: str | None
    revoked_invitation_key_ids: set[str]


def invitation_key_settings() -> InvitationKeySettings:
    """Load independently rotated, base64-encoded 32-byte issuer keys."""
    single = os.getenv("HARMONI_INVITATION_KEY")
    keyring = os.getenv("HARMONI_INVITATION_KEYS")
    current = os.getenv("HARMONI_INVITATION_KEY_ID")
    revoked_setting = os.getenv("HARMONI_REVOKED_INVITATION_KEY_IDS", "")
    revoked = {value.strip() for value in revoked_setting.split(",")} if revoked_setting.strip() else set()
    version_pattern = r"[\w-]{1,64}"

    def decode(value: object) -> bytes:
        if not isinstance(value, str):
            raise ValueError
        key = base64.b64decode(value, validate=True)
        if len(key) != 32:
            raise ValueError
        return key

    try:
        if keyring is not None:
            values = json.loads(keyring)
            if not isinstance(values, dict) or not all(re.fullmatch(version_pattern, name, re.ASCII) for name in values):
                raise ValueError
            keys = {name: decode(value) for name, value in values.items()}
            if single is not None or not current or current not in keys:
                raise ValueError
        elif single is not None:
            key = decode(single)
            current = current or sha256(key).hexdigest()[:16]
            if not re.fullmatch(version_pattern, current, re.ASCII):
                raise ValueError
            keys = {current: key}
        elif current is None:
            keys = {}
        else:
            raise ValueError
        if current in revoked or not all(re.fullmatch(version_pattern, key_id, re.ASCII) for key_id in revoked):
            raise ValueError
    except (ValueError, binascii.Error):
        raise ValueError("Configure valid Harmoni invitation keys, active key ID and revoked key IDs.") from None
    return {
        "invitation_keys": keys, "invitation_key_id": current, "revoked_invitation_key_ids": revoked,
    }


def configured_origin(raw: str) -> str:
    """Accept only a configured origin, with HTTP limited to loopback."""
    try:
        target = urlsplit(raw)
        local = target.scheme == "http" and target.hostname in {"127.0.0.1", "::1", "localhost"}
        if (
            (target.scheme != "https" and not local)
            or not target.hostname
            or target.username is not None
            or target.password is not None
            or target.path not in ("", "/")
            or target.query
            or target.fragment
            or any(char.isspace() or char in "\\?#" for char in raw)
        ):
            raise ValueError
        # Accessing the port validates its syntax and range.
        if target.port == 0:
            raise ValueError
        return f"{target.scheme}://{target.netloc}"
    except ValueError:
        raise ValueError("Configure a secure Harmoni origin without a path, query, or credentials.") from None
