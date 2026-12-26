/* Load a .so at run time and call it, so the self-test proves the compiled artifact is
 * a real shared object for *this* rootfs's libc, not merely that the compiler exited 0.
 *
 * Built and run through the relay, so it also proves that a process started by the
 * rootfs loader can still dlopen (i.e. the loader found the library at all).
 */
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>

int main(int argc, char **argv) {
  int (*fn)(void);
  void *h;
  int want, got;

  if (argc != 3) {
    fprintf(stderr, "usage: %s <lib.so> <expected-value>\n", argv[0]);
    return 2;
  }
  want = atoi(argv[2]);

  h = dlopen(argv[1], RTLD_NOW);
  if (!h) {
    fprintf(stderr, "dlopen(%s) failed: %s\n", argv[1], dlerror());
    return 1;
  }
  *(void **)(&fn) = dlsym(h, "probe_value");
  if (!fn) {
    fprintf(stderr, "dlsym(probe_value) failed: %s\n", dlerror());
    return 1;
  }
  got = fn();
  printf("compile+dlopen OK: probe_value() = %d (expected %d)\n", got, want);
  return got == want ? 0 : 1;
}
