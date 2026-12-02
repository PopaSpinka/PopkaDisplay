// Пробник сети Mac → Pi по UDP: «кадры» нужного размера, нарезанные на пакеты, с ровным темпом или пачкой.
// Один исходник для обеих сторон.
//   Pi:  netprobe serve [порт]
//   Mac: netprobe send ХОСТ [порт] [sec=20] [fps=74.964] [size=30] [key=300] [rate=400|burst] [csv=файл]
//        size — КБ обычного кадра, key — КБ «тяжёлого» кадра раз в секунду (0 — нет), rate — темп отправки, Мбит/с.
// Задержка — в одну сторону: часы сверяются пингами (Mac ↔ Pi, 100 в секунду, берётся пинг с наименьшим кругом
// в окне ±1 с — как NTP). Pi сообщает о каждом кадре: сколько пакетов пришло, когда первый и последний.
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <math.h>
#include <netdb.h>
#include <poll.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

enum { DATA = 1, PING = 2, PONG = 3, REPORT = 4 };
enum { PAYLOAD = 1200, MAXF = 1 << 16 };
#define MAGIC 0x504E4B50u  // "PKNP"

#pragma pack(push, 1)
typedef struct { uint32_t magic; uint8_t type, pad; uint16_t idx, cnt, session; uint32_t frame; uint64_t t; } Hdr;  // session — свой у каждого прогона
typedef struct { Hdr h; uint64_t t2, t3; } Pong;
typedef struct { Hdr h; uint32_t got, cnt; uint64_t first, last; } Report;
#pragma pack(pop)

static uint64_t now_ns(void) {
#ifdef __APPLE__
  return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
#else
  struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts); return (uint64_t)ts.tv_sec * 1000000000ull + ts.tv_nsec;
#endif
}
static void sleep_until(uint64_t t) {
  for (;;) {
    uint64_t n = now_ns(); if (n >= t) return;
    if (t - n > 300000) { struct timespec ts = {0, (long)(t - n - 200000)}; nanosleep(&ts, 0); }
  }
}

// ---------------------------------------------------------------- Pi
typedef struct { uint32_t frame, got, cnt, reported, session; uint64_t first, last; struct sockaddr_storage from; socklen_t fl; } Slot;
static Slot slots[1024];

static void report(int s, Slot *f) {
  Report r = {{MAGIC, REPORT, 0, 0, 0, 0, f->frame, 0}, f->got, f->cnt, f->first, f->last};
  sendto(s, &r, sizeof r, 0, (struct sockaddr *)&f->from, f->fl);
  f->reported = 1;
}

static int serve(int port) {
  int s = socket(AF_INET6, SOCK_DGRAM, 0), z = 0, big = 16 << 20;
  setsockopt(s, IPPROTO_IPV6, IPV6_V6ONLY, &z, sizeof z);
  setsockopt(s, SOL_SOCKET, SO_RCVBUF, &big, sizeof big);
  struct sockaddr_in6 a = {.sin6_family = AF_INET6, .sin6_port = htons(port), .sin6_addr = in6addr_any};
  if (bind(s, (struct sockaddr *)&a, sizeof a)) { perror("bind"); return 1; }
  fprintf(stderr, "netprobe: жду на UDP %d\n", port);
  uint8_t buf[2048];
  for (;;) {
    struct pollfd p = {s, POLLIN, 0};
    poll(&p, 1, 5);
    uint64_t n = now_ns();
    for (int i = 0; i < 1024; i++)  // кадр не собрался за 200 мс — сообщить, сколько пришло
      if (slots[i].cnt && !slots[i].reported && n - slots[i].first > 200000000ull) report(s, &slots[i]);
    if (!(p.revents & POLLIN)) continue;
    struct sockaddr_storage from; socklen_t fl = sizeof from;
    ssize_t len = recvfrom(s, buf, sizeof buf, 0, (struct sockaddr *)&from, &fl);
    uint64_t t = now_ns();
    if (len < (ssize_t)sizeof(Hdr)) continue;
    Hdr *h = (Hdr *)buf;
    if (h->magic != MAGIC) continue;
    if (h->type == PING) {
      Pong r = {*h, t, 0}; r.h.type = PONG; r.t3 = now_ns();
      sendto(s, &r, sizeof r, 0, (struct sockaddr *)&from, fl);
    } else if (h->type == DATA) {
      Slot *f = &slots[h->frame % 1024];
      if (f->frame != h->frame || f->session != h->session || !f->cnt) { memset(f, 0, sizeof *f); f->frame = h->frame; f->session = h->session; f->cnt = h->cnt; f->first = t; f->from = from; f->fl = fl; }
      f->got++; f->last = t;
      if (f->got == f->cnt && !f->reported) report(s, f);
    }
  }
}

// ---------------------------------------------------------------- Mac
typedef struct { uint64_t t1, t2, t3, t4; } PingRec;
static PingRec pings[200000]; static int npings;
static struct { uint64_t send0, send1, first, last; uint32_t got, cnt, size; int rep; } fr[MAXF];
static volatile int stop;
static int sock;

static void *rx(void *arg) {
  (void)arg; uint8_t buf[256];
  while (!stop) {
    struct pollfd p = {sock, POLLIN, 0};
    if (poll(&p, 1, 50) <= 0) continue;
    ssize_t len = recv(sock, buf, sizeof buf, 0); uint64_t t4 = now_ns();
    Hdr *h = (Hdr *)buf;
    if (len < (ssize_t)sizeof(Hdr) || h->magic != MAGIC) continue;
    if (h->type == PONG && len >= (ssize_t)sizeof(Pong) && npings < 200000) {
      Pong *r = (Pong *)buf; pings[npings++] = (PingRec){h->t, r->t2, r->t3, t4};
    } else if (h->type == REPORT && len >= (ssize_t)sizeof(Report)) {
      Report *r = (Report *)buf; uint32_t f = h->frame % MAXF;
      fr[f].got = r->got; fr[f].first = r->first; fr[f].last = r->last; fr[f].rep = 1;
    }
  }
  return 0;
}

static int cmpd(const void *a, const void *b) { double x = *(double *)a, y = *(double *)b; return x < y ? -1 : x > y; }
static void stats(const char *name, double *v, int n) {
  if (!n) { printf("%-38s —\n", name); return; }
  qsort(v, n, sizeof *v, cmpd);
  printf("%-38s медиана %6.2f / 90%% %6.2f / 99%% %6.2f / макс %7.2f мс  (%d)\n", name, v[n / 2], v[(int)(n * 0.9)], v[(int)(n * 0.99)], v[n - 1], n);
}
// сдвиг часов Pi относительно Mac на момент t (нс Mac): пинг с наименьшим кругом в окне ±1 с
static double offset_at(uint64_t t) {
  double best = 1e18, off = 0;
  for (int i = 0; i < npings; i++) {
    PingRec *p = &pings[i];
    if (p->t1 + 1000000000ull < t || p->t1 > t + 1000000000ull) continue;
    double rtt = (double)(p->t4 - p->t1) - (double)(p->t3 - p->t2);
    if (rtt < best) { best = rtt; off = (((double)p->t2 - (double)p->t1) + ((double)p->t3 - (double)p->t4)) / 2; }
  }
  return off;
}

static int send_main(int argc, char **argv) {
  const char *host = argv[2]; int port = 47100; double sec = 20, fps = 74.964, size = 30, key = 300, rate = 400; const char *csv = 0;
  for (int i = 3; i < argc; i++) {
    if (!strncmp(argv[i], "sec=", 4)) sec = atof(argv[i] + 4);
    else if (!strncmp(argv[i], "fps=", 4)) fps = atof(argv[i] + 4);
    else if (!strncmp(argv[i], "size=", 5)) size = atof(argv[i] + 5);
    else if (!strncmp(argv[i], "key=", 4)) key = atof(argv[i] + 4);
    else if (!strcmp(argv[i], "rate=burst")) rate = 0;
    else if (!strncmp(argv[i], "rate=", 5)) rate = atof(argv[i] + 5);
    else if (!strncmp(argv[i], "csv=", 4)) csv = argv[i] + 4;
    else port = atoi(argv[i]);
  }
  struct addrinfo hints = {.ai_family = AF_INET, .ai_socktype = SOCK_DGRAM}, *ai;
  char ps[16]; snprintf(ps, sizeof ps, "%d", port);
  if (getaddrinfo(host, ps, &hints, &ai)) { fprintf(stderr, "не найти %s\n", host); return 1; }
  sock = socket(AF_INET, SOCK_DGRAM, 0);
  int big = 8 << 20; setsockopt(sock, SOL_SOCKET, SO_SNDBUF, &big, sizeof big);
  int tc = 0xB8; setsockopt(sock, IPPROTO_IP, IP_TOS, &tc, sizeof tc);  // DSCP EF — видео/голос для Wi-Fi (WMM)
  connect(sock, ai->ai_addr, ai->ai_addrlen);
  pthread_t th; pthread_create(&th, 0, rx, 0);

  uint8_t pkt[sizeof(Hdr) + PAYLOAD]; memset(pkt, 0xA5, sizeof pkt);
  Hdr *h = (Hdr *)pkt; h->magic = MAGIC; h->type = DATA; h->session = (uint16_t)(now_ns() >> 10);
  uint64_t period = (uint64_t)(1e9 / fps), t0 = now_ns() + 300000000ull, nextping = now_ns();
  int frames = (int)(sec * fps), keyevery = (int)llround(fps), enobufs = 0;
  // разгон часов: 50 пингов до начала
  for (int i = 0; i < 50; i++) { Hdr p = {MAGIC, PING, 0, 0, 0, 0, 0, now_ns()}; send(sock, &p, sizeof p, 0); usleep(4000); }
  for (int f = 0; f < frames && f < MAXF; f++) {
    uint64_t start = t0 + (uint64_t)f * period;
    while (now_ns() < start) {  // пинги между кадрами — 100 в секунду
      if (now_ns() >= nextping) { Hdr p = {MAGIC, PING, 0, 0, 0, 0, 0, now_ns()}; send(sock, &p, sizeof p, 0); nextping += 10000000ull; }
      sleep_until(start < nextping ? start : nextping);
    }
    double kb = (key > 0 && f % keyevery == keyevery / 2) ? key : size;
    uint32_t bytes = (uint32_t)(kb * 1024), cnt = (bytes + PAYLOAD - 1) / PAYLOAD;
    fr[f].size = bytes; fr[f].cnt = cnt; fr[f].send0 = now_ns();
    double ns_per_pkt = rate > 0 ? (sizeof pkt * 8.0) / (rate * 1e6) * 1e9 : 0;
    for (uint32_t i = 0; i < cnt; i++) {
      if (ns_per_pkt > 0) sleep_until(fr[f].send0 + (uint64_t)(i * ns_per_pkt));
      h->frame = f; h->idx = i; h->cnt = cnt; h->t = now_ns();
      while (send(sock, pkt, sizeof pkt, 0) < 0) { if (errno != ENOBUFS) { perror("send"); break; } enobufs++; usleep(100); }
    }
    fr[f].send1 = now_ns();
  }
  usleep(400000); stop = 1; pthread_join(th, 0);

  int n = frames < MAXF ? frames : MAXF, lostf = 0; long lostp = 0, allp = 0;
  double *dlast = calloc(n, sizeof(double)), *dfirst = calloc(n, sizeof(double)), *dkey = calloc(n, sizeof(double)), *sendt = calloc(n, sizeof(double));
  int nl = 0, nf = 0, nk = 0, ns = 0, late20 = 0, late50 = 0;
  FILE *out = csv ? fopen(csv, "w") : 0;
  if (out) fprintf(out, "frame,bytes,send_ms,first_ms,last_ms,got,cnt\n");
  for (int f = 0; f < n; f++) {
    allp += fr[f].cnt;
    sendt[ns++] = (fr[f].send1 - fr[f].send0) / 1e6;
    if (!fr[f].rep) { lostf++; lostp += fr[f].cnt; if (out) fprintf(out, "%d,%u,,,,0,%u\n", f, fr[f].size, fr[f].cnt); continue; }
    double off = offset_at(fr[f].send0);
    double first = ((double)fr[f].first - off - (double)fr[f].send0) / 1e6, last = ((double)fr[f].last - off - (double)fr[f].send0) / 1e6;
    if (fr[f].got < fr[f].cnt) { lostf++; lostp += fr[f].cnt - fr[f].got; }
    else { if (fr[f].size > 100 * 1024) dkey[nk++] = last; else dlast[nl++] = last; dfirst[nf++] = first; if (last > 20) late20++; if (last > 50) late50++; }
    if (out) fprintf(out, "%d,%u,%.3f,%.3f,%.3f,%u,%u\n", f, fr[f].size, (fr[f].send1 - fr[f].send0) / 1e6, first, last, fr[f].got, fr[f].cnt);
  }
  if (out) fclose(out);
  double *rtt = calloc(npings, sizeof(double));
  for (int i = 0; i < npings; i++) rtt[i] = ((double)(pings[i].t4 - pings[i].t1) - (double)(pings[i].t3 - pings[i].t2)) / 1e6;
  if (rate > 0) printf("кадров %d (%.3f к/с), обычный %.0f КБ, тяжёлый %.0f КБ раз в секунду, темп %.0f Мбит/с\n", n, fps, size, key, rate);
  else printf("кадров %d (%.3f к/с), обычный %.0f КБ, тяжёлый %.0f КБ раз в секунду, пачкой\n", n, fps, size, key);
  stats("пинг: круг (без обработки на Pi)", rtt, npings);
  stats("кадр: первый пакет дошёл", dfirst, nf);
  stats("кадр обычный: весь дошёл", dlast, nl);
  stats("кадр тяжёлый: весь дошёл", dkey, nk);
  stats("отправка кадра на Mac (send)", sendt, ns);
  printf("потеряно: кадров %d из %d, пакетов %ld из %ld (%.3f%%); целых кадров позже 20 мс — %d, позже 50 мс — %d; ENOBUFS %d\n",
         lostf, n, lostp, allp, 100.0 * lostp / (allp ? allp : 1), late20, late50, enobufs);
  return 0;
}

int main(int argc, char **argv) {
  if (argc >= 2 && !strcmp(argv[1], "serve")) return serve(argc > 2 ? atoi(argv[2]) : 47100);
  if (argc >= 3 && !strcmp(argv[1], "send")) return send_main(argc, argv);
  fprintf(stderr, "netprobe serve [порт] | netprobe send ХОСТ [порт] [sec=] [fps=] [size=] [key=] [rate=|burst] [csv=]\n");
  return 2;
}
