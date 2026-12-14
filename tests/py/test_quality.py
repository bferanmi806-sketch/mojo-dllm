"""Tests for the output-quality evidence helpers."""

from __future__ import annotations

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from bench import quality


class RepeatedWordsTests(unittest.TestCase):
    def test_counts_only_immediate_case_insensitive_repetitions(self) -> None:
        cases = {
            "the the cat": 1,
            "The the": 1,
            "a b a b": 0,
            "": 0,
            "it's it's": 1,
        }
        for text, expected in cases.items():
            with self.subTest(text=text):
                self.assertEqual(quality.repeated_words(text), expected)


class QualityMainTests(unittest.TestCase):
    def assert_main_refuses(self, returncode: int, stdout: str) -> None:
        completed = subprocess.CompletedProcess(
            ["mojo-dllm"], returncode, stdout=stdout, stderr="run failed"
        )
        pinfo = {
            "power_retries": 0,
            "on_battery": False,
            "power_source": "ac",
        }
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            with (
                patch.object(quality, "ROOT", root),
                patch.object(quality, "PROMPTS", ["prompt"]),
                patch.object(
                    quality.power,
                    "run_on_mains",
                    side_effect=lambda run, **_: (run(), pinfo),
                ),
                patch.object(quality.subprocess, "run", return_value=completed),
                patch.object(quality.atomic_write, "refuse_existing"),
                patch.object(quality.atomic_write, "write_atomic") as write_atomic,
                patch.object(sys, "argv", ["quality.py", "--model", "m.gguf", "--steps", "1"]),
            ):
                with self.assertRaises(SystemExit):
                    quality.main()
            write_atomic.assert_not_called()

    def test_main_rejects_nonzero_exit_with_valid_json(self) -> None:
        self.assert_main_refuses(
            1,
            '{"generate_s": 1.0, "ms_per_step": 10, "text": "ok"}',
        )

    def test_main_rejects_success_without_json(self) -> None:
        self.assert_main_refuses(0, "model output without a JSON result\n")


if __name__ == "__main__":
    unittest.main()
