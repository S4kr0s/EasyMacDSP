#include <stdio.h>
#include <semaphore.h>
#include <sys/mman.h>
#include <string.h>
#include <errno.h>
int main(void) {
  const char *n[] = { "/jp.co.yamaha.ur44.shmutx", "jp.co.yamaha.ur44.event", "jp.co.yamaha.ur44.async", "jp.co.yamaha.ur44.asyncevt" };
  for (int i = 0; i < 4; i++) {
    sem_t *s = sem_open(n[i], 0); int cnt = -1;
    if (s != SEM_FAILED) { cnt = 0; while (cnt < 1000 && sem_trywait(s) == 0) cnt++; for (int k = 0; k < cnt; k++) sem_post(s); sem_close(s); }
    int r = sem_unlink(n[i]);
    printf("%-28s pending_count=%d unlink=%d %s\n", n[i], cnt, r, r ? strerror(errno) : "");
  }
  printf("shm_unlink pid_sh=%d\n", shm_unlink("/jp.co.yamaha.ur44.pid_sh"));
  return 0;
}
