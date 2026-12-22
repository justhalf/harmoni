"""Prepare or check the 09A booth evidence worksheet. Never operate the booth."""

import argparse
from collections import Counter
import csv
from datetime import date
import hashlib
from pathlib import Path
import re

CATALOGUE = Path(__file__).with_name("booth-cases.tsv")
CASE_IDS = {f"{group}{i:02}" for group, count in (("R", 8), ("T", 12)) for i in range(1, count + 1)}
FIELDS = ("Result", "Observed", "Tester", "Date", "Environment", "RunID",
          "OperationID", "OwnerGeneration", "Cutoff", "EvidenceFile")
SEVERITY = {"Pass": 0, "Pending": 1, "Blocked": 2, "Fail": 3}
Row = dict[str, str]


def worksheet(revision: str, setup: Path) -> list[Row]:
    if not re.fullmatch("[0-9a-f]{40}", revision):
        raise ValueError("Use the full source revision of the installer.")
    with setup.open("rb") as stream:
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
    with CATALOGUE.open(encoding="utf-8-sig", newline="") as stream:
        cases = list(csv.DictReader(stream, delimiter="\t"))
    if len(cases) != len(CASE_IDS) or {c["ID"] for c in cases} != CASE_IDS:
        raise ValueError("Incomplete or duplicate booth case IDs.")

    rows = []
    for case in cases:
        if case["Priority"] != "P0" or case["Method"] not in {"A", "A+H"}:
            raise ValueError(f"Unexpected 09A requirement for {case['ID']}.")
        scope = "Archive off" if case["ID"].startswith("R") else "Intercepted fixture"
        for method in case["Method"].split("+"):
            rows.append(dict(ID=case["ID"], Method=method, Role=case["Role"], Scope=scope,
                             Goal=case["Goal"], Expected=case["Expected"],
                             **dict.fromkeys(FIELDS, ""), Revision=revision, InstallerSHA256=digest,
                             Suite=case["Evidence"]))
    return rows


def prepare(path: Path, rows: list[Row]) -> None:
    with path.open("x", encoding="utf-8-sig", newline="") as stream:
        writer = csv.DictWriter(stream, fieldnames=list(rows[0]), delimiter="\t", lineterminator="\n")
        writer.writeheader()
        writer.writerows(rows)


def verify(path: Path, rows: list[Row]) -> dict[str, str]:
    """Require every part of each case, regardless of any related suite results."""
    required = {(row["ID"], row["Method"]): row for row in rows}
    results: dict[str, str] = {}
    with path.open(encoding="utf-8-sig", newline="") as stream:
        reader = csv.DictReader(stream, delimiter="\t", strict=True)
        if reader.fieldnames != list(rows[0]):
            raise ValueError("Use the original worksheet columns.")
        for entry in reader:
            key = entry["ID"], entry["Method"]
            expected = required.pop(key, None)
            if expected is None or None in entry or None in entry.values():
                raise ValueError(f"Unknown, duplicate or malformed entry at row {reader.line_num}.")
            if any(entry[k] != v for k, v in expected.items() if k not in FIELDS):
                raise ValueError(f"Wrong build or case definition for {key}.")
            state = entry["Result"].strip() or "Pending"
            if state not in SEVERITY:
                raise ValueError(f"Unknown result for {key}.")
            if state == "Pass":
                if any(not entry[k].strip() for k in FIELDS):
                    raise ValueError(f"Missing evidence details for {key}.")
                if date.fromisoformat(entry["Date"]).isoformat() != entry["Date"]:
                    raise ValueError(f"Use YYYY-MM-DD for {key}.")
                evidence = (path.parent / entry["EvidenceFile"]).resolve()
                if (Path(entry["EvidenceFile"]).is_absolute() or evidence == path.resolve()
                        or not evidence.is_relative_to(path.parent.resolve())
                        or not evidence.is_file() or not evidence.stat().st_size):
                    raise ValueError(f"Supply a nonempty evidence file in the worksheet folder for {key}.")
            case = entry["ID"]
            if case not in results or SEVERITY[state] > SEVERITY[results[case]]:
                results[case] = state
    if required:
        raise ValueError(f"Missing entries for {sorted(required)}.")
    return results


def main() -> int:
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("action", choices=("prepare", "check"))
    cli.add_argument("sheet", type=Path, help="Private TSV worksheet path")
    cli.add_argument("--revision", required=True, help="Full build commit SHA")
    cli.add_argument("--setup", required=True, type=Path, help="Verified candidate installer")
    args = cli.parse_args()
    if args.sheet.resolve().is_relative_to(CATALOGUE.resolve().parents[2]):
        cli.error("Keep evidence outside the source tree.")
    try:
        rows = worksheet(args.revision, args.setup)
        if args.action == "prepare":
            prepare(args.sheet, rows)
            print(f"Created {len(rows)} evidence rows. All {len(CASE_IDS)} cases are pending.")
            return 0
        results = verify(args.sheet, rows)
    except (OSError, csv.Error, ValueError) as error:
        cli.error(str(error))
    for case, result in results.items():
        print(case, result)
    print("09A booth evidence", dict(Counter(results.values())))
    return int(any(result != "Pass" for result in results.values()))


if __name__ == "__main__":
    raise SystemExit(main())
