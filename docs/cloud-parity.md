# Cloud parity runs

The DiffusionGemma-26B parity in [Correctness](correctness.md#diffusiongemma) needs a machine most people do not
own. One pass holds about 25.6 GiB resident, the llama.cpp reference needs its own build, and the model file is
16.8 GB. `scripts/ec2/` runs the same protocol (`dg-fixed-input-v1`) on one temporary EC2 instance and terminates
the instance when the result is in.

The run also gives you a second CPU. The recorded calibration ran on one AMD EPYC, and a result from another CPU is
new evidence about the same inputs.

You do not need any of this to work on mojo-dllm. The scripts run on your machine, bill your AWS account, and launch
nothing until you pass `--go`.

## What you need

- An AWS account, the AWS CLI v2 and working credentials (a profile, SSO or environment variables). `launch.sh`
  refuses to start unless `--account` names the account the credentials belong to.
- Permission to run, describe and terminate instances, and to create and delete one security group.
  `scripts/ec2/iam-policy.json` is a draft policy for a restricted user. IAM has not validated it, so read it before
  you attach it.
- `bash`, `python3`, `tar`, `gzip` and `base64` on your machine.
- An on-demand vCPU quota that fits the instance type (16 for the default). The `DryRun` call of EC2 does not check
  quotas, so `launch.sh` reads the quota of the type's own family (Standard, G and VT, or P), counts the running
  instances of that family and refuses a launch that does not fit. For a family whose quota it does not know (Inf,
  HPC, Trn) it says so and checks nothing.
- Money. `m7i.4xlarge` (16 vCPU, 64 GiB) costs $0.8064 an hour in `us-east-2` at the time of writing; check the
  current price. `launch.sh` prints the worst case for your cap before it launches, and the instance powers itself
  off at the cap. For another type it reads the on-demand price from the Pricing API (`pricing:GetProducts`, served
  from `us-east-1`). `EC2_PRICE_PER_HOUR` replaces that price, and a price it cannot read is named in the plan.

The instance runs Ubuntu 24.04 with a 100 GB gp3 root volume. It needs outbound internet to reach GitHub, PyPI,
Modular's package index and Hugging Face. The default VPC's public subnets give it that.

## Steps

All commands run from the repository root. Each prints what it did and exits non-zero when it could not prove a
step.

1. **Dry run.** `bash scripts/ec2/launch.sh` checks your credentials, the quota and the user-data, asks EC2 for a
   `DryRun` of `RunInstances` and `CreateSecurityGroup`, and launches nothing.
2. **Rehearsal (optional).** `bash scripts/ec2/launch.sh --rehearse --go --account <id>` launches a `t3.micro` for
   at most 30 minutes. It runs the guest script without the build and the model, prints a console-sized payload and
   powers itself off. It costs a few cents and proves the console transport, the self-shutdown and the cleanup in
   your account before the real run.
3. **Launch.** `bash scripts/ec2/launch.sh --go --account <id> --max-minutes 180` returns after the instance prints
   its start marker. `--sha` picks the commit (default: `main` on GitHub). The instance clones `EC2_REPO_URL`
   (default `dllm-labs/mojo-dllm`), so a commit you test must be pushed there or to the fork you name.
4. **Collect.** `bash scripts/ec2/harvest.sh --run <id>` waits for the final result block, verifies it, restores the
   evidence file, terminates the instance and prints the sweep. Run it when `launch.sh` tells you to. Ctrl-C stops
   the waiting and terminates nothing.
5. **Check the sweep.** `harvest.sh` ends with `SWEEP: instances=[] volumes=[] groups=[]` for the account and region
   it names. If it reports residue, run `bash scripts/ec2/kill.sh --run <id>` (or `--all`) until it exits 0.

`--name`, `--tag K=V`, `--subnet`, `--sg` and `--ami` match an existing account's conventions, `--type` changes the
instance (32 GiB classes are out: one pass peaks near 26 GiB), and `EC2_REGION` changes the region.
`bash scripts/ec2/launch.sh --help` lists every option.

## Other chips, thread counts and a budget

The default is one `m7i.4xlarge` at 8 threads, the setting of the recorded calibration. Three options widen it.

- `--type` picks another x86_64 instance type (one pass peaks near 26 GiB, so pick 64 GiB or more). `launch.sh` refuses
  an Arm type, because the Mojo toolchain needs x86_64, a GPU or Inferentia type, because the image carries no
  driver, and any type whose properties it cannot read. Next to the `cpu:` line the
  guest writes an `isa:` line (which of `avx2`, `avx512f`, `avx512_vnni`, `avx_vnni`, `avx512_bf16`, `amx_tile`,
  `amx_int8` and `amx_bf16` the CPU has) and a `topology:` line (sockets, cores per socket, threads per core, NUMA
  nodes), so a result from another chip says what it ran on.
- `--threads N` (1 to 512, default 8) sets the thread count of the reference and candidate passes. The guest cuts it
  to the CPU count of the instance. The calibration was recorded at 8 threads, so a result at another count is a new
  measurement and does not replace it.
- `--budget-usd N` and `--window-hours N` hold a series of runs to a limit. Each launch writes a row to
  `scripts/ec2/state/ledger.csv`, and `kill.sh` (which `harvest.sh` runs) closes the row with the real minutes. A
  launch is refused when the closed runs, the open runs at their worst case (price times cap) and the new run at its
  worst case would pass the budget, or when the new run would end after the window that began with the first launch in
  the ledger. A guard that cannot check refuses: a type with no known price, or an earlier run with no price, stops
  the launch. `bash scripts/ec2/ledger.sh` prints every run and the totals.

The ledger counts compute only. The root volume and the traffic cost a little more, and a run launched from another
checkout has its own ledger.

## What the instance does

1. Starts the model download in the background (resumable, checked against the pinned size and sha256).
2. Installs the packages, `uv` and the pinned Mojo toolchain, then builds `build/mojo-dllm` and the llama.cpp
   reference at its pinned commit. Both builds pick the CPU's instruction set at build time, so they happen on the
   instance.
3. Runs `bench/parity.py --phase ref` (four prompts, five reference outputs each), then
   `bench/dg_candidate.py` for each of the four variants (`unified`, `cached`, `unified-sc`, `cached-sc`) on each
   prompt, then `bench/parity.py --phase compare`.
4. Prints the result on the serial console as blocks with a line count and a sha256. A `STATUS: running` block marks
   progress, `complete` or `partial` ends the run. The evidence file (`bench/parity/<date>-diffusion-gemma-<stem>.json`)
   travels as compressed base64 lines, and `scripts/ec2/extract-evidence.py` restores it with its checks.

Every step has a time cap, so a stuck download or build ends the run with a partial result instead of billing
until the hard cap.

## How the run ends

Each layer works without the others.

- The instance terminates on any guest shutdown (`instance-initiated-shutdown-behavior terminate`).
- The first lines of the user-data schedule a shutdown at the cap and a forced power-off five minutes later, then
  switch sshd off. The instance has no key pair, no instance profile and no inbound rule.
- `remote-run.sh` keeps its own time budget and powers off on any exit, with a partial block if the run did not
  finish.
- The root volume is deleted with the instance.
- `launch.sh` terminates what it started when the start marker does not appear within 12 minutes.
- `kill.sh` terminates by tag, deletes the tagged security group and volumes, and exits 1 on residue.

The timers live inside the guest. A hung guest kernel keeps billing until you run `kill.sh`, and the tooling adds no
CloudWatch alarm or Lambda to your account. Note the deadline `launch.sh` prints and check on the instance then.
CloudTrail records every call these scripts make.

## Submitting a result

The result file is `scripts/ec2/state/<run>.evidence/<date>-diffusion-gemma-<stem>.json`. To contribute it:

1. Copy it to `bench/parity/` in your checkout.
2. Run `uv run --no-project python scripts/bench_table.py --write` and commit the tables it rewrites. CI fails on
   drift.
3. Open a pull request that adds those files. In the description, give the CPU model and instance type (the first
   lines of `state/<run>.result.txt`), the thread count, the `isa:` and `topology:` lines, the commit, and the
   metric lines.

A refusal is a result as well. When `compare` stops because the numbers fall outside the bound, or the reference does
not reproduce the calibration on your CPU, no file is written. Open an issue with the `compare:` lines from
`state/<run>.result.txt`. The bound applies to the recorded CPU and reference build (see
[Correctness](correctness.md#diffusiongemma)), and a different CPU can leave it for legitimate reasons.

The large outputs (256 MiB per pass) stay on the instance and go away with it.

## Testing the scripts

```bash
bash scripts/ec2/selftest.sh        # a stub `aws`; no account, no network
python3 scripts/ec2/mutate.py       # breaks each guard in a copy and expects a named test to fail; slow
```

`ci-local.sh` and CI run the self-test. `mutate.py` is the proof that its checks bite; run it after you change a
guard. `bash scripts/ec2/rehearse.sh` runs the guest script in an Ubuntu 24.04 container on your machine, with the
real network, up to a named step (default `build-llama.cpp`). It needs `podman` and up to 20 GB of disk (the model download runs in the
background while the builds go), and it stops before the model is needed.

## Reuse for other jobs

`remote-run.sh` is the job. `launch.sh`, `results.sh`, `harvest.sh` and `kill.sh` handle the instance, its timers
and its cleanup. They name the job's two files, its `DG_` variables and its `DGR` result blocks, so rename those
together with the job. Keep the kill chain, and keep the self-test and the mutants current with every change.

## Status

The scripts run against a stub `aws` in the self-test and, up to the llama.cpp build, in a container. The console
path, the self-shutdown and the cost on a real account come from the rehearsal in step 2. Treat a first run as one
that needs watching.
