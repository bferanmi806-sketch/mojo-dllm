# Troubleshooting

## Run `./mojo-dllm doctor` first

`./mojo-dllm doctor` reads the machine and changes nothing. It prints one line
per check and, under every line that is not `ok`, how to fix it. A `fail` makes
`doctor` exit 1. A `warn` leaves the exit status at 0. `setup` stops on a `fail`
in its first three checks (platform, glibc, cpu).

Find the line `doctor` printed for you below. Each heading copies the text
`doctor` prints; a word in capitals stands for a value from your machine.

## platform

### SYSTEM MACHINE; mojo-dllm needs Linux x86_64

`doctor` passes this check only when Python reports the system as `Linux` and
the machine as `x86_64`. The fix `doctor` prints: `run it on a Linux x86_64
machine or in a container`.

## glibc

### not found; the Mojo wheels need glibc 2.34 or newer

This means `platform.libc_ver()` did not identify glibc. The fix `doctor`
prints: `use a glibc distribution such as Ubuntu 22.04 or newer`.

### VERSION; the Mojo wheels need 2.34 or newer

This means the glibc version is below 2.34. The fix `doctor` prints:
`upgrade the distribution (Ubuntu 22.04 or newer ships glibc 2.35)`.

## cpu

### no AVX2 in /proc/cpuinfo; the CPU kernels need it

This means no `flags` line in `/proc/cpuinfo` lists `avx2`. The fix `doctor`
prints: `run it on a CPU with AVX2 (Intel Haswell or AMD Excavator and newer)`.
If `/proc/cpuinfo` cannot be read, `doctor` instead warns with
`cannot read /proc/cpuinfo: REASON; AVX2 was not checked` and prints that the
CPU kernels need AVX2.

## memory

### MemAvailable not readable from /proc/meminfo

This means `/proc/meminfo` has no `MemAvailable` line. The fix `doctor`
prints: `make sure about 6 GiB are free before you run a model`. If the file
cannot be read at all, the warning says
`cannot read /proc/meminfo: REASON` and prints the same fix.

### N GiB available; a Q4_K_M 8B model needs about 6

This means `MemAvailable` is below 6 GiB. The fix `doctor` prints:
`close other programs before you run a model`.

## toolchain

### uv not found

This means `shutil.which("uv")` finds nothing. The fix `doctor` prints:
`curl -LsSf https://astral.sh/uv/install.sh | sh`.

### mojo PIN is not installed in .venv

This means `uv run --frozen --no-sync mojo --version` produced no version. PIN
is the `mojo==` version in `pyproject.toml`. The fix `doctor` prints:
`./mojo-dllm setup`. If the command failed with a reason, `doctor` includes
it as `mojo PIN could not be run in .venv: REASON`.

### mojo FOUND found, pyproject.toml pins PIN

This means the version reported by the command does not match the pin in
`pyproject.toml`. The fix `doctor` prints: `uv sync --frozen`.

## binary

### build/mojo-dllm does not exist

This means the binary file is missing. The fix `doctor` prints:
`./mojo-dllm setup`.

### build/mojo-dllm is older than its sources (src/, pyproject.toml, uv.lock, scripts/build.sh)

This means one of the listed build inputs is newer than the binary. The fix
`doctor` prints: `./mojo-dllm setup`. If there are no Mojo sources under
`src/`, `doctor` reports `no sources found under src/, so the binary cannot be
compared with them` and prints `restore src/ from git`. A missing build stamp
is reported as `build/mojo-dllm has no stamp, so its Mojo version and GPU
architecture are unknown`. A different stamp is reported as
`build/mojo-dllm was built for a different setup (DETAILS)`; DETAILS names a
changed Mojo version or GPU architecture. Both stamp cases print the same fix.
For errors from the binary itself, see [Errors](cli.md#errors).

## gpu

### no NVIDIA GPU found (nvidia-smi missing or failed)

This is the fallback when no GPU probe reason is available. With the real
machine probes, a missing or failed `nvidia-smi` reports the reason as
`nvidia-smi failed: REASON`. The fix `doctor` prints:
`device: cpu will be used`. With `--device auto`, `run` and `setup` continue
on the CPU when no usable GPU is found.

### nvidia-smi output is unreadable: nvidia-smi printed a line the launcher cannot read: 'LINE'

This means a line of the `nvidia-smi` query is not a GPU name, compute
capability and free-memory value. The fix `doctor` prints:
`run nvidia-smi and check the driver; device: cpu will be used`. With
`--device auto`, `run` and `setup` now continue on the CPU for this case.

### nvidia-smi lists no device

This means the query returned no GPU lines. The fix `doctor` prints:
`device: cpu will be used`.

### NAME, compute X.Y is below 8.0, driver VERSION

This means no listed GPU has compute capability 8.0 or newer. NAME and VERSION
come from the first GPU and its driver; the driver part is omitted if no driver
version was returned. The fix `doctor` prints:
`device: cpu will be used (the GPU kernels need compute 8.0 or newer)`.

## model

### llada-8b (Q4_K_M) is not in the Hugging Face cache

This means the default model is not in the cache. The fix `doctor` prints:
`./mojo-dllm pull`. If a cached file has not passed its sha256 check,
`doctor` shows its path followed by `(not verified against its sha256)`. If
the cache cannot be read, it reports `cannot look for llada-8b in the Hugging Face cache: REASON`.
All three cases print the same fix.
