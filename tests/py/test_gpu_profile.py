"""Tests for aggregation of synthetic Nsight Systems CSV output."""

from __future__ import annotations

import unittest

from scripts import gpu_profile


KERNELS = """Processing [/tmp/x.sqlite] with [gpukernsum]...
Time (%),Total Time (ns),Instances,Avg (ns),Med (ns),Min (ns),Max (ns),StdDev (ns),GridXYZ,BlockXYZ,Name
58.8,6000000,4,1500000.0,1400000.0,1300000,1900000,250000.0,"     2     32      1","   128      1      1",q4k_mm_0123456789abcdef
29.4,3000000,2,1500000.0,1450000.0,1400000,1600000,141421.4,"     2     96      1","   128      1      1",q4k_mm_0123456789abcdef
9.8,1000000,2,500000.0,500000.0,500000,500000,0.0,"    32      1      1","   128      1      1",attention_fwd_0123456789abcdef
2.0,200000,2,100000.0,100000.0,100000,100000,0.0,"     1      1      1","    32      1      1",mystery_kernel_0123456789abcdef
"""

MEMORY = """Processing [/tmp/x.sqlite] with [gpumemtimesum]...
Time (%),Total Time (ns),Count,Avg (ns),Med (ns),Min (ns),Max (ns),StdDev (ns),Operation
99.0,2000000,3,666666.7,600000.0,500000,900000,208166.6,"[CUDA memcpy Host-to-Device]"
1.0,20000,2,10000.0,10000.0,9000,11000,1414.2,"[CUDA memcpy Device-to-Host]"
"""

KERNEL_HEADER = """Time (%),Total Time (ns),Instances,Avg (ns),Med (ns),Min (ns),Max (ns),StdDev (ns),GridXYZ,BlockXYZ,Name
"""


class TraceSummaryTests(unittest.TestCase):
    def test_groups_times_launches_and_gemm_grid_shapes(self) -> None:
        groups, gemm_by_grid, copies = gpu_profile.summarize_trace(
            KERNELS, MEMORY, forwards=2, llama=False, n_layers=0
        )
        self.assertEqual(groups["gemm_q4k"]["ms_per_forward"], 4.5)
        self.assertEqual(groups["gemm_q4k"]["median_ms_per_forward"], 4.25)
        self.assertEqual(groups["gemm_q4k"]["launches_per_forward"], 3.0)
        self.assertEqual(groups["attention"]["ms_per_forward"], 0.5)
        self.assertEqual(groups["attention"]["median_ms_per_forward"], 0.5)
        self.assertEqual(groups["attention"]["launches_per_forward"], 1.0)
        self.assertEqual(groups["other:mystery_kernel"]["ms_per_forward"], 0.1)
        self.assertEqual(groups["other:mystery_kernel"]["median_ms_per_forward"], 0.1)
        self.assertEqual(groups["other:mystery_kernel"]["launches_per_forward"], 1.0)
        self.assertEqual(gemm_by_grid["gemm_q4k grid 2 x 32 x 1"]["ms_per_forward"], 3.0)
        self.assertEqual(gemm_by_grid["gemm_q4k grid 2 x 32 x 1"]["median_ms_per_forward"], 2.8)
        self.assertEqual(gemm_by_grid["gemm_q4k grid 2 x 32 x 1"]["launches_per_forward"], 2.0)
        self.assertEqual(gemm_by_grid["gemm_q4k grid 2 x 96 x 1"]["ms_per_forward"], 1.5)
        self.assertEqual(gemm_by_grid["gemm_q4k grid 2 x 96 x 1"]["median_ms_per_forward"], 1.45)
        self.assertEqual(gemm_by_grid["gemm_q4k grid 2 x 96 x 1"]["launches_per_forward"], 1.0)
        self.assertEqual(sum(item["ms_per_forward"] for item in groups.values()), 5.1)
        self.assertEqual(copies["CUDA memcpy Host-to-Device"], {"ms_total": 2.0, "count": 3})
        self.assertEqual(copies["CUDA memcpy Device-to-Host"], {"ms_total": 0.02, "count": 2})

    def test_llama_trace_checks_attention_launches_per_layer(self) -> None:
        kernels = """Time (%),Total Time (ns),Instances,Avg (ns),Med (ns),Min (ns),Max (ns),StdDev (ns),GridXYZ,BlockXYZ,Name
1.0,2000000,6,333333,300000,200000,400000,0,"1 1 1","32 1 1",flash_attn_kernel
"""
        groups, _, _ = gpu_profile.summarize_trace(
            kernels, MEMORY, forwards=2, llama=True, n_layers=3
        )
        self.assertEqual(groups["attention"]["launches_per_forward"], 3.0)

    def test_llama_trace_rejects_wrong_attention_launch_count(self) -> None:
        # Two attention launches per forward do not match the three layers reported by llama.cpp.
        kernels = KERNELS.replace("1000000,2,500000.0", "1000000,4,250000.0")
        with self.assertRaisesRegex(SystemExit, "expected 3"):
            gpu_profile.summarize_trace(kernels, MEMORY, forwards=2, llama=True, n_layers=3)

    def test_header_only_kernel_table_is_refused(self) -> None:
        with self.assertRaisesRegex(SystemExit, "data rows"):
            gpu_profile.summarize_trace(
                KERNEL_HEADER, MEMORY, forwards=2, llama=False, n_layers=0
            )


if __name__ == "__main__":
    unittest.main()
