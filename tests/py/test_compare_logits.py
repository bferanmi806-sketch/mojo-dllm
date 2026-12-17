"""Tests for the build-to-build logits comparison helpers."""

from __future__ import annotations

import json
import sys
import tempfile
import unittest
from array import array
from pathlib import Path
from unittest.mock import patch

from scripts import compare_logits


class SummaryTests(unittest.TestCase):
    def test_summarize_reports_row_and_masked_agreement(self) -> None:
        reference = [array("f", [1.0, 2.0]), array("f", [2.0, 1.0]), array("f", [1.0, 3.0])]
        candidate = [row[:] for row in reference]
        result = compare_logits.summarize(candidate, reference, 2)
        self.assertAlmostEqual(result["median_cosine"], 1.0)
        self.assertAlmostEqual(result["masked_rows_min_cosine"], 1.0)
        self.assertEqual(result["argmax_agree_with_cpu"], 3)

    def test_summarize_uses_only_masked_rows_for_masked_minimum(self) -> None:
        reference = [array("f", [1.0, 0.0]) for _ in range(3)]
        candidate = [array("f", [1.0, 0.0]), array("f", [0.0, 1.0]), array("f", [-1.0, 0.0])]
        result = compare_logits.summarize(candidate, reference, 2)
        self.assertEqual(result["masked_rows_min_cosine"], -1.0)


class CompareLogitsMainTests(unittest.TestCase):
    def test_empty_canvas_refuses_before_running_logits(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            output = root / "result.json"
            argv = ["compare_logits.py", "--model", "m.gguf", "--base", str(root / "base"),
                    "--new", str(root / "new"), "--out", str(output), "--masked", "0"]
            with (
                patch.object(compare_logits, "version", return_value="same"),
                patch.object(compare_logits.ab_evidence, "binary_sha256", return_value="hash"),
                patch.object(compare_logits.ab_evidence, "require_distinct_builds"),
                patch.object(compare_logits, "run", return_value="[]") as run,
                patch.object(sys, "argv", argv),
            ):
                with self.assertRaisesRegex(SystemExit, "no rows to compare"):
                    compare_logits.main()
            self.assertEqual(run.call_count, 1)
            self.assertIn("tokenize", run.call_args.args[0])
            self.assertFalse(output.exists())

    def test_empty_logits_file_is_named_and_does_not_write_output(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            output = root / "result.json"

            def fake_run(command: list[str]) -> str:
                if "tokenize" in command:
                    return json.dumps([1, 2])
                out_path = Path(command[command.index("--out") + 1])
                out_path.write_bytes(b"")
                return ""

            argv = [
                "compare_logits.py",
                "--model",
                "m.gguf",
                "--base",
                str(root / "base"),
                "--new",
                str(root / "new"),
                "--out",
                str(output),
                "--masked",
                "1",
            ]
            with (
                patch.object(compare_logits, "version", return_value="same"),
                patch.object(compare_logits.ab_evidence, "binary_sha256", return_value="hash"),
                patch.object(compare_logits.ab_evidence, "require_distinct_builds"),
                patch.object(compare_logits, "run", side_effect=fake_run),
                patch.object(Path, "write_text") as write_text,
                patch.object(sys, "argv", argv),
            ):
                with self.assertRaisesRegex(SystemExit, "empty"):
                    compare_logits.main()
            write_text.assert_not_called()
            self.assertFalse(output.exists())


if __name__ == "__main__":
    unittest.main()
