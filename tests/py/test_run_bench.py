"""Tests for guards in the llama.cpp benchmark adapters."""

from __future__ import annotations

import json
import unittest
from unittest.mock import patch

from bench import run_bench


CONFIG = {
    "llama_cpp": "/tmp/llama.cpp",
    "models": {"gguf": "model.gguf"},
    "steps": 32,
}


def cuda_layer_lines(count: int = 33) -> str:
    return "\n".join(
        f"layer {index} assigned to device CUDA0" for index in range(count)
    )


class LlamaRunTests(unittest.TestCase):
    def run_llama(self, stdout: str, stderr: str = "") -> dict:
        with patch.object(
            run_bench,
            "timed",
            return_value=(0, stdout, stderr, 9.5, 4096),
        ):
            return run_bench.run_llama(CONFIG, "prompt", 4, 64, cuda=True)

    def test_cuda_run_records_only_a_complete_gpu_timing(self) -> None:
        output = cuda_layer_lines() + "\ntotal time: 8000.5ms, time per step: 250.0ms"
        result = self.run_llama(output)
        self.assertTrue(result["ok"])
        self.assertEqual(result["ms_per_step"], 250.0)
        self.assertEqual(result["generate_s"], 8.0005)
        self.assertIsNone(result["forward_passes"])
        self.assertEqual(result["steps"], CONFIG["steps"])
        self.assertFalse(result["forward_passes_measured"])

    def test_cuda_run_rejects_a_cpu_layer(self) -> None:
        output = cuda_layer_lines(32) + "\nlayer 32 assigned to device CPU0"
        result = self.run_llama(
            output + "\ntotal time: 8000.5ms, time per step: 250.0ms"
        )
        self.assertFalse(result["ok"])

    def test_cuda_run_rejects_missing_layer_lines(self) -> None:
        result = self.run_llama("total time: 8000.5ms, time per step: 250.0ms")
        self.assertFalse(result["ok"])

    def test_cuda_run_rejects_missing_timing_line(self) -> None:
        result = self.run_llama(cuda_layer_lines())
        self.assertFalse(result["ok"])


class LlamaBenchTests(unittest.TestCase):
    def run_bench(self, row: dict, returncode: int = 0) -> dict:
        with patch.object(
            run_bench,
            "timed",
            return_value=(returncode, json.dumps([row]), "", 1.0, 2048),
        ):
            return run_bench.run_llama_bench(CONFIG, 4, 64, cuda=True)

    def valid_row(self) -> dict:
        return {
            "n_prompt": 64,
            "backends": "CUDA",
            "avg_ns": 1200000,
            "samples_ns": [1200000, 1100000, 1300000],
            "n_threads": 4,
        }

    def test_llama_bench_accepts_matching_cuda_run(self) -> None:
        result = self.run_bench(self.valid_row())
        self.assertTrue(result["ok"])
        self.assertEqual(result["seq_len"], 64)
        self.assertEqual(result["forward_ms"], 1.2)

    def test_llama_bench_rejects_wrong_token_count(self) -> None:
        row = self.valid_row()
        row["n_prompt"] = 63
        self.assertFalse(self.run_bench(row)["ok"])

    def test_llama_bench_rejects_backend_without_cuda(self) -> None:
        row = self.valid_row()
        row["backends"] = "CPU"
        self.assertFalse(self.run_bench(row)["ok"])

    def test_llama_bench_rejects_nonzero_exit_with_valid_json(self) -> None:
        self.assertFalse(self.run_bench(self.valid_row(), returncode=1)["ok"])

    def test_median_or_none_rejects_no_samples(self) -> None:
        self.assertIsNone(run_bench.median_or_none([]))


if __name__ == "__main__":
    unittest.main()
