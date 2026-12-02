// Пробник плавности яркости по DDC/CI (docs/PI.md, «Яркость»): яркость от from к to за ms миллисекунд, запись раз в
// step мс, путь — «gamma» (в корнях 2,2, как Ddc::glide) или «lin» (ровно по значениям), начало и конец мягкие
// (половина косинуса); в конце — конечное значение дописывается ещё дважды (монитор теряет записи). Глаз — судья: какой
// путь монитор показывает ровнее.
//   ddc_ramp /dev/i2c-13 from to ms step gamma|lin
#include <fcntl.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <linux/i2c-dev.h>
#include <sys/ioctl.h>

static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec / 1e9; }

static int put(int fd, int v) {
  unsigned char b[7] = {0x51, 0x84, 0x03, 0x10, (unsigned char)(v >> 8), (unsigned char)v, 0};
  unsigned char x = 0x6E;
  for (int i = 0; i < 6; i++) x ^= b[i];
  b[6] = x;
  return write(fd, b, 7) == 7;
}

int main(int argc, char** argv) {
  if (argc < 7) { fprintf(stderr, "ddc_ramp /dev/i2c-13 from to ms step gamma|lin\n"); return 1; }
  int fd = open(argv[1], O_RDWR);
  if (fd < 0 || ioctl(fd, I2C_SLAVE, 0x37) < 0) { perror("i2c"); return 1; }
  int from = atoi(argv[2]), to = atoi(argv[3]), ms = atoi(argv[4]), step = atoi(argv[5]);
  int gamma = strcmp(argv[6], "gamma") == 0;
  double a = gamma ? pow(from / 100.0, 1 / 2.2) : from, b = gamma ? pow(to / 100.0, 1 / 2.2) : to;
  int steps = ms / step > 0 ? ms / step : 1, v = from, writes = 0, big = 0;
  double t0 = now();
  for (int i = 1; i <= steps; i++) {
    double due = t0 + i * step / 1000.0, w = due - now();
    if (w > 0) { struct timespec t = {(time_t)w, (long)((w - (time_t)w) * 1e9)}; nanosleep(&t, 0); }
    double e = (1 - cos(M_PI * i / steps)) / 2, p = a + (b - a) * e;
    int n = (int)lround(gamma ? pow(p, 2.2) * 100 : p);
    if (n != v) { if (abs(n - v) > 1) big++; put(fd, n); v = n; writes++; }
  }
  // как Ddc::settle: монитор теряет записи (пробник ddc_seq) — конец дописать ещё раз
  struct timespec pause = {0, 60000000L};
  nanosleep(&pause, 0); put(fd, to); nanosleep(&pause, 0); put(fd, to);
  printf("%s %d → %d за %d мс, запись раз в %d мс: %d записей, шагов больше 1: %d\n", argv[6], from, to, ms, step, writes, big);
  return 0;
}
