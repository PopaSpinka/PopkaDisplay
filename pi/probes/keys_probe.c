// Пробник: клавиатура «понарошку» у Малинки (uinput) — нажимать клавиши для проверок без рук (docs/VIDEO.md,
// «Клавиши Малинки»). popka-rx подхватывает её, как настоящую (новые клавиатуры — раз в 2 с), и шлёт нажатия Mac.
//   gcc -O2 -o keys_probe keys_probe.c && sudo ./keys_probe space 3 right 2 esc
//   имена: space esc left right up down enter f1 f2, bdown bup (яркость − и + — так F1 и F2 Magic Keyboard без Fn), lock
//   (замочек),
//   буквы a…z; число — пауза, секунды (перед первой — 3 с: подхватить)
#include <fcntl.h>
#include <linux/uinput.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <time.h>
#include <unistd.h>

static void emit(int fd, int type, int code, int value) {
  struct input_event e;
  memset(&e, 0, sizeof e);
  e.type = (unsigned short)type;
  e.code = (unsigned short)code;
  e.value = value;
  if (write(fd, &e, sizeof e) != (ssize_t)sizeof e) perror("write");
}

static void pause_s(double s) {
  struct timespec t = {(time_t)s, (long)((s - (double)(time_t)s) * 1e9)};
  nanosleep(&t, NULL);
}

static int code_of(const char* n) {
  static const struct { const char* name; int code; } names[] = {
    {"space", KEY_SPACE}, {"esc", KEY_ESC}, {"left", KEY_LEFT}, {"right", KEY_RIGHT}, {"up", KEY_UP},
    {"down", KEY_DOWN}, {"enter", KEY_ENTER}, {"f1", KEY_F1}, {"f2", KEY_F2},
    {"bdown", KEY_BRIGHTNESSDOWN}, {"bup", KEY_BRIGHTNESSUP}, {"lock", KEY_SCREENLOCK},
  };
  for (size_t i = 0; i < sizeof names / sizeof names[0]; i++) if (!strcmp(n, names[i].name)) return names[i].code;
  static const int letters[26] = {KEY_A, KEY_B, KEY_C, KEY_D, KEY_E, KEY_F, KEY_G, KEY_H, KEY_I, KEY_J, KEY_K, KEY_L, KEY_M,
                                  KEY_N, KEY_O, KEY_P, KEY_Q, KEY_R, KEY_S, KEY_T, KEY_U, KEY_V, KEY_W, KEY_X, KEY_Y, KEY_Z};
  if (strlen(n) == 1 && n[0] >= 'a' && n[0] <= 'z') return letters[n[0] - 'a'];
  return -1;
}

int main(int argc, char** argv) {
  if (argc < 2) { fprintf(stderr, "keys_probe клавиша|секунды …\n"); return 1; }
  int fd = open("/dev/uinput", O_WRONLY | O_NONBLOCK);
  if (fd < 0) { perror("/dev/uinput (нужен sudo)"); return 1; }
  ioctl(fd, UI_SET_EVBIT, EV_KEY);
  ioctl(fd, UI_SET_EVBIT, EV_SYN);
  for (int k = 1; k < 256; k++) ioctl(fd, UI_SET_KEYBIT, k);   // полная клавиатура: popka-rx берёт с A, Z и пробелом
  struct uinput_setup us;
  memset(&us, 0, sizeof us);
  us.id.bustype = BUS_VIRTUAL;
  us.id.vendor = 0x1209;
  us.id.product = 0x0001;
  snprintf(us.name, UINPUT_MAX_NAME_SIZE, "PopkaDisplay keys_probe");
  if (ioctl(fd, UI_DEV_SETUP, &us) < 0 || ioctl(fd, UI_DEV_CREATE) < 0) { perror("uinput"); return 1; }
  pause_s(3);   // popka-rx ищет новые клавиатуры раз в 2 с
  for (int i = 1; i < argc; i++) {
    char* end;
    double s = strtod(argv[i], &end);
    if (*end == 0 && end != argv[i]) { pause_s(s); continue; }
    int c = code_of(argv[i]);
    if (c < 0) { fprintf(stderr, "не знаю клавишу «%s»\n", argv[i]); continue; }
    emit(fd, EV_KEY, c, 1); emit(fd, EV_SYN, SYN_REPORT, 0);
    pause_s(0.08);
    emit(fd, EV_KEY, c, 0); emit(fd, EV_SYN, SYN_REPORT, 0);
    printf("%s\n", argv[i]);
    fflush(stdout);
    pause_s(0.3);
  }
  pause_s(0.5);
  ioctl(fd, UI_DEV_DESTROY);
  close(fd);
  return 0;
}
