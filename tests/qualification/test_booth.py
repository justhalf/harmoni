"""Offline unit tests for qualification records, using temporary synthetic files."""

from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import TestCase

from booth import CASE_IDS, prepare, verify, worksheet


class EvidenceTest(TestCase):
    def setUp(self) -> None:
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.sheet = self.root / "private.tsv"
        self.setup = self.root / "candidate"
        self.setup.write_bytes(b"fixture")
        self.cases = worksheet("1" * 40, self.setup)
        self.entries = [dict(row) for row in self.cases]

    def test_new_run_is_pending_and_cannot_replace_evidence(self) -> None:
        prepare(self.sheet, self.cases)
        self.assertEqual(verify(self.sheet, self.cases), dict.fromkeys(CASE_IDS, "Pending"))
        with self.assertRaises(FileExistsError):
            prepare(self.sheet, self.cases)

    def test_automation_cannot_replace_human_evidence(self) -> None:
        for row in self.entries:
            if row["Method"] == "A":
                name = row["ID"] + ".log"
                (self.root / name).write_text("Synthetic check", encoding="utf-8")
                row.update(Result="Pass", Tester="Fixture", Environment="Isolated", Date="2026-12-22",
                           Observed="Synthetic outcome", EvidenceFile=name, RunID="fixture",
                           OperationID="n/a", OwnerGeneration="n/a", Cutoff="n/a")
            elif row["ID"] == "T11":
                row["Result"] = "Fail"
        prepare(self.sheet, self.entries)
        results = verify(self.sheet, self.cases)
        self.assertEqual(results["R06"], "Pass")
        self.assertEqual(results["T04"], "Pending")
        self.assertEqual(results["T11"], "Fail")

    def test_wrong_installer_or_revision_is_rejected(self) -> None:
        prepare(self.sheet, self.entries)
        with self.assertRaises(ValueError):
            verify(self.sheet, worksheet("2" * 40, self.setup))
        self.setup.write_bytes(b"different")
        with self.assertRaises(ValueError):
            verify(self.sheet, worksheet("1" * 40, self.setup))

    def test_missing_or_duplicate_rows_and_unsupported_pass_are_rejected(self) -> None:
        for entries in (self.entries[:-1], self.entries + self.entries[:1],
                        [dict(self.entries[0], Result="Pass")] + self.entries[1:]):
            prepare(self.sheet, entries)
            with self.assertRaises(ValueError):
                verify(self.sheet, self.cases)
            self.sheet.unlink()

    def test_pass_needs_a_nonempty_evidence_file(self) -> None:
        for row in self.entries:
            row.update(Result="Pass", Tester="Fixture", Environment="Isolated", Date="2026-12-22",
                       Observed="Synthetic outcome", EvidenceFile="fixture.log", RunID="fixture",
                       OperationID="n/a", OwnerGeneration="n/a", Cutoff="n/a")
        prepare(self.sheet, self.entries)
        log = self.root / "fixture.log"
        log.touch()
        with self.assertRaises(ValueError):
            verify(self.sheet, self.cases)
        log.write_text("Synthetic check", encoding="utf-8")
        self.assertEqual(verify(self.sheet, self.cases), dict.fromkeys(CASE_IDS, "Pass"))
