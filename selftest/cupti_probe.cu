/* The other half of "is this toolchain usable": can a binary that wants to profile be
 * built and can it load CUPTI at run time?
 *
 * colabfold-cuda's build script finds CUPTI by testing <toolkit>/extras/CUPTI/include/
 * cupti.h — the layout the runfile installer produces. Current OCI packages put CUPTI
 * under targets/<arch>/{include,lib} and leave extras/CUPTI with samples only, so the
 * probe fails and profiling is compiled out without a word: the binary still runs, it
 * just has no --profile. That is the one loss nobody notices until the timings cannot be
 * attributed.
 *
 * So: #include <cupti.h> (the header the probe looks for), then dlopen the library and
 * ask it for its version (the runtime the profiler needs). No GPU required for either.
 */
#include <cupti.h>
#include <dlfcn.h>
#include <cstdio>

int main() {
  void *lib = dlopen("libcupti.so.12", RTLD_NOW);
  if (!lib) lib = dlopen("libcupti.so", RTLD_NOW);
  if (!lib) {
    std::printf("FAIL: libcupti not loadable: %s\n", dlerror());
    return 1;
  }

  typedef CUptiResult (*get_version_t)(uint32_t *);
  get_version_t get_version = (get_version_t)dlsym(lib, "cuptiGetVersion");
  if (!get_version) {
    std::printf("FAIL: cuptiGetVersion not found in the library\n");
    return 1;
  }
  uint32_t version = 0;
  CUptiResult rc = get_version(&version);
  if (rc != CUPTI_SUCCESS) {
    std::printf("FAIL: cuptiGetVersion returned %d\n", (int)rc);
    return 1;
  }
  std::printf("CUPTI: header included, library loaded, version %u\n", version);
  return 0;
}
