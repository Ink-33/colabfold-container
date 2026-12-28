# syntax=docker/dockerfile:1
#
# colabfold-container — a pinned build toolchain for colabfold-cuda, shipped as a rootfs.
#
# What it fixes
# -------------
# colabfold-cuda builds natively: `bash build.sh` drives nvcc over the sources and writes
# ./cf-af3, ./cf-af2, ... A build made on the host therefore inherits whatever the host
# happens to provide — the shell's version, the CUDA release, the compiler, the C library
# — and the numbers a build produces then cannot be attributed to a single toolchain:
#
#   * a shell feature the host's shell does not implement turns into a hang or a wrong
#     answer, with the failure showing up as an enormous log and a build that "ran" but
#     produced nothing;
#   * behaviour that a build script *probes* (an nvcc flag, a ptxas option, a shell
#     capability) resolves differently per machine, so the same tree builds differently;
#   * several checkouts plus several toolchains make "which binary produced this number"
#     unanswerable after the fact.
#
# This image answers the third one only partly (it cannot know your checkouts), but it
# removes the first two completely: every version in here is a version we chose and can
# name later — bash 5, gcc 12, CUDA 12.8 — and the image prints them.
#
# What is in here, and why only this
# ----------------------------------
# `build.sh` needs exactly: a shell (associative arrays and negative array subscripts —
# bash 4.3+), coreutils, `g++` with C++17, nvcc with cuBLAS/cuBLASLt and the CUPTI
# headers (the ports link -lcublas -lcublasLt -ldl and read cupti.h for --profile),
# `zlib.h` for the featuriser's host code, and `curl`/`gzip`, which the weight fetcher and
# the CCD reader run as child processes. libzstd is dlopen-ed, never linked, so the
# runtime library is enough and the -dev package is not needed.
#
# Deliberately absent: cmake, ninja, make, git, python. `build.sh` invokes no build
# generator and no VCS; the source tree is expected to be mounted, not cloned. Python is
# only used by the project's own test gates, which are out of scope here (add
# python3-minimal if you want to run them inside the sandbox).
#
# Build and ship
# --------------
#   docker build -t colabfold-toolchain:latest .
#   docker save colabfold-toolchain:latest | gzip -9 > colabfold-toolchain.tar.gz
#
# The archive is a plain docker-archive. Unpack it into a directory with
# scripts/extract_sandbox.sh and drive it with colabfold-exec.sh; see README.md.

FROM nvidia/cuda:12.8.1-devel-ubuntu22.04

ARG DEBIAN_FRONTEND=noninteractive
ENV LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    CUDA_HOME=/usr/local/cuda \
    PATH=/usr/local/cuda/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# g++/gcc 12 rather than the distribution default: the newest C++17 compiler the base
# distribution packages, and a single pinned release is the whole point of the image.
# libc6-dev supplies crt1.o, the libc headers and (with --sysroot) the crt files the
# linker needs; binutils supplies as/ld/ar/ranlib/nm/strip/objcopy/readelf.
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      gcc-12 g++-12 libc6-dev binutils \
      zlib1g-dev libzstd1 \
      curl gzip ca-certificates \
 && rm -rf /var/lib/apt/lists/* \
 && update-alternatives --install /usr/bin/gcc gcc /usr/bin/gcc-12 100 \
 && update-alternatives --install /usr/bin/g++ g++ /usr/bin/g++-12 100 \
 && update-alternatives --install /usr/bin/cc cc /usr/bin/gcc-12 100 \
 && update-alternatives --install /usr/bin/c++ c++ /usr/bin/g++-12 100 \
 && update-alternatives --install /usr/bin/cpp cpp /usr/bin/cpp-12 100

# ---------------------------------------------------------------------------
# The relay: one stub, many names. Mechanism and rationale in cc-relay/shim.
#
# Two groups of names are wired:
#   * what a compiler driver forks by name, plus the binutils and the shell users call
#     directly (gcc, cc1, as, ld, bash, ...) — these live in /opt/cc-relay. `bash` is on
#     that list so that anything invoking `bash` from PATH gets the pinned 5.1 and not the
#     host's shell, which is the whole reason this image exists.
#   * what nvcc forks from its own tree by absolute path — nvcc does not look those up
#     on PATH (verified), so the vendor binary is renamed to <name>.real and the name
#     nvcc calls is the stub. Miss one and that stage is started by plain exec and lands
#     on the host loader. The toolkit splits them: `cicc` is in nvvm/bin, everything else
#     in bin, and `__nvcc_device_query` runs even for a plain compile.
# ---------------------------------------------------------------------------
COPY cc-relay/shim /opt/cc-relay/shim

RUN set -eux; \
    chmod 0755 /opt/cc-relay/shim; \
    for t in gcc gcc-12 cc cpp cpp-12 g++ g++-12 c++ \
             as ld ar ranlib nm strip objcopy readelf \
             cc1 cc1plus collect2 \
             bash; do \
      ln -sfn /opt/cc-relay/shim "/opt/cc-relay/$t"; \
    done; \
    for t in nvcc ptxas nvlink fatbinary cudafe++ __nvcc_device_query bin2c nvprune; do \
      if [ -x "$CUDA_HOME/bin/$t" ]; then \
        mv "$CUDA_HOME/bin/$t" "$CUDA_HOME/bin/$t.real"; \
        ln -sfn /opt/cc-relay/shim "$CUDA_HOME/bin/$t"; \
      fi; \
    done; \
    for t in cicc; do \
      if [ -x "$CUDA_HOME/nvvm/bin/$t" ]; then \
        mv "$CUDA_HOME/nvvm/bin/$t" "$CUDA_HOME/nvvm/bin/$t.real"; \
        ln -sfn /opt/cc-relay/shim "$CUDA_HOME/nvvm/bin/$t"; \
      fi; \
    done; \
    test -L "$CUDA_HOME/bin/nvcc"; \
    test -x "$CUDA_HOME/bin/nvcc.real"; \
    test -L "$CUDA_HOME/bin/ptxas"; \
    test -L "$CUDA_HOME/nvvm/bin/cicc"; \
    test -x "$CUDA_HOME/nvvm/bin/cicc.real"; \
    test -L /opt/cc-relay/gcc; \
    ls -l "$CUDA_HOME/bin" | grep -E 'real|->' ; \
    ls -l /opt/cc-relay/gcc "$CUDA_HOME/bin/nvcc" "$CUDA_HOME/nvvm/bin/cicc"

# ---------------------------------------------------------------------------
# Self-check: the versions are the pinned ones, not "whatever it resolved to".
# The exact lines are printed so a build log is evidence on its own.
# ---------------------------------------------------------------------------
RUN set -eux; \
    bash --version > /tmp/v-bash.txt 2>&1; head -1 /tmp/v-bash.txt; \
    grep -q 'version 5\.' /tmp/v-bash.txt; \
    nvcc --version > /tmp/v-nvcc.txt 2>&1; tail -2 /tmp/v-nvcc.txt; \
    grep -q 'release 12\.8' /tmp/v-nvcc.txt; \
    nvcc --list-gpu-arch > /tmp/v-archs.txt 2>&1; echo "gpu arches:"; cat /tmp/v-archs.txt; \
    grep -qx 'compute_70' /tmp/v-archs.txt; \
    gcc --version > /tmp/v-gcc.txt 2>&1; head -1 /tmp/v-gcc.txt; \
    g++ --version > /tmp/v-gxx.txt 2>&1; head -1 /tmp/v-gxx.txt; \
    grep -q ' 12\.' /tmp/v-gxx.txt; \
    cuobjdump --version > /tmp/v-cuobj.txt 2>&1; tail -2 /tmp/v-cuobj.txt; \
    rm -f /tmp/v-*.txt

# ---------------------------------------------------------------------------
# Self-check: the relay resolves *one* compiler tree. A second installed gcc release is
# enough to break the pairing silently — the driver reports 12, cc1plus comes from the 11
# tree, nvcc derives --gnu_version=110400 from it and then rejects <immintrin.h> on
# `_Float16`. So the assertion is on what nvcc concludes, not on which packages exist.
# ---------------------------------------------------------------------------
RUN set -eux; \
    test -x /usr/lib/gcc/x86_64-linux-gnu/12/cc1plus; \
    /opt/cc-relay/gcc -dM -E -x c++ /dev/null > /tmp/predef.txt; \
    grep -q '__GNUC__ 12' /tmp/predef.txt \
      || { echo "the relay is not using the pinned gcc tree"; exit 1; }; \
    rm -f /tmp/predef.txt

# ---------------------------------------------------------------------------
# CUPTI, in the layout the build script probes for.
#
# build.sh finds CUPTI by testing <toolkit>/extras/CUPTI/include/cupti.h — the layout the
# runfile installer produces. Current OCI packages install CUPTI under targets/<arch>/
# instead and leave extras/CUPTI/ holding samples only, so the probe fails and the
# profiler is compiled out silently: the binary still runs, it just has no --profile.
# That is a loss nobody notices until timings can no longer be attributed, so the two
# directories are linked into the probed place here and asserted below.
# ---------------------------------------------------------------------------
RUN set -eux; \
    ln -sfn ../../targets/x86_64-linux/include "$CUDA_HOME/extras/CUPTI/include"; \
    ln -sfn ../../targets/x86_64-linux/lib "$CUDA_HOME/extras/CUPTI/lib64"; \
    test -f "$CUDA_HOME/extras/CUPTI/include/cupti.h"; \
    test -e "$CUDA_HOME/extras/CUPTI/lib64/libcupti.so.12"; \
    ls -l "$CUDA_HOME/extras/CUPTI/include" "$CUDA_HOME/extras/CUPTI/lib64"

# ---------------------------------------------------------------------------
# Self-check: `command -v nvcc` resolves *inside* the toolkit.
#
# build.sh infers the toolkit root as `dirname dirname $(command -v nvcc)` and probes for
# CUPTI relative to it. A convenience stub for nvcc in a directory earlier on PATH moves
# that inference to the wrong root, CUPTI is then "not found", and the profiler is compiled
# out without an error — the build still succeeds, because the CUPTI header happens to sit
# on nvcc's default include path. The tool still works, its stamp just stops saying that
# profiling is in it. So the CUDA names live only in the toolkit's own directories, and the
# inference itself is asserted here.
# ---------------------------------------------------------------------------
RUN set -eux; \
    nvcc_bin=$(bash -c 'command -v nvcc'); \
    echo "nvcc resolves to: $nvcc_bin"; \
    case $nvcc_bin in "$CUDA_HOME"/bin/*) ;; *) echo "nvcc resolves outside the toolkit"; exit 1 ;; esac; \
    root=$(dirname "$(dirname "$nvcc_bin")"); \
    echo "toolkit root build.sh would infer: $root"; \
    test -f "$root/extras/CUPTI/include/cupti.h" \
      || { echo "build.sh would not find CUPTI under $root"; exit 1; }

# ---------------------------------------------------------------------------
# Self-check: what a profiled binary needs — the header compiles, the library loads.
# ---------------------------------------------------------------------------
COPY selftest /opt/selftest

RUN set -eux; \
    cd /tmp; \
    $CUDA_HOME/bin/nvcc -O2 -std=c++17 -arch=sm_70 \
        -I"$CUDA_HOME/extras/CUPTI/include" /opt/selftest/cupti_probe.cu -o /tmp/cupti_probe; \
    /tmp/cupti_probe; \
    rm -f /tmp/cupti_probe

# ---------------------------------------------------------------------------
# Self-check: compile through the relay, then load the result in a separate process.
# Compiling proves the driver found cc1/as/ld/crt in the rootfs; loading proves the
# artifact matches the rootfs's libc rather than the host's.
# ---------------------------------------------------------------------------
RUN set -eux; \
    cd /tmp; \
    /opt/cc-relay/gcc -O2 -fPIC -shared /opt/selftest/probe.c -o /tmp/libprobe.so; \
    /opt/cc-relay/gcc -O2 /opt/selftest/dlopen_probe.c -o /tmp/dlopen_probe -ldl; \
    /tmp/dlopen_probe /tmp/libprobe.so 42; \
    /opt/cc-relay/g++ -O2 -fPIC -shared -x c++ /opt/selftest/probe.c -o /tmp/libprobe_cxx.so; \
    /tmp/dlopen_probe /tmp/libprobe_cxx.so 42; \
    rm -f /tmp/libprobe.so /tmp/libprobe_cxx.so /tmp/dlopen_probe

# ---------------------------------------------------------------------------
# Self-check: a real CUDA build through the relay, for the target architecture, with the
# link line the real binaries use. No GPU is needed to compile; the test fails if nvcc
# cannot reach cicc/ptxas/fatbinary, or if cuBLAS/cuBLASLt are not linkable.
# ---------------------------------------------------------------------------
RUN set -eux; \
    cd /tmp; \
    $CUDA_HOME/bin/nvcc -O1 -std=c++17 -arch=sm_70 --threads 0 \
        -c /opt/selftest/kernel.cu -o /tmp/kernel.o; \
    $CUDA_HOME/bin/nvcc -arch=sm_70 /tmp/kernel.o -lcublas -lcublasLt -ldl \
        -o /tmp/kernel.bin; \
    $CUDA_HOME/bin/cuobjdump -sass /tmp/kernel.bin > /tmp/kernel.sass; \
    grep -m1 'probe_kernel' /tmp/kernel.sass; \
    echo "cuobjdump: $(grep -c probe_kernel /tmp/kernel.sass) mention(s) of probe_kernel"; \
    rm -f /tmp/kernel.o /tmp/kernel.bin /tmp/kernel.sass

# ---------------------------------------------------------------------------
# Self-check: the *pair*, not the two versions. nvcc is not one compiler — it runs the
# installed GCC over the host code and its own front end over the device code — so the two
# have to agree, and choosing the newest of each does not work. Both directions are real:
#
#   * a GCC newer than the toolkit breaks the compile inside a header nobody wrote:
#     CUDA 12.4 with GCC 12.4 dies in GCC's own avx512bf16vlintrin.h on builtins the CUDA
#     front end does not know;
#   * a GCC older than the sources need breaks them: CUDA 12.4 with GCC 9 parses that
#     header fine and then has no std::to_chars for floating point (GCC 11 brought it).
#
# The rule that follows from the first: the GCC must predate the toolkit's release, because
# nvcc only knows the builtins of the GCC releases that existed when it was built. The
# distribution's gcc-12 here is 12.3.0 (2023-05), older than this toolkit (2024-02) and
# inside NVIDIA's support window; and 12.x keeps the same major version as the toolchains
# these ports are otherwise built with, which matters when comparing results.
#
# selftest/compat.cu compiles both halves plus the glibc interfaces in one unit, and then
# runs. That is the assertion — a version table is not.
# ---------------------------------------------------------------------------
RUN set -eux; \
    $CUDA_HOME/bin/nvcc -O2 -std=c++17 -arch=sm_70 /opt/selftest/compat.cu -o /tmp/compat.bin; \
    /tmp/compat.bin; \
    rm -f /tmp/compat.bin

# The image's own shell is the one a build gets, so a hang caused by a shell feature that
# does not exist here is not possible: it is bash 5.1 by construction.
WORKDIR /work
CMD ["bash", "-lc", "bash --version | head -1; nvcc --version | tail -1"]
