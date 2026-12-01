#include <stdio.h>
#include <semaphore.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <string.h>
#include <unistd.h>
#include <errno.h>
int main(int argc, char **argv) {
  const char *n = "/jp.co.yamaha.ur44.shmutx"; int unl = argc > 1 && !strcmp(argv[1], "unlink");
  sem_t *s = sem_open(n, 0);
  if (s == SEM_FAILED) printf("sem %s: not present (%s)\n", n, strerror(errno));
  else { int r = sem_trywait(s); printf("sem %s: exists, trywait=%s\n", n, r == 0 ? "acquired (was free)" : "BUSY (held/stale)"); if (r == 0) sem_post(s); sem_close(s); }
  const char *c[] = { "/jp.co.yamaha.ur44.shmutx", "/jp.co.yamaha.ur44.shm", "/jp.co.yamaha.ur44", "/jp.co.yamaha.ur44.shmem", "/jp.co.yamaha.ur44.sh" };
  for (int i = 0; i < 5; i++) { int fd = shm_open(c[i], O_RDONLY, 0); if (fd >= 0) { struct stat st; fstat(fd, &st); printf("shm %s: exists size=%lld\n", c[i], (long long)st.st_size); close(fd); if (unl) printf("  shm_unlink -> %d\n", shm_unlink(c[i])); } }
  if (unl) printf("sem_unlink -> %d\n", sem_unlink(n));
  return 0;
}
