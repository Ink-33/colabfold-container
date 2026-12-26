# colabfold-container

A pinned build toolchain for [colabfold-cuda](https://github.com/sokrypton/colabfold-cuda),
packaged as a rootfs: bash 5, gcc 12, CUDA 12.4 devel, and the few host libraries the
build actually uses. Nothing else — no source tree, no weights, no model runtime.

The point is that a build of the CUDA ports should be attributable to one named
toolchain instead of to "whatever the machine had that day".

## Why a pinned toolchain

`build.sh` builds natively: it drives `nvcc` over the sources and writes `./cf-af3`,
`./cf-af2`, and so on. That makes the build a function of the host, and three classes of
problem follow from it:

1. **Shell features.** The build script is a shell program. A feature the host's shell
   does not implement does not fail loudly — an array operation that silently does
   nothing turns a traversal into an infinite loop, and the build "runs" while producing
   a log many megabytes long and no binary. Running the same script under a shell whose
   version you chose removes the class.
2. **Probed capabilities.** The script probes the toolkit instead of assuming it: it asks
   `ptxas` whether it supports an option, looks for the CUPTI headers next to `nvcc`,
   asks a GPU for its compute capability. Those probes resolve differently on every
   machine, so the same tree produces different compile lines — and a probe whose answer
   later changes upstream turns into a real merge conflict rather than a version bump.
   With the toolkit pinned, every probe has one known answer.
3. **Attribution.** With several checkouts and several toolchains in play, "which binary
   produced this number" stops being answerable after the fact. This image fixes the
   toolchain half of that; the tree half is a discipline, written down in
   [MEASUREMENT.md](MEASUREMENT.md).

## What is in the image

| Component | Version | Why |
|---|---|---|
| bash | 5.1 | the build script's shell; associative arrays and negative array subscripts are required |
| CUDA toolkit | 12.4.1 (V12.4.131), devel | `nvcc`, `ptxas`, cuBLAS/cuBLASLt, CUPTI headers (`extras/CUPTI/include`) |
| gcc / g++ | 12.3.0 (the distribution's `gcc-12`) | the host compiler nvcc drives; C++17, and `std::to_chars` for floating point (GCC 11+) |
| binutils | distribution | `as`, `ld`, `ar`, `ranlib`, `nm`, `strip`, `objcopy`, `readelf` |
| glibc + libc6-dev | 2.35 | the rootfs's own C library, and the crt files the linker needs |
| zlib1g-dev | distribution | `<zlib.h>`, included by the featuriser's host code |
| libzstd1 | distribution | `dlopen`-ed at run time, never linked, so no `-dev` package |
| curl, gzip | distribution | run as child processes by the weight fetcher and the CCD reader |

### Pinning a pair, not two versions

nvcc is not one compiler. It preprocesses and compiles the host code with the installed
GCC, and hands the device code to its own front end, so the two have to agree — and taking
the newest of each does not work. Both directions are real, and both were reproduced on
this toolchain's targets:

* **A GCC newer than the toolkit breaks a header nobody wrote.** CUDA 12.4 with GCC 12.4
  fails inside GCC's own `avx512bf16vlintrin.h`, on `__builtin_ia32_cvtne2ps2bf16_*`: the
  header declares builtins the CUDA front end does not know.
* **A GCC older than the sources need breaks the sources.** CUDA 12.4 with GCC 9 parses
  that header and then has no `std::to_chars` for floating point, which arrived in GCC 11.

The rule that follows from the first case: **the GCC must predate the toolkit's release**,
because nvcc only knows the builtins of the GCC releases that existed when it was built.
The `gcc-12` here is 12.3.0 (2023-05), older than this toolkit (2024-02) and inside
NVIDIA's support window. It also keeps the same major version as the toolchains these
ports are otherwise built with, which is what makes cross-toolchain comparisons meaningful.

A version table cannot enforce that, so CI compiles and runs `selftest/compat.cu`: one
translation unit that includes `<immintrin.h>`, calls `std::to_chars` on a `float`, and
takes the address of `copy_file_range` — the first two are the pairing, the third is the C
library (`copy_file_range` is a glibc 2.27 interface, so an older rootfs fails to link, and
a binary built against a newer one fails to load). Both would fail silently otherwise.

Deliberately absent: **cmake, ninja, make, git, python**. `build.sh` invokes no build
generator and no VCS, and the source tree is expected to be mounted rather than cloned.
Python is only needed by the project's own test gates, which are out of scope here — add
`python3-minimal` if you want to run them inside the sandbox.

## cc-relay: why the toolchain needs stubs

Two ways to use a rootfs, and only the first one is well known:

1. **Through a container runtime** (`docker run`, `singularity exec`, …). The rootfs is
   the root filesystem and everything resolves normally. The relay is then a no-op apart
   from one extra `exec`.
2. **Without any runtime**, because unprivileged user namespaces are unavailable at the
   site (`user.max_user_namespaces=0`): the rootfs is just a directory, and a command is
   started by the rootfs's own loader —

   ```
   <rootfs>/lib64/ld-linux-x86-64.so.2 --library-path <dirs> <rootfs>/usr/bin/bash
   ```

   That works for the first process and breaks for its children. A child started by
   plain `exec` is loaded by the loader named in its `PT_INTERP`, which is the **host's**
   `/lib64/ld-linux-x86-64.so.2`. If the host's glibc is older than the rootfs's
   (very common: enterprise distributions ship 2.17), the child dies with
   `GLIBC_2.3x not found`. For a compiler that is every step after the driver: `cc1`,
   `cc1plus`, `as`, `ld`, `collect2`.

The fix is one stub, installed under every name that gets forked. The stub finds the
rootfs by walking up from its own location to the nearest directory that holds a dynamic
loader, then re-executes the real program with the rootfs's loader, pointing `PATH`,
`COMPILER_PATH` and `LIBRARY_PATH` back at the rootfs, and adding `--sysroot` and `-B`
for the compilers (without `--sysroot`, gcc's baked-in `/usr/...` search paths resolve
against the host — which is what produces "cannot find `libm.so.6`" at link time). The
stub uses shell builtins only: it may inherit a `PATH` of rootfs binaries, and any
external command would itself be loaded by the host loader and crash.

The CUDA tools need the same treatment, and this is the subtle part:

* `nvcc` runs the **host compiler** by name, from `PATH` — so the relay's `gcc`/`g++`
  are used, and nothing else is needed.
* `nvcc` runs `cicc`, `ptxas`, `nvlink`, `fatbinary`, `cudafe++` and
  `__nvcc_device_query` from **its own toolkit tree**, by absolute path — `PATH` is not
  consulted. The toolkit splits them: `cicc` is in `nvvm/bin`, the rest in `bin`. So in
  the image each of those is renamed to `<name>.real` and the name `nvcc` calls is the
  stub. Miss one and that stage is started by plain `exec` and lands on the host loader.

Covered names: `bash gcc cc cpp g++ c++ as ld ar ranlib nm strip objcopy readelf cc1
cc1plus collect2` (plus `-12` variants), `nvcc nvdisasm cuobjdump`, and — renamed in place
— `nvcc ptxas nvlink fatbinary cudafe++ __nvcc_device_query bin2c nvprune` in `bin`, and
`cicc` in `nvvm/bin`.

## Build and fetch

CI builds the image on every push to `main`, runs the self-checks, and keeps the archive as
a workflow **artifact** — one file, no reassembly:

```
.github/workflows/build.yml
  free disk space → buildx build → push to ghcr.io → self-checks
  → docker save | gzip -9 → artifact (90 days) + image-meta.txt
```

The archive is `colabfold-toolchain.tar.gz`, about 4 GB: a docker-archive whose layers are
already compressed, so the gzip on top buys nothing but a single file.

Two things are recorded because this artifact is the only copy of that exact toolchain:

* a **step summary** on the run (commit, run, build time, artifact id, size, expiry,
  archive sha256, uncompressed size, ghcr digest, version lines), which outlives the log;
* **`image-meta.txt`** — the same facts as `key=value`, also uploaded as its own small
  artifact named `colabfold-toolchain-meta`. Keep that file next to a deployed sandbox: it
  is how a later reader answers "which build is this, and can it still be fetched".

Retention is **90 days**, the maximum GitHub allows. Past that the artifact is gone and the
toolchain has to be rebuilt from the commit in the summary.

### Fetch it

The download endpoint needs a token and answers with a short-lived *signed* URL in a
redirect. The signed URL itself is not authenticated, which is what makes a
multi-connection, resumable fetch possible at all:

```
token → GET .../artifacts/<id>/zip (302) → Location: <blob URL with sig=…>
      → aria2c -x16 -s16 -c <that URL>
```

`scripts/fetch_image.sh` does exactly that, and nothing else with the token: it is used for
one header-only request, never written anywhere.

```sh
scripts/fetch_image.sh --out-dir /tmp/colabfold-image
#   --repo OWNER/REPO   --artifact NAME   --run-id ID   --sha256 HEX   --keep-zip
```

It prints the artifact id, size, expiry and commit; prints the resolved URL **redacted**
(host, and whether it carries a `sig=` parameter) because a full signed URL is a bearer
credential for about a minute; downloads with aria2c; verifies the archive's sha256 against
the one inside the artifact; and writes `image-meta.txt`.

Then move it, check it again on the receiving side, and drop the local copies:

```sh
rsync -avP /tmp/colabfold-image/colabfold-toolchain.tar.gz <host>:<somewhere>/transfer/
# on the receiving side:  sha256sum -c colabfold-toolchain.tar.gz.sha256
rm -rf /tmp/colabfold-image          # nothing large stays on the fetching machine
```

Only `image-meta.txt` and the `.sha256` are worth keeping locally: a few hundred bytes that
identify the toolchain and prove a later download is the same one.

To build locally instead:

```sh
docker build -t colabfold-toolchain:latest .
docker save colabfold-toolchain:latest | gzip -9 > colabfold-toolchain.tar.gz
```

## Use it where namespaces are unavailable

```sh
# 1. image archive -> plain rootfs directory (no runtime, no namespaces, no root)
./scripts/extract_sandbox.sh colabfold-toolchain.tar.gz /path/to/colabfold-toolchain.sandbox
# 2. ask the toolchain what it is
COLABFOLD_SANDBOX=/path/to/colabfold-toolchain.sandbox ./colabfold-exec.sh info

# 3. build, from a checkout that is mounted or copied in
cd /path/to/colabfold-cuda
COLABFOLD_SANDBOX=/path/to/colabfold-toolchain.sandbox \
  /path/to/colabfold-exec.sh bash build.sh af2 --archs="70"
```

`colabfold-exec.sh` puts the rootfs's libraries first and the host's driver directories
(`/usr/lib64`, `/usr/local/nvidia/lib64`, overridable with `COLABFOLD_HOST_LIB_PATH`)
last: `libcuda.so.1` must come from the host because it is part of the driver, and a host
library loaded by a newer rootfs loader is the safe direction.

### One step that is easy to miss: absolute symlinks

An OCI image is built to **be** the root filesystem, so it contains absolute symlinks —
`usr/lib64/ld-linux-x86-64.so.2 -> /lib/x86_64-linux-gnu/…`, `usr/local/cuda ->
/etc/alternatives/cuda`, and the `/opt/cc-relay` stubs. Inside a container those are
correct. In a rootfs used as a *directory* they are not: `/lib/...` is the host's `/lib`,
so each one either dangles or silently resolves to a host file of another version. The
symptom is a "missing" binary that is plainly present.

`scripts/rebase_symlinks.sh <rootfs>` rewrites every absolute link as a relative one. It is
idempotent, needs no root, and does not change what the tree resolves to *as a root*
(`/lib64 -> usr/lib64` still finds the loader either way), so the same directory works both
ways. `scripts/extract_sandbox.sh` runs it as its last step; if you built the sandbox with
`apptainer build --fakeroot` instead, run it on the result before anything else.

Two things it deliberately does **not** do, and both matter:

* The rootfs's `usr/bin` is **not** on `PATH`. `build.sh` calls `sha256sum`, `sed`, `sort`,
  `cut`, `cat` constantly; a rootfs binary invoked by plain exec is loaded by the host
  loader and dies, so those utilities must keep coming from the host. Only stub
  directories are put on `PATH` — `opt/cc-relay` and the CUDA `bin` — because every name
  in them is a script that re-enters the rootfs loader. `bash` is one of those stubs, so
  anything that re-invokes the shell by name gets the pinned 5.1 rather than the host's.
* `LD_LIBRARY_PATH` is **not** exported. It would apply to every child, including host
  programs such as the driver query, `curl` and `gzip`, and pointing those at a newer
  libc than their own loader is a crash. Rootfs programs get their libraries from the
  loader's `--library-path`; rootfs children get there through the stubs.

A command that contains a slash is treated as a path and started through the rootfs
loader, which is how a binary *built by* this toolchain has to be run:

```sh
COLABFOLD_SANDBOX=/path/to/colabfold-toolchain.sandbox \
  /path/to/colabfold-exec.sh ./cf-af2 --a3m=fixtures/5caj-a.a3m --weights=$W --out=A.pdb
```

If `apptainer`/`singularity` is available and permitted at the site,
`apptainer build --fakeroot --sandbox <dir> docker-archive:colabfold-toolchain.tar`
produces an equivalent rootfs; `scripts/extract_sandbox.sh` is the fallback that needs
nothing but `tar`. It sniffs each layer's magic, so it does not matter whether the archive
was written by a classic image store (plain `<id>/layer.tar`) or by a containerd-backed
one (already-compressed `blobs/sha256/...`) — and it applies the OCI whiteouts, so the tree
it produces is the image's, not a union of leftovers.

## Pitfalls this image is built around

Four failures that anyone driving a container rootfs from a host loader will meet. Each one
is silent: the tree looks complete, and something works slightly less than it should.

**1. Absolute symlinks point at the host.** An image is built to *be* `/`, so it carries
`usr/lib64/ld-linux-x86-64.so.2 -> /lib/x86_64-linux-gnu/…`, `usr/local/cuda ->
/etc/alternatives/cuda` and similar. Used as a directory those resolve against the host:
the loader dangles, `nvcc` lands somewhere that does not exist. Rebase them to relative
(`scripts/rebase_symlinks.sh`), which leaves the semantics unchanged when the tree *is* the
root.

**2. A relay stub's `PATH` leaks into the programs it starts.** The stub must put its own
directories first so a compiler finds its subprograms — but if it also puts the rootfs's
`usr/bin` on `PATH`, then every utility the started program runs (`sed`, `sha256sum`,
`readlink`) is a rootfs binary, started by plain `exec`, and therefore dead on the host
loader (`GLIBC_2.3x not found`). Only stub directories belong on that `PATH`; ordinary
utilities have to come from the host.

**3. Two compiler trees, and glob order picks one.** If the image ends up with two GCC
releases, `<rootfs>/usr/lib/gcc/*/*/cc1plus` matches whichever sorts first — and nvcc asks
the host compiler which version it is, then compiles to *that* version's builtin table. A
`cc1plus` from the 11 tree under a 12 driver moved the CUDA front end back a release and
made `<immintrin.h>` fail on `_Float16`. Pin the release explicitly and assert it in CI
(`__GNUC__`, and which `cc1plus` the stub resolves).

**4. CUPTI, in the layout the build probes for.** NVIDIA's OCI packages install CUPTI
under `targets/<arch>/{include,lib}`; the runfile installer, and colabfold-cuda's probe,
expect `extras/CUPTI/include/cupti.h`. When the probe misses, the profiler is compiled out
with no error — the binary runs, it just has no `--profile`, and timings stop being
attributable. The image links the two directories into the probed location, and CI both
compiles `#include <cupti.h>` and loads `libcupti.so.12`.

A related measurement note, in [MEASUREMENT.md](MEASUREMENT.md): `cf-af2` is **not**
byte-reproducible — two builds of one tree differ in the binary, and even the SASS line
count moves. The criterion that means something is that the *outputs* are identical.

`build.sh` reads no environment variable, so it cannot be pointed at the toolchain by
accident: the only way a build uses this toolchain is being *run* by it.

## What CI asserts

Every build runs, and fails the build on:

1. `bash --version` reports 5.x, `nvcc --version` reports `release 12.4`, `g++` reports 12.
2. Through the relay: a `.so` compiles (`gcc` → `cc1` → `as` → `ld`, crt and headers from
   the rootfs) **and** a separate process `dlopen`s it and gets the expected value back
   (so the artifact matches the rootfs's libc, not the host's).
3. Through the relay, a real CUDA build for `sm_70` with the link line the ports use
   (`-lcublas -lcublasLt -ldl`), then `cuobjdump -sass` finds the kernel — this is what
   proves `cicc`/`ptxas`/`fatbinary` are reachable, since nvcc does not look them up on
   `PATH`.
4. `selftest/compat.cu`, compiled by nvcc and then **run**: `<immintrin.h>` (the GCC/nvcc
   pairing), `std::to_chars` on a `float` (the other direction of the same pairing), and
   `copy_file_range` (a glibc 2.27 interface).
5. The same, with the rootfs **unpacked into a directory** and started by its own loader
   (`selftest/sandbox_selftest.sh`). That is the mode a real site uses, and the only one
   where the relay's root detection and the host-loader failure mode are exercised at
   all. It compiles a `.cu`, runs the pairing test, and does an nvcc compile through
   `PATH` as a build script would.

No GPU is required: compiling for `sm_70` needs no Volta card, only the toolkit.

## Limits

* The image pins the **toolchain**, not the sources. Bind or copy a checkout in; the
  image will not clone one for you and holds no weights.
* Two builds of the same tree on the same machine are not necessarily byte-identical
  binaries (the fatbin section is not reproducible). A binary digest is an identity, not
  an equivalence proof — see [MEASUREMENT.md](MEASUREMENT.md) for what to record and why.
* `build.sh` does not read the environment, so it will not notice this toolchain by
  itself: run it through `colabfold-exec.sh`.
* Roughly 9 GB unpacked, ~3 GB as the gzipped archive. Budget disk accordingly.
