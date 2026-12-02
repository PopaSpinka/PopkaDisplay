// Пробник: теряет ли монитор записи яркости по DDC/CI (docs/VIDEO.md, «Переходы — прогон»). Ход from → to по одной
// единице раз в шаг_мс (перед ним — чтение питания D6, если d6), после — прочитать, на чём встал; 3 раза туда-обратно.
//   gcc -O2 -o ddc_seq ddc_seq.c && sudo ./ddc_seq /dev/i2c-13 шаг_мс from to [d6]
#include <fcntl.h>
#include <linux/i2c-dev.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <time.h>
#include <unistd.h>
static void ms(int n) { struct timespec t = {n / 1000, (n % 1000) * 1000000L}; nanosleep(&t, 0); }
static double now() { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1e3 + t.tv_nsec / 1e6; }
static int send(int fd, const unsigned char* d, int n) {
  unsigned char b[40]; b[0] = 0x51; b[1] = 0x80 | n; unsigned char x = 0x6E ^ b[0] ^ b[1];
  for (int i = 0; i < n; i++) { b[2 + i] = d[i]; x ^= d[i]; } b[2 + n] = x;
  return write(fd, b, 3 + n) == 3 + n ? 0 : -1;
}
static int get(int fd, int code, int* cur) {
  unsigned char q[2] = {0x01, (unsigned char)code}; if (send(fd, q, 2)) return -1; ms(50);
  unsigned char r[12]; if (read(fd, r, 12) != 12) return -2;
  if ((r[1] & 0x7f) < 8 || r[2] != 0x02 || r[4] != code || r[3]) return -3;
  *cur = r[8] << 8 | r[9]; return 0;
}
static int put(int fd, int v) { unsigned char s[4] = {0x03, 0x10, (unsigned char)(v >> 8), (unsigned char)v}; return send(fd, s, 4); }
static int readBack(int fd) { for (int i = 0; i < 8; i++) { int c; if (!get(fd, 0x10, &c)) return c; ms(100); } return -1; }
int main(int argc, char** argv) {
  int fd = open(argv[1], O_RDWR); if (fd < 0 || ioctl(fd, I2C_SLAVE, 0x37) < 0) { perror("open"); return 1; }
  int step = atoi(argv[2]), a = atoi(argv[3]), b = atoi(argv[4]); int d6 = argc > 5;
  for (int k = 0; k < 6; k++) {
    int from = k % 2 ? b : a, to = k % 2 ? a : b;
    if (d6) { int st; get(fd, 0xD6, &st); ms(50); }
    double t0 = now(); int fails = 0;
    for (int v = from; ; v += to > from ? 1 : -1) { if (put(fd, v)) fails++; if (v == to) break; ms(step); }
    double t1 = now();
    ms(50);
    double t2 = now(); int got = readBack(fd);
    printf("шаг %d мс: %d → %d за %.0f мс (ошибок записи %d) — монитор отвечает %d (через %.0f мс)\n", step, from, to, t1 - t0, fails, got, now() - t2);
    ms(300);
  }
  return 0;
}
