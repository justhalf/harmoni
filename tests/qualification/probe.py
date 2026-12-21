"""Check a running RC16 installation without starting the host or sending credentials."""

import argparse
import http.client
import json
import os
from pathlib import Path
from urllib.parse import urlsplit

from run import REVISION, TARGET


def check(origin: str, role: str) -> None:
    parsed = urlsplit(origin)
    if not parsed.hostname or parsed.username or parsed.password or parsed.path not in ("", "/") or parsed.query or parsed.fragment:
        raise ValueError("Provide origins only")
    if parsed.scheme == "https":
        client = http.client.HTTPSConnection(parsed.hostname, parsed.port, timeout=8)
    elif parsed.scheme == "http" and parsed.hostname in ("localhost", "127.0.0.1"):
        client = http.client.HTTPConnection(parsed.hostname, parsed.port, timeout=8)
    else:
        raise ValueError("Use HTTPS for the public sites")
    try:
        client.request("GET", "/harmoni-build.json", headers={"Cache-Control": "no-cache"})
        reply = client.getresponse()
        if reply.status != 200:
            raise ValueError(f"Build metadata returned HTTP {reply.status}")
        data = json.loads(reply.read(8192))
        if (data["role"], data["version"], data["revision"]) != (role, TARGET, REVISION):
            raise ValueError("Incorrect site role or revision")
    finally:
        client.close()


def main() -> int:
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--root", type=Path, default=Path(os.getenv("ProgramFiles", ".")) / "GPBB Harmoni")
    cli.add_argument("--public", nargs=3, metavar=("VIEWER", "ADMIN", "VERIFIER"), help="Approved test HTTPS origins")
    args = cli.parse_args()
    manifest = args.root / "release.json"
    data = json.loads(manifest.read_bytes()) if manifest.exists() else {}
    if data.get("version") != TARGET or data.get("revision") != REVISION:
        print("BLOCKED. Installed version", data.get("version", "unknown"), "does not match the RC16 candidate. No requests sent.")
        return 2
    failures = 0
    for i, (role, port) in enumerate((("viewer", 80), ("admin", 8080), ("verifier", 8090))):
        sites = {"localhost": f"http://localhost:{port}", "loopback": f"http://127.0.0.1:{port}"}
        if args.public:
            sites["public"] = args.public[i]
        for route, origin in sites.items():
            try:
                if route == "public" and urlsplit(origin).scheme != "https":
                    raise ValueError("Public route requires HTTPS")
                check(origin, role)
                print(role, route, "PASS")
            except (ValueError, KeyError, OSError, http.client.HTTPException) as exc:
                failures += 1
                print(role, route, "FAIL", type(exc).__name__)
    if not args.public:
        print("Public origins untested.")
    return int(bool(failures))


if __name__ == "__main__":
    raise SystemExit(main())
