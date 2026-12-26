/* A shared object the toolchain must be able to build and a process must be able to
 * load. Kept trivial on purpose: the point is the *route* (driver -> cc1 -> as -> ld,
 * then loader -> libc), not the code. */
int probe_value(void) { return 42; }
