"""Tests for the logit-parity evidence helpers."""

from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import numpy as np

from bench import parity


class CompareTests(unittest.TestCase):
    def setUp(self) -> None:
        self.reference = np.array(
            [
                [1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0],
                [1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0],
                [1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0],
            ]
        )

    def test_identical_matrices_report_full_agreement(self) -> None:
        result = parity.compare(self.reference, self.reference.copy(), 0)
        self.assertAlmostEqual(result["min_cosine"], 1.0)
        self.assertEqual(result["argmax_agree"], 3)
        self.assertEqual(result["mean_top5_overlap"], 5.0)

    def test_negative_row_is_worst_and_masked_median_uses_later_rows(self) -> None:
        candidate = self.reference.copy()
        candidate[1] *= -1
        result = parity.compare(candidate, self.reference, 2)
        self.assertAlmostEqual(result["min_cosine"], -1.0)
        self.assertEqual(result["worst_rows"][0], 1)
        self.assertEqual(result["argmax_agree"], 2)
        self.assertAlmostEqual(result["masked_median_cosine"], 1.0)

    def test_compare_rejects_empty_matrices(self) -> None:
        empty = np.empty((0, 8))
        with self.assertRaisesRegex(SystemExit, "non-empty"):
            parity.compare(empty, empty.copy(), 0)


class ParityMainTests(unittest.TestCase):
    def test_empty_logit_dumps_refuse_without_writing_evidence(self) -> None:
        empty = np.array([], dtype=np.float32)
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            with (
                patch.object(parity, "ROOT", root),
                patch.object(parity, "LOGIT_CASES", [parity.LogitCase("prompt", 1)]),
                patch.object(parity, "GEN_CASES", []),
                patch.object(parity, "tokenize", return_value=[1]),
                patch.object(parity, "run", return_value=""),
                patch.object(parity.atomic_write, "refuse_existing"),
                patch.object(parity.atomic_write, "write_new") as write_new,
                patch("numpy.fromfile", return_value=empty),
                patch.object(sys, "argv", ["parity.py", "--model", "m.gguf"]),
            ):
                with self.assertRaisesRegex(SystemExit, "empty"):
                    parity.main()
            write_new.assert_not_called()
            self.assertEqual(list((root / "bench" / "parity").glob("*.json")), [])


if __name__ == "__main__":
    unittest.main()
