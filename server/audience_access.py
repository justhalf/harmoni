"""Audience entry codes shared by the booth and archive."""

import secrets


def default_passphrase() -> str:
    # Avoid easily confused characters when announcing the booth-specific code.
    alphabet = "23456789abcdefghjkmnpqrstuvwxyz"
    return "-".join("".join(secrets.choice(alphabet) for _ in range(4)) for _ in range(2))


def valid_passphrase(value: object) -> bool:
    return isinstance(value, str) and 1 <= len(value) <= 128 and value == value.strip()
