#include <stdio.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <string.h>
#include <unistd.h>
int main(int argc, char **argv) {
  const char *n = "/jp.co.yamaha.ur44.pid_sh"; int fd = shm_open(n, O_RDONLY, 0);
  if (fd < 0) { printf("shm not present\n"); return 0; }
  struct stat st; fstat(fd, &st); printf("size=%lld\n", (long long)st.st_size);
  size_t len = st.st_size > 64 ? 64 : st.st_size; unsigned char *p = mmap(0, st.st_size, PROT_READ, MAP_SHARED, fd, 0);
  if (p != MAP_FAILED) { for (size_t i = 0; i < len; i++) printf("%02x", p[i]); printf("\nas int32: %d\n", *(int *)p); }
  if (argc > 1 && !strcmp(argv[1], "unlink")) printf("shm_unlink -> %d\n", shm_unlink(n));
  return 0;
}
