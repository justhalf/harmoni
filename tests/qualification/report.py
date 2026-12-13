"""Generate portable, offline evidence and an observer worksheet for the RC16 run."""

import argparse
import base64
from collections import Counter
import csv
from datetime import datetime, timedelta, timezone
import hashlib
import json
from pathlib import Path
import struct

from run import REVISION, SETUP_SHA, TARGET

HERE = Path(__file__).resolve().parent
STAGES = dict(zip("ABCDEFGH", (
    "Installation", "Starting Harmoni", "Before KU1", "During KU", "Live verification",
    "Failure and recovery", "Between services", "After KU and shutdown",
)))
PENDING = {
    "A05": "Simulated occupied endpoints. Still need contention with a real test listener.",
    "B04": "Private mutex and simulated focus. Check an installed shortcut while startup is busy.",
    "G12": "Stale request and concurrent start covered. Cancel the actual skip dialog on a test installation.",
}
BLOCKED = ("A", "B", "C02", "C07", "C08", "D02", "D11", "D13", "F02", "F03", "F04", "F05", "F06",
           "F07", "F10", "F12", "G10", "H05", "H06", "H07", "H08", "H09", "H10", "H11")


def source(name: str) -> list[dict]:
    with (HERE / (name + ".tsv")).open(encoding="utf-8-sig", newline="") as stream:
        return list(csv.DictReader(stream, delimiter="\t", quoting=csv.QUOTE_NONE))


def export(path: Path, rows: list[dict]) -> None:
    if not rows:
        return
    with path.open("w", encoding="utf-8-sig", newline="") as stream:
        writer = csv.DictWriter(stream, fieldnames=list(rows[0]))
        writer.writeheader()
        writer.writerows(rows)


def classify(data: dict) -> tuple[list[dict], list[dict]]:
    runs = data["runs"]
    cases = source("cases")
    ids = {c["ID"] for c in cases}
    if len(ids) != len(cases) or len(ids) != 93:
        raise ValueError("Invalid scenario catalogue")
    mapping = {(c["Suite"], c["Check"]): c["Related"] for c in source("checks")}
    checks = []
    for key, run in runs.items():
        related = set()
        for name in run.get("checks", []):
            refs = mapping[key, name]
            if not set(refs.split()) <= ids:
                raise ValueError(refs)
            related.update(refs.split())
            checks.append(dict(Suite=key, Check=name, Related=refs, SuiteResult=run["status"]))
        for case in cases:
            if key in [s.split(":")[0] for s in case["Evidence"].split()]:
                related.add(case["ID"])
        run["related"] = " ".join(sorted(related))
        if not run.get("checks"):
            checks.append(dict(Suite=key, Check=run["kind"], Related=run["related"], SuiteResult=run["status"]))
    failures = {case for run in runs.values() for case in run.get("failed_cases", [])}
    matched = data["installed"] == TARGET and data.get("installed_revision") == REVISION
    for row in cases:
        key = row["ID"]
        row["Stage"] = STAGES[key[0]]
        refs = [] if row["Evidence"] == "-" else row["Evidence"].split()
        support = [runs.get(ref.split(":")[0], {"status": "Missing"}) for ref in refs]
        if bool(support) != ("A" in row["Method"]):
            raise ValueError(key)
        for ref in refs:
            if ref.startswith("server:") and not any("test_" + ref.split(":")[1] in name
                                                    for name in runs["server"].get("checks", [])):
                raise ValueError(ref)
        incomplete = any(run["status"] != "Passed" and not run.get("failed_cases") for run in support)
        row["Automation"] = ("Fail" if key in failures else "Incomplete" if incomplete else
                             "Related checks ran" if support else "Human only")
        row["Human"] = "Untested" if "H" in row["Method"] else "N/A"
        if key in failures:
            status, reason = "Fail", "Reproduced in the browser journey. See the findings."
        elif incomplete:
            status, reason = "Blocked", "A supporting suite did not finish successfully. Inspect its log."
        elif key in PENDING:
            status, reason = "Untested" if matched else "Blocked", PENDING[key]
        elif row["Method"] == "A":
            status, reason = "Pass", "Automated checks passed within the isolated fixture."
            row["Automation"] = "Pass"
        elif not matched and key.startswith(BLOCKED):
            status, reason = "Blocked", "Requires a dedicated installed RC16 booth or connected equipment."
        else:
            status, reason = "Untested", "Requires direct observation with participants on RC16."
        row.update(Result=status, Reason=reason)
    return cases, checks


def inventory(folder: Path, baseline: Path | None) -> tuple[list[dict], dict]:
    catalog, images = [], {}
    for path in sorted(folder.glob("*.png")):
        name = path.stem
        raw = path.read_bytes()
        width, height = struct.unpack(">II", raw[16:24])
        role = "Audience" if "viewer" in name else "Verifier" if "verifier" in name else "AV"
        prior = baseline / path.name if baseline else None
        diff = "Baseline" if not prior else "New" if not prior.is_file() else (
            "Identical" if prior.read_bytes() == raw else "Review changes")
        catalog.append(dict(Screen=name, Role=role, Width=width, Height=height, Compare=diff,
                            SHA256=hashlib.sha256(raw).hexdigest()))
        images[name] = base64.b64encode(raw).decode("ascii")
    if baseline:
        for old in sorted(baseline.glob("*.png")):
            if old.stem not in images:
                catalog.append(dict(Screen=old.stem, Role="", Width=0, Height=0, Compare="Missing", SHA256=""))
    return catalog, images


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("evidence", type=Path)
    parser.add_argument("destination", type=Path)
    parser.add_argument("--baseline", type=Path, help="Earlier screens directory for byte comparison")
    args = parser.parse_args()
    if args.baseline and not args.baseline.is_dir():
        parser.error("Baseline directory missing")
    data = json.loads((args.evidence / "runs.json").read_bytes())
    if (data["target"], data["revision"], data["setup_sha256"]) != (TARGET, REVISION, SETUP_SHA) or not data.get("finished"):
        parser.error("Use a completed run with the intended RC16 candidate")
    out = args.destination
    out.mkdir(parents=True, exist_ok=True)
    cases, checks = classify(data)
    findings = source("findings")
    shots, images = inventory(args.evidence / "screens", args.baseline)
    counts = Counter(row["Result"] for row in cases)
    p0 = [row for row in cases if row["Priority"] == "P0"]
    sgt = timezone(timedelta(hours=8))
    date = datetime.fromisoformat(data["finished"]).astimezone(sgt).strftime("%d %b %Y · %H:%M SGT")
    passed = Counter()
    totals = Counter()
    for key, run in data["runs"].items():
        count = len(run.get("checks", [key]))
        totals[run["kind"]] += count
        if run["status"] == "Passed":
            passed[run["kind"]] += count
    export(out / "Checklist.csv", cases)
    export(out / "Coverage.csv", checks)
    export(out / "Screens.csv", shots)
    export(out / "Findings.csv", findings)
    export(out / "Observations.csv", [dict(ID=r["ID"], Role=r["Role"], Stage=r["Stage"], Participant="", Device="",
           FirstSeen="", FirstAction="", Hesitation="", StateSeconds="", ActionSeconds="", RecoverySeconds="",
           CompletionSeconds="", Outcome="", PriorityNoticed="", Incident="", Severity="", Evidence="", Notes="")
           for r in cases if "H" in r["Method"]])
    metrics = [dict(label=k, passed=passed[k], total=v) for k, v in totals.items()]
    payload = dict(data=data, cases=cases, checks=checks, findings=findings, images=images, shots=shots,
                   metrics=metrics, date=date, stages=STAGES, counts=counts)
    template = (HERE / "report.html").read_text(encoding="utf-8")
    content = template.replace("__QA_DATA__", json.dumps(payload, ensure_ascii=False).replace("<", r"\u003c"))
    (out / "Harmoni-RC16.html").write_text(content, encoding="utf-8")
    lines = ["# Harmoni RC16 readiness", "", f"{date} · Candidate {TARGET} · {REVISION}", "",
             "**Hold Sunday sign-off.** The installed two-service rehearsal and unaided role checks are outstanding.",
             "", f"The installation detected during collection was {data['installed']}. No installed session was exercised.",
             "Tests used packaged web assets, a local server with synthetic speech and isolated Windows fixtures.",
             "The setup check only verifies the package. No archive, delivery service, real mixer, cellular route or live provider was tested.",
             "", "## Execution", "", "| Layer | Passed | Total |", "| --- | ---: | ---: |"]
    lines.extend(f"| {m['label']} | {m['passed']} | {m['total']} |" for m in metrics)
    lines.extend(["", f"{len(cases)} scenarios · {len(p0)} P0 · {len(images)} captures · 0 human participants.",
                  " · ".join(f"{k} {counts[k]}" for k in ("Pass", "Fail", "Blocked", "Untested")), "",
                  "An isolated check may support several scenarios. Combined scenarios require both automated and human evidence.",
                  "", "## Failed scenarios", ""])
    for case in cases:
        if case["Result"] == "Fail":
            issue = next(f for f in findings if case["ID"] in f["Cases"].split())
            title = "Verifier shows a pending handoff with no archive configured" if case["ID"] == "H04" else issue["Problem"]
            lines.append(f"- **{case['ID']} · {case['Priority']}** {title}")
    lines.extend(["", "## Role priorities", "",
                  "- **AV** · Prepare audience access and the source before KU. Monitor live captions and recording health during KU. After KU1 the panel correctly offered KU2 in the fixture. Before leaving, verify both files and the current shutdown result.",
                  "- **Audience** · Confirm standby, read English first and explicitly join KU2. English had the larger pane in the automated check. Verify unaided recognition, comfortable reading and scroll recovery on both mobile platforms.",
                  "- **Verifier** · Follow the bilingual feed and handle reports without losing an edit. Synthetic flags preserved focus, conflict comparison and recovery worked. A human still needs to demonstrate noticing a new report. Ended-state guidance failed."])
    lines.extend(["", "## UI review of this candidate", ""])
    for item in findings:
        lines.extend([f"### {item['Cases']} · {item['Problem']}", "", f"{item['Severity']} · {item['Role']} · {item['Evidence']}",
                      "", item["Reproduce"], "", item["Impact"], "", "**For now**  " + item["Workaround"],
                      "", "**Proposed change**  " + item["Change"], "", "**Verify**  " + item["Retest"],
                      "", f"Evidence in the gallery — {item['Screen']}", ""])
    lines.extend(["## Before release", "",
                  "1. Resolve the Verifier guidance, rerun all failed cases and compare both ended views and the offline state.",
                  "2. Install the intended candidate on a dedicated test PC. Verify all three local and public sites and the physical audio chain.",
                  "3. Run the unassisted tasks, isolated recovery drills and one uninterrupted KU1-to-KU2 rehearsal. Check both recordings and shutdown safety.",
                  "4. Require all P0 cases, the usability targets and a review of every open risk. Keep the booth-only scope.",
                  "", "Open Harmoni-RC16.html for role priorities, full evidence, protocol and the observation form.",
                  "", f"Installer SHA-256 `{data['setup_sha256']}`", "", f"Web ZIP SHA-256 `{data['web_sha256']}`"])
    (out / "Readiness.md").write_text("\n".join(lines) + "\n", encoding="utf-8")
    print(date, counts, len(images), metrics)


if __name__ == "__main__":
    main()
