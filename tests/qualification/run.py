"""Collect independent RC16 test evidence. Never start or install the production host."""

import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
from time import monotonic
import xml.etree.ElementTree as ET
from zipfile import ZipFile

ROOT = Path(__file__).resolve().parents[2]
TARGET = "0.1.0-rc.16"
REVISION = "09dfaed9433ca54b2211ec50974deff757f6dfad"
SETUP_SHA = "1e88dd754949a4ed407e44a4f704a57845ba1560660026e0bea0514857aba82b"
ROLES = {"admin": "admin", "client": "viewer", "verifier": "verifier"}
BROWSERS = {"desk": "service_desk", "day": "service_day", "review": "live_review",
            "resize": "reader_resize", "screens": "role_screens"}
CASE_FAILURES = {"review": {"H03", "H04", "H12"}, "resize": {"D07"}}


def sha256(path: Path) -> str:
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def verify_sites(web: Path) -> str:
    """Match every served byte to the checksummed release archive, including cached site assets."""
    digest = sha256(web)
    if Path(str(web) + ".sha256").read_text(encoding="utf-8-sig").split()[0].lower() != digest:
        raise ValueError("Web archive checksum mismatch")
    with ZipFile(web) as archive:
        for folder, role in ROLES.items():
            dist = ROOT / folder / "dist"
            meta = json.loads((dist / "harmoni-build.json").read_bytes())
            if (meta["version"], meta["revision"], meta["role"]) != (TARGET, REVISION, role):
                raise ValueError(f"Unexpected build for {role}")
            files = {f"{role}/{path.relative_to(dist).as_posix()}": path for path in dist.rglob("*") if path.is_file()}
            expected = {item.filename for item in archive.infolist() if not item.is_dir() and item.filename.startswith(role + "/")}
            if set(files) != expected or any(path.read_bytes() != archive.read(key) for key, path in files.items()):
                raise ValueError(f"{folder}/dist differs from the release archive")
    return digest


def main() -> int:
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--out", type=Path, required=True, help="Fresh directory outside the repository")
    cli.add_argument("--web", type=Path, required=True, help="Versioned RC16 web ZIP with adjacent .sha256")
    cli.add_argument("--setup", type=Path, required=True, help="Original RC16 candidate for -VerifyPackage only")
    cli.add_argument("--nginx", type=Path, required=True, help="Verified RC16 nginx directory for the loopback test")
    cli.add_argument("--ui-root", type=Path, default=ROOT, help="Matching checkout with npm dependencies installed")
    args = cli.parse_args()
    out = args.out.resolve()
    if sys.flags.optimize or os.getenv("PYTHONOPTIMIZE"):
        cli.error("Python assertions are required")
    if out.is_relative_to(ROOT) or (out.exists() and any(out.iterdir())):
        cli.error("Choose a fresh output directory outside the source tree")
    nginx = args.nginx.resolve()
    if not (nginx / "nginx.exe").is_file():
        cli.error("Missing nginx executable")
    digest = verify_sites(args.web)
    if sha256(args.setup) != SETUP_SHA:
        cli.error("Unexpected RC16 installer digest")
    installed = Path(os.environ["ProgramFiles"]) / "GPBB Harmoni" / "release.json"
    manifest = json.loads(installed.read_bytes()) if installed.exists() else {}
    report = dict(target=TARGET, revision=REVISION, web_sha256=digest, setup_sha256=SETUP_SHA,
                  started=datetime.now(timezone.utc).isoformat(), installed=manifest.get("version", "Unknown"),
                  installed_revision=manifest.get("revision"), runs={})
    shots = out / "screens"
    shots.mkdir(parents=True)
    env = os.environ.copy()
    env.update(CI="true", HARMONI_EVIDENCE_DIR=str(shots), PYTHONUTF8="1", PYTHONDONTWRITEBYTECODE="1")
    # The fixtures generate their own authorization data. Never inherit booth settings.
    for key in list(env):
        if (key.startswith("HARMONI_") and key != "HARMONI_EVIDENCE_DIR") or key in (
                "SONIOX_API_KEY", "ADMIN_PASSWORD", "JWT_SECRET"):
            env.pop(key)
    env["PSMODULEPATH"] = os.pathsep.join([str(Path(os.environ["SystemRoot"]) / "System32/WindowsPowerShell/v1.0/Modules"),
                                           str(Path(os.environ["ProgramFiles"]) / "WindowsPowerShell/Modules")])

    def save() -> None:
        (out / "runs.json").write_text(json.dumps(report, indent=2, ensure_ascii=False), encoding="utf-8")

    def run(key: str, kind: str, command: list[str], cwd: Path = ROOT, junit: bool = False) -> None:
        print("Checking", key, flush=True)
        started = monotonic()
        log = out / f"{key}.log"
        result = {"kind": kind, "status": "Failed"}
        try:
            with log.open("wb") as sink:
                proc = subprocess.run(command, cwd=cwd, env=env, stdout=sink, stderr=subprocess.STDOUT, timeout=420)
            result["exit"] = proc.returncode
            if junit:
                cases = ET.parse(out / f"{key}.xml").findall(".//testcase")
                result["checks"] = [f"{c.get('classname')} / {c.get('name')}" for c in cases]
                if not cases or any(c.find(k) is not None for c in cases for k in ("failure", "error", "skipped")):
                    raise ValueError("Empty, skipped or failed tests")
            if proc.returncode == 0:
                result["status"] = "Passed"
            elif key in CASE_FAILURES:
                for line in log.read_text(encoding="utf-8", errors="replace").splitlines():
                    failures = line.split()[1:]
                    if line.startswith("FAIL ") and failures and set(failures) <= CASE_FAILURES[key]:
                        result["failed_cases"] = failures
        except (OSError, subprocess.TimeoutExpired, ET.ParseError, ValueError) as exc:
            result["error"] = type(exc).__name__
        result["seconds"] = round(monotonic() - started, 2)
        report["runs"][key] = result
        save()
        print(key, result["status"], result["seconds"], flush=True)

    save()
    run("setup", "Package", [str(args.setup.resolve()), "-VerifyPackage"])
    for test in sorted((ROOT / "tests/windows").glob("*.ps1")):
        extra = ["-NginxDirectory", str(nginx)] if test.stem == "web-switch" else []
        run(test.stem, "Windows", ["powershell.exe", "-NoProfile", "-NonInteractive", "-STA", "-File", str(test), *extra])
    run("server", "Server", [sys.executable, "-m", "pytest", "-q", "server/tests", "--junitxml", str(out / "server.xml")],
        junit=True)
    for folder in ROLES:
        run(folder, "Web", [shutil.which("npm.cmd") or "npm.cmd", "test", "--", "--reporter=junit",
                            f"--outputFile={out / (folder + '.xml')}"], args.ui_root.resolve() / folder, junit=True)
    for key, script in BROWSERS.items():
        run(key, "Browser", [sys.executable, str(ROOT / "tests/browser" / (script + ".py"))])
    report["finished"] = datetime.now(timezone.utc).isoformat()
    save()
    return int(any(row["status"] != "Passed" for row in report["runs"].values()))


if __name__ == "__main__":
    raise SystemExit(main())
