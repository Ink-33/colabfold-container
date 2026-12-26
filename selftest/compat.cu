// The toolchain *pairing* test: one translation unit that needs both halves to work.
//
// nvcc is not one compiler — it preprocesses and compiles the host code with the installed
// GCC, and hands the device code to its own front end. The two must agree about the GCC
// headers, and that agreement is version-dependent in both directions:
//
//   * <immintrin.h> is where a too-new GCC breaks a too-old nvcc: the header declares
//     builtins (the AMX and AVX-512 ones, for example) that the CUDA front end does not
//     know, and the compile fails on them rather than on anything the user wrote.
//   * std::to_chars for floating point is where a too-old GCC breaks the program: it
//     arrived in GCC 11, so pairing nvcc with anything older fails here instead.
//
// Choosing "the newest of each" therefore does not work, and a version table does not
// prove the pair is usable. Compiling this file does.
//
// The C library half is checked in the same unit: copy_file_range arrived in glibc 2.27,
// so a rootfs libc older than that fails to link, and a binary built against a newer libc
// than it runs on fails to load. Both are exactly the ways a toolchain silently drifts.
#include <immintrin.h>
#include <charconv>
#include <cstdio>
#include <unistd.h>
#include <gnu/libc-version.h>

__global__ void compat_kernel(float *out) { out[0] = 0.0f; }

int main() {
  char buf[64];
  float v = 1.5f;
  std::to_chars_result r = std::to_chars(buf, buf + sizeof buf, v);
  if (r.ec != std::errc()) {
    std::printf("FAIL: std::to_chars(float) not usable in this pairing\n");
    return 1;
  }
  std::printf("to_chars(float, 1.5)      -> %.*s\n", int(r.ptr - buf), buf);

#ifdef __SSE__
  // Failing here means <immintrin.h> did not survive nvcc's front end.
  __m128 z = _mm_setzero_ps();
  float lane[4];
  _mm_storeu_ps(lane, z);
  std::printf("immintrin.h               -> usable (_mm_setzero_ps -> %g %g %g %g)\n",
              lane[0], lane[1], lane[2], lane[3]);
#else
  std::printf("immintrin.h               -> included, no SSE path on this target\n");
#endif

  // Address-taken through a volatile so the reference survives optimisation: the point is
  // that the symbol exists at link time and resolves at load time.
  static void *volatile cfr = (void *)&copy_file_range;
  if (!cfr) {
    std::printf("FAIL: copy_file_range missing (needs glibc 2.27 or newer)\n");
    return 1;
  }
  std::printf("copy_file_range           -> present (glibc 2.27 interface)\n");
  std::printf("glibc                     -> %s\n", gnu_get_libc_version());
  return 0;
}
