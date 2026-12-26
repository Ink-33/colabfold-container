/* Compiled and linked by the self-test with the same flags the real build uses
 * (-arch=sm_70, -std=c++17, -O1), and linked against cuBLAS/cuBLASLt like the real
 * binaries, so the test fails if any of the pieces nvcc forks are unreachable:
 * gcc from PATH, and cicc/ptxas/nvlink/fatbinary from next to nvcc itself.
 *
 * Nothing here is launched: building for sm_70 needs no Volta card. `main` is present
 * only because the self-test links an executable, exactly as build.sh does.
 */
__global__ void probe_kernel(float *out) {
  out[threadIdx.x] = threadIdx.x * 0.5f;
}

int main(void) {
  return 0;
}
