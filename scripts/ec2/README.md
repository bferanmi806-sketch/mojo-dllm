# scripts/ec2

Runs the DiffusionGemma-26B CPU parity on one temporary EC2 instance and terminates the instance when the result is
in. The usage, the cost, the safety layers and how to submit a result are in
[docs/cloud-parity.md](../../docs/cloud-parity.md).

| File | Job |
|---|---|
| `launch.sh` | Dry run by default. With `--go` it launches one instance, with timers that end it. `--rehearse` launches a `t3.micro` that proves the transport. `--type`, `--threads`, `--budget-usd` and `--window-hours` widen a run to other x86_64 chips and thread counts under a spending limit. |
| `harvest.sh` | The end of a run in one command: waits for the result, verifies it, restores the evidence, terminates, sweeps. |
| `results.sh` | Reads a run's result block off the serial console and verifies its line count and sha256. |
| `kill.sh` | Terminates by tag, deletes what is left, closes the run's ledger row, and exits 1 on residue. |
| `ledger.sh` | Prints each run's type, price and cost from `state/ledger.csv`, and the totals the budget check uses. |
| `session.sh` | Opens a multi-hour MFA session that the other scripts pick up. |
| `common.sh` | Shared settings and checks (account guard, region, price lookup, ledger and budget checks, session loading). |
| `remote-run.sh`, `report.py` | The job that runs on the instance. `launch.sh` packs them into the user-data. |
| `parse-console.py`, `extract-evidence.py` | Parse the console and restore the evidence file with its checks. |
| `rehearse.sh` | Runs the guest script in an Ubuntu 24.04 container on your machine, up to a named step. |
| `selftest.sh`, `stub-aws.sh` | Tests against a stub `aws`: no account, no network. |
| `mutate.py` | Breaks each guard in a copy and requires a named test to fail. |
| `iam-policy.json` | Draft policy for a restricted user. IAM has not validated it. |

`state/` holds run records and results. Git ignores it.
