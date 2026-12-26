/* A shared object the toolchain must be able to build and a process must be able to load.
 * Kept trivial on purpose: the point is the *route* (driver -> cc1 -> as -> ld, then
 * loader -> libc), not the code.
 *
 * extern "C" matters here: the self-test compiles this file with both the C and the C++
 * driver, and a C++ symbol would be mangled and unreachable by dlsym("probe_value").
 */
#ifdef __cplusplus
extern "C" {
#endif

int probe_value(void) { return 42; }

#ifdef __cplusplus
}
#endif
