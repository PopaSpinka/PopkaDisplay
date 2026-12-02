// Пробник DDC/CI: читает и (по желанию) ставит настройку монитора по проводу DDC в HDMI — стандарт VESA DDC/CI,
// адрес монитора 0x37, код 0x10 — яркость, 0x12 — контраст. Нужен модуль i2c-dev.
//   ddc_probe /dev/i2c-13 [код] [новое значение]
#include <fcntl.h>
#include <linux/i2c-dev.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/ioctl.h>
#include <time.h>
#include <unistd.h>

static void ms(int n) { struct timespec t = {0, n * 1000000L}; nanosleep(&t, 0); }

// Сообщение монитору: адрес источника 0x51, длина | 0x80, данные, сумма XOR (с адресом приёмника 0x6E)
static int send(int fd, const unsigned char* d, int n) {
  unsigned char b[40];
  b[0] = 0x51; b[1] = 0x80 | n;
  unsigned char x = 0x6E ^ b[0] ^ b[1];
  for (int i = 0; i < n; i++) { b[2 + i] = d[i]; x ^= d[i]; }
  b[2 + n] = x;
  return write(fd, b, 3 + n) == 3 + n ? 0 : -1;
}

static int get(int fd, int code, int* cur, int* max) {
  unsigned char q[2] = {0x01, (unsigned char)code};
  if (send(fd, q, 2)) return -1;
  ms(50);
  unsigned char r[12];
  if (read(fd, r, 12) != 12) return -2;
  // 6E 88 02 результат код тип максимум(2) текущее(2) сумма
  if ((r[1] & 0x7f) < 8 || r[2] != 0x02 || r[4] != code) { fprintf(stderr, "ответ:"); for (int i = 0; i < 12; i++) fprintf(stderr, " %02x", r[i]); fprintf(stderr, "\n"); return -3; }
  if (r[3] != 0) return -4;   // код не поддерживается
  *max = r[6] << 8 | r[7]; *cur = r[8] << 8 | r[9];
  return 0;
}

int main(int argc, char** argv) {
  const char* dev = argc > 1 ? argv[1] : "/dev/i2c-13";
  int code = argc > 2 ? (int)strtol(argv[2], 0, 0) : 0x10;
  int fd = open(dev, O_RDWR);
  if (fd < 0 || ioctl(fd, I2C_SLAVE, 0x37) < 0) { perror(dev); return 1; }
  int cur = 0, max = 0;
  struct timespec a, b; clock_gettime(CLOCK_MONOTONIC, &a);
  int r = get(fd, code, &cur, &max);
  clock_gettime(CLOCK_MONOTONIC, &b);
  if (r) { printf("код %#x: не прочитать (%d)\n", code, r); return 1; }
  printf("код %#x: %d из %d (запрос %.0f мс)\n", code, cur, max, (b.tv_sec - a.tv_sec) * 1e3 + (b.tv_nsec - a.tv_nsec) / 1e6);
  if (argc > 3) {
    int v = atoi(argv[3]);
    unsigned char s[4] = {0x03, (unsigned char)code, (unsigned char)(v >> 8), (unsigned char)v};
    if (send(fd, s, 4)) { perror("запись"); return 1; }
    ms(100);
    if (!get(fd, code, &cur, &max)) printf("поставлено: %d из %d\n", cur, max);
  }
  return 0;
}
