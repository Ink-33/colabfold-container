# Measurement discipline

A number is only worth something if the next person can answer three questions about it:
**which tree, which binary, which toolchain**. Everything below exists to make those
three answerable from what was written to disk, not from memory or from a chat log.

This file is a rule book, not a report. It argues nothing about results.

---

## 1. The four identities

Every measurement directory records these four. If one is missing, the number is a
rumour.

### 1.1 Tree

The content being built. Two acceptable forms, and it matters which one you used:

* **A commit SHA**, when the checkout has `.git`. This is the cheap case.
* **A content digest**, when it does not — a source tarball, or an exported archive. Compute
  it over the sources in a fixed order, and *record the command next to the number*, because
  the same tree digested two ways is two different numbers:

  ```sh
  find . -type f ! -path './.*' -print0 \
    | sort -z \
    | xargs -0 sha256sum \
    | sha256sum
  ```

Do not compare a working copy against an archive by file digest. Archiving normalises line
endings (a `git archive` tree is LF while a checkout on a system with autocrlf is CRLF), so
the same source file has two different digests and identical content. Compare **archive
against archive**, or normalise line endings on both sides before hashing.

### 1.2 Binary

The executable that produced the numbers.

* **Its digest** (`sha256sum cf-af2`), recorded verbatim.
* **Its build stamp, verbatim** — `<port>.arch` (e.g. `cf-af2.arch`). The stamp is the
  binary's own account of how it was compiled: target architecture, the parallel-split
  setting, the rpath, the CUPTI include, every `--define`, and a hash of the sources that
  went in. It answers "which compile line", which a digest cannot.

Two rules about the stamp that are easy to get wrong:

1. **The stamp covers the sources, not the build script.** It is written by the script and
   therefore cannot hash it. Editing `build.sh` and rebuilding will match the old stamp and
   **silently skip the build**, leaving the previous binary in place with a stamp that looks
   right. So: `rm -f cf-<port>.arch` before any build you intend to measure, and record the
   digest of `build.sh` itself alongside.
2. **A matching stamp says "these sources", not "this binary came from them."** A binary
   compiled by hand, or restored from a backup, matches the stamp too. After any build that
   did not go through the script, delete the stamp.

### 1.3 Toolchain

For anything built or run through the container, record:

* the image digest (`docker image inspect` / the artifact's `.sha256`), and
* the three version lines, pasted as they print:

  ```
  bash --version | head -1
  nvcc --version | tail -2
  g++ --version | head -1
  ```

This is what makes "pinned" a checkable claim instead of an adjective. It also localises a
disagreement: if two builds of one tree differ, the toolchain block is the first thing to
compare, because everything in it is supposed to be identical.

### 1.4 Inputs

Fixtures and weights, by path **and** digest. One specific warning: the ports materialise a
decompressed image next to the weights (`<blob>.raw/`) on first use, so a shared weights
directory is not read-only in practice. Give each measurement job its **own copy** of the
weights tree, and record which copy the numbers came from. Otherwise "same weights" is an
assumption, and a later reader cannot check it.

---

## 2. A binary digest is an identity, not a reproducibility proof

Two consecutive builds of one tree, same command, same directory, same machine, are not
necessarily the same file: a few bytes inside the embedded fatbin region can differ, out of
a binary of tens of megabytes. Therefore:

* A **digest mismatch** between two builds does **not** prove the sources moved.
* A **digest match** does **not** prove the toolchain or the flags were the same.
* Use the **stamp** to say what went in, the **toolchain block** to say what compiled it, and
  the digest to say *which file* produced the numbers.

What a digest *is* good for: proving that two **different** builds produced the **same**
output where that is expected — e.g. the same tree built by two toolchains, or two arms of
an experiment that must be output-neutral. There, a match is strong evidence and is worth
recording; a mismatch is a finding, not a nuisance.

## 3. Comparisons: what makes a difference a measurement

* **Interleave, in one job, on one node.** A delta taken across jobs measures the session,
  not the change. Same-node, interleaved, paired: that is the only shape that cancels drift.
* **Report the spread with the median.** The width of a paired delta is the half-range of its
  own per-round values — not the spread of the arms taken separately. A median quoted without
  its width invites a conclusion the data does not support.
* **Drop the first repetition from the median, but print it.** It carries cold-start state.
* **Canary first.** Run a fixed binary before measuring, with a known reference time and a
  tolerance; if the node is loaded or the canary is outside tolerance, stop — do not measure,
  and do not "note it and continue". Shared machines have co-tenant load that no scheduler
  accounting shows, so the canary is the only evidence that the box is quiet.
* **A number past the hardware's peak is a broken measurement, never a discovery.** If a
  variant reports time the silicon cannot do, the code path did not run; find out which.
* **Say what the number is not.** Single-arm figures, cross-job differences, and unpaired
  timings are all legitimate — as long as the label says so.

## 4. Verdicts

Write the criterion **before** the measurement, in the same file, with the number it will be
compared against. Then a verdict is `PASS` / `FAIL` / `IN` / `OUT`, with the width it was
judged at.

If a prediction misses, name it as a miss. An explanation written after the fact is a
hypothesis, and belongs in the notes — not in the result.

## 5. Template

One file per measurement batch, next to the artifacts:

```
PROVENANCE
  tree            <sha or content digest>   (<how it was computed>)
  build.sh        <sha256>
  toolchain       image <digest>, bash <line>, nvcc <line>, g++ <line>
  weights         <path>  <digest>   (own copy: yes)
  fixtures        <path>  <digest> ...

BUILDS
  <arm>  cmd: <full command line>
         stamp: <verbatim .arch contents>
         binary: <sha256>  <bytes>
  ...

RUNS
  <arm>  cmd: <full command line>
         output: <file>  <sha256>
         timing: <unit, how obtained: e.g. profiler-reported kernel time>
  ...

RESULT
  criterion: <written before the run>
  measured:  <median> ± <half-range over N rounds, rep 1 excluded>
  verdict:   PASS | FAIL | IN | OUT
```

A reader with this file and the artifacts should be able to reconstruct the build, re-run
the fold, and get the same structure — or explain precisely why not.

---

## Delivery state: what a sandbox carries with it

The pinned building environment is an image published by this repository's CI, unpacked
into a plain directory at the site that uses it. Everything below is what makes a number
produced inside it attributable; a copy of this block belongs next to every deployed
sandbox.

| | |
|---|---|
| image archive | `colabfold-toolchain.tar.gz`, 4,231,829,264 bytes |
| artifact | `colabfold-toolchain`, id `17917536326` |
| archive sha256 | `50a07edaf5f87313b7986811f3bf12fab79975dbbe7d2f194240b7c867281f37` |
| artifact expiry | 2027-03-26 — after that, rebuild from the commit in the run summary |
| unpacked rootfs | 7.6 GB |
| toolchain | bash 5.1.16, nvcc 12.4 (V12.4.131), gcc/g++ 12.3.0, glibc 2.35 |

What was proven before it was declared usable, and how:

* **Toolchain self-check, 8/8**, run *inside* the unpacked rootfs: pinned versions;
  `<immintrin.h>` + `std::to_chars(float)` + `copy_file_range` + the glibc version,
  compiled and run; `cc1plus` resolving from the pinned gcc tree with `__GNUC__ 12`;
  rootfs utilities *not* reachable from the relay's `PATH`; relay compile + `dlopen`; an
  `sm_70` CUDA build with the ports' link line; CUPTI header and library.
* **`--profile` works inside the sandbox**: `CUPTI: header included, library loaded,
  version 22`, and a sandbox-built binary prints the kernel table
  (`GPU kernel time 286.5 ms over a 299.9 ms span (96% busy)`).
* **Output parity**: the host-built and the sandbox-built `cf-af2` produce byte-identical
  results on both fixtures — A `62b573543db1e0297f9aaabece430e4b`,
  B `59453fe5c4d570bdf81f5be622645c1e`. `cf-af2` itself is **not** byte-reproducible
  (different binary, different SASS line count); the criterion is the output, never the
  binary.
* **Timing comparability**: same tree, same fixture, same node, interleaved, two rounds —
  GPU kernel time differs by **+0.0% / −0.0%**, the top kernel by **0.0%**, inside the
  canary's own ±5%. Elapsed time differed by +20% in round 1 (cold start) and −0.8% in
  round 2, which is why the quantity quoted is the profiled kernel time, not elapsed time.

**Usage boundary.** A pinned environment is one ruler. Work that starts from here on runs
in the sandbox; work already in flight finishes in the environment it was measured in.
Switching a series midway replaces the ruler, and every number collected before the switch
then needs a footnote — so the switch happens between series, never inside one.
