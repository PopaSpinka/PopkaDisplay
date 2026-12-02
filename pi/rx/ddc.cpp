#include "ddc.h"

#include <dirent.h>
#include <fcntl.h>
#include <linux/i2c-dev.h>
#include <sys/ioctl.h>
#include <unistd.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>

static constexpr const char* DIMMED = "/var/lib/popka-rx/dimmed";   // приглушено: какая яркость была

static void sleepMs(int n) { std::this_thread::sleep_for(std::chrono::milliseconds(n)); }

bool Ddc::open() {
  // подключённый HDMI: /sys/class/drm/cardN-HDMI-A-M/status = connected, его ddc → …/i2c-K
  DIR* d = opendir("/sys/class/drm");
  if (!d) return false;
  while (dirent* e = readdir(d)) {
    if (!strstr(e->d_name, "-HDMI-A-")) continue;
    std::string base = std::string("/sys/class/drm/") + e->d_name;
    char st[32] = {};
    if (FILE* f = fopen((base + "/status").c_str(), "r")) { if (!fgets(st, sizeof st, f)) st[0] = 0; fclose(f); }
    if (strncmp(st, "connected", 9)) continue;
    char link[256] = {};
    ssize_t n = readlink((base + "/ddc").c_str(), link, sizeof link - 1);
    if (n <= 0) continue;
    const char* i2c = strrchr(link, '/');
    if (i2c) bus_ = std::string("/dev/") + (i2c + 1);
  }
  closedir(d);
  if (bus_.empty()) return false;
  if (FILE* f = fopen(DIMMED, "r")) {   // прошлый раз остался приглушённым — вернуть при первом restore
    if (fscanf(f, "%d", &prev_) == 1 && prev_ > 0) {
      dimmed_ = true;
      fprintf(stderr, "ddc: прошлый раз монитор остался приглушённым (была %d)\n", prev_);
    }
    fclose(f);
  }
  fd_ = ::open(bus_.c_str(), O_RDWR);
  if (fd_ < 0 || ioctl(fd_, I2C_SLAVE, 0x37) < 0) {
    fprintf(stderr, "ddc: %s не открыть (модуль i2c-dev загружен?)\n", bus_.c_str());
    if (fd_ >= 0) ::close(fd_);
    fd_ = -1;
    return false;
  }
  th_ = std::thread([this] { loop(); });
  return true;
}

void Ddc::close() {
  { std::lock_guard<std::mutex> l(m_); stop_ = true; }
  cv_.notify_all();
  if (th_.joinable()) th_.join();
  if (fd_ >= 0) ::close(fd_);
  fd_ = -1;
}

void Ddc::query() { { std::lock_guard<std::mutex> l(m_); wantQuery_ = true; } cv_.notify_all(); }
void Ddc::set(int p) { { std::lock_guard<std::mutex> l(m_); want_ = p < 0 ? 0 : p > 100 ? 100 : p; } cv_.notify_all(); }
void Ddc::powerOn() { { std::lock_guard<std::mutex> l(m_); wantPower_ = true; } cv_.notify_all(); }
void Ddc::dim(int p) { { std::lock_guard<std::mutex> l(m_); dimTo_ = p < 0 ? 0 : p > 100 ? 100 : p; restore_ = false; hold_ = false; } cv_.notify_all(); }
void Ddc::restore() { { std::lock_guard<std::mutex> l(m_); restore_ = true; dimTo_ = -1; hold_ = false; } cv_.notify_all(); }
void Ddc::hold() { std::lock_guard<std::mutex> l(m_); hold_ = true; dimTo_ = -1; }
bool Ddc::dimFailed() { std::lock_guard<std::mutex> l(m_); bool f = failed_; failed_ = false; return f; }

bool Ddc::take(int& percent, bool& ok) {
  std::lock_guard<std::mutex> l(m_);
  if (!haveNews_) return false;
  haveNews_ = false;
  percent = percent_;
  ok = ok_;
  return true;
}

// Сообщение монитору: источник 0x51, длина | 0x80, данные, XOR всего с адресом приёмника 0x6E
static bool send(int fd, const uint8_t* d, int n) {
  uint8_t b[16];
  b[0] = 0x51; b[1] = uint8_t(0x80 | n);
  uint8_t x = 0x6E ^ b[0] ^ b[1];
  for (int i = 0; i < n; i++) { b[2 + i] = d[i]; x ^= d[i]; }
  b[2 + n] = x;
  return write(fd, b, size_t(3 + n)) == 3 + n;
}

bool Ddc::get(uint8_t code, int& cur, int& max) {
  uint8_t q[2] = {0x01, code};
  if (!send(fd_, q, 2)) return false;
  sleepMs(50);
  uint8_t r[12];
  if (read(fd_, r, 12) != 12) return false;
  // 6E 88 02 результат код тип максимум(2) нынешнее(2) сумма
  if ((r[1] & 0x7f) < 8 || r[2] != 0x02 || r[3] != 0 || r[4] != code) return false;
  max = r[6] << 8 | r[7];
  cur = r[8] << 8 | r[9];
  if (code == 0x10 && max > 0) { level_ = cur; levelAt_ = std::chrono::steady_clock::now(); }
  return max > 0;
}

bool Ddc::put(uint8_t code, int value) {
  uint8_t s[4] = {0x03, code, uint8_t(value >> 8), uint8_t(value)};
  bool ok = send(fd_, s, 4);
  if (ok && code == 0x10) level_ = value;
  return ok;
}

bool Ddc::getRetry(int& cur, int& max) {
  for (int i = 0; i < 4; i++) {   // монитор иногда пропускает запрос; после смены режима молчит секунды
    if (get(0x10, cur, max)) { sleepMs(50); return true; }
    sleepMs(i == 0 ? 50 : 1000);
  }
  return false;
}

void Ddc::saveDimmed() {
  if (dimmed_) {
    if (FILE* f = fopen(DIMMED, "w")) { fprintf(f, "%d\n", prev_); fclose(f); }
  } else {
    unlink(DIMMED);
  }
}

// Плавный переход яркости: запись раз в 20 мс (раньше 16 мс монитор теряет записи — урок прошлого проекта); путь — ровно по
// значениям яркости, начало и конец мягкие (половина косинуса). Было — в корнях 2,2 («как видит глаз»): у монитора
// LG яркость 0 — не чёрный, и такой путь внизу стоял на месте, а вверху шагал по 2–3 % — пользователь видел рывки
// (25.11; пробник pi/probes/ddc_ramp.c, четыре пути на глаз — выбран ровный, 0,7 с, раз в 20 мс: 29 записей против
// 23, шагов больше 1 % — 8 против 13). Монитор принимает все записи (замер: ни одной ошибки). Посреди просят обратное
// — остановиться там, где есть (дальше — разворот оттуда).
int Ddc::glide(int from, int to, int ms, bool toDim) {
  const int steps = std::max(1, ms / 20);
  auto t0 = std::chrono::steady_clock::now();
  int v = from, writes = 0, failed = 0;
  for (int i = 1; i <= steps; i++) {
    std::this_thread::sleep_until(t0 + std::chrono::milliseconds(20 * i));
    {
      std::lock_guard<std::mutex> l(m_);
      if (stop_ || (toDim ? restore_ || hold_ : dimTo_ >= 0)) { if (toDim) hold_ = false; break; }
    }
    double e = (1 - std::cos(M_PI * i / steps)) / 2;
    int n = int(std::lround(from + (to - from) * e));
    if (n != v) { if (!put(0x10, n)) failed++; v = n; writes++; }
  }
  last_ = v;
  double took = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
  fprintf(stderr, "ddc: %s %d → %d: %d записей за %.0f мс%s\n", toDim ? "приглушаю" : "возвращаю", from, v, writes, took,
          failed ? (" (не принято " + std::to_string(failed) + ")").c_str() : "");
  return v;
}

// Ползунок (просьба пользователя 29.11: «регулировка яркости не плавная»): было — каждое значение с Mac сразу, скачком
// (щёлкнули по ползунку — 20 → 80 в одну запись). Теперь — ход к нему: раз в 20 мс треть остатка, не больше 6 единиц
// за шаг (0 → 100 — за ~0,4 с, мягкая остановка); новое значение с ползунка посреди хода — сразу к нему, с того места.
void Ddc::follow(int target) {
  int v = level_, writes = 0, from = level_;
  auto t0 = std::chrono::steady_clock::now();
  for (int i = 1; v != target; i++) {
    int left = target - v, step = int(std::lround(left * 0.33));
    if (step == 0) step = left > 0 ? 1 : -1;
    step = std::max(-6, std::min(6, step));
    v += step;
    put(0x10, v);
    writes++;
    std::this_thread::sleep_until(t0 + std::chrono::milliseconds(20 * i));
    std::lock_guard<std::mutex> l(m_);
    if (stop_ || dimTo_ >= 0 || restore_) break;
    if (want_ >= 0) { target = (want_ * max_ + 50) / 100; want_ = -1; }
  }
  if (v == target) settle(target);
  if (writes > 1) fprintf(stderr, "ddc: ползунок %d → %d: %d записей за %.0f мс\n", from, v, writes,
                          std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count());
}

// Монитор берёт не каждую запись — прочитать и дописать, пока не встанет. Не ответил — дописать всё равно: после
// череды записей LG по 0,1–0,3 с молчит на запросы (пробник ddc_watch, 29.11), и было: последние записи хода не
// приняты, проверка не дозвалась — яркость встала на 19 вместо 21 и такой и запомнилась (каждый круг — ниже).
void Ddc::settle(int target) {
  int seen = -1;
  for (int i = 0; i < 6; i++) {
    sleepMs(i ? 100 : 50);
    int cur = 0, mx = 0;
    bool got = get(0x10, cur, mx);
    if (got && cur == target) {
      if (seen >= 0) fprintf(stderr, "ddc: монитор не принял %d (отвечал %d) — дописано\n", target, seen);
      return;
    }
    if (got) seen = cur;
    put(0x10, target);   // та же запись ещё раз — не страшно
  }
  fprintf(stderr, "ddc: %d — монитор так и не подтвердил (последний ответ %d)\n", target, seen);
}

void Ddc::dimNow(int percent) {
  int cur = 0, mx = 0;
  if (!getRetry(cur, mx)) {
    fprintf(stderr, "ddc: монитор не отвечает — приглушить нельзя\n");
    std::lock_guard<std::mutex> l(m_);
    failed_ = true;
    return;
  }
  max_ = mx;
  if (!dimmed_) { prev_ = cur; dimmed_ = true; saveDimmed(); }   // какая была — запомнить (на диске — на случай сбоя)
  int target = (percent * mx + 50) / 100;
  if (cur <= target) { fprintf(stderr, "ddc: монитор и так не ярче %d %% — не трогаю\n", percent); return; }
  int at = glide(cur, target, 700, true);
  if (at == target) settle(target);
}

void Ddc::restoreNow() {
  if (!dimmed_) return;
  // нынешняя — у монитора (вдруг кнопками сделали ярче); не ответил сразу — последняя записанная. Прочитана только что
  // (сеанс начался — query) — не читать снова: чтение — 0,1 с, и подъём шёл позже растворения картинки
  int cur = 0, mx = max_;
  if (level_ >= 0 && std::chrono::steady_clock::now() - levelAt_ < std::chrono::seconds(3)) cur = level_;
  else if (get(0x10, cur, mx)) sleepMs(50);
  else if (last_ >= 0) cur = last_;
  else if (!getRetry(cur, mx)) { fprintf(stderr, "ddc: монитор не отвечает — яркость не вернуть\n"); return; }
  if (mx > 0) max_ = mx;
  int at = cur;
  if (cur < prev_) at = glide(cur, prev_, 700, false);   // вместе с растворением заставки в картинке (0,7 с)
  else fprintf(stderr, "ddc: монитор ярче прежней (%d, была %d) — сделали кнопками, оставляю\n", cur, prev_);
  if (at >= prev_) {
    if (at == prev_) settle(prev_);
    dimmed_ = false;
    last_ = -1;
    saveDimmed();
    std::lock_guard<std::mutex> l(m_);
    percent_ = (at * 100 + max_ / 2) / max_;
    ok_ = true;
    haveNews_ = true;   // Mac — нынешняя яркость для ползунка
  }
}

void Ddc::loop() {
  for (;;) {
    int want, dimTo;
    bool q, power, restore;
    {
      std::unique_lock<std::mutex> l(m_);
      cv_.wait(l, [this] { return stop_ || wantQuery_ || wantPower_ || want_ >= 0 || dimTo_ >= 0 || restore_; });
      if (stop_) return;
      dimTo = dimTo_; dimTo_ = -1;
      restore = restore_; restore_ = false;
      want = want_; want_ = -1;
      q = wantQuery_; wantQuery_ = false;
      power = wantPower_; wantPower_ = false;
    }
    if (power) {   // питание — первым: выключенный монитор после «включить» ~1,5 с не отвечает про яркость
      // монитор иногда пропускает запрос; только что проснувшийся (сигнал HDMI вернулся) молчит до ~2 с
      int st = 0, mx = 0;
      bool got = false;
      for (int i = 0; i < 4 && !got; i++) { if (i) sleepMs(i == 1 ? 50 : 1000); got = get(0xD6, st, mx); }
      sleepMs(50);
      if (!got) fprintf(stderr, "ddc: питание монитора не узнать\n");
      else if (st != 1) {
        bool on = put(0xD6, 1);
        fprintf(stderr, "ddc: монитор был %s (питание %d) — %s\n", st == 5 ? "выключен" : "в дежурном", st,
                on ? "включаю" : "включить не вышло");
        sleepMs(1500);
      }
    }
    if (restore) restoreNow();
    else if (dimTo >= 0) dimNow(dimTo);
    if (want < 0 && !q) continue;   // о яркости не спрашивали
    int cur = 0, max = max_;
    bool ok;
    if (want >= 0) {   // в единицах монитора; ответ — то, что поставили (лишний запрос — ещё 50 мс)
      int v = (want * max + 50) / 100;
      if (level_ >= 0 && level_ != v) { follow(v); ok = true; cur = level_; }
      else { ok = put(0x10, v); cur = v; sleepMs(50); }
    } else {
      ok = getRetry(cur, max);
      fprintf(stderr, ok ? "ddc: яркость %d из %d\n" : "ddc: яркость не узнать — монитор не отвечает\n", cur, max);
      // приглушено нами (без трансляции): ползунку Mac — та, к которой сейчас вернёмся (было: ползунок показывал 0,
      // потом прыгал)
      if (ok && dimmed_ && prev_ > cur) cur = prev_;
    }
    std::lock_guard<std::mutex> l(m_);
    if (ok) { max_ = max; percent_ = (cur * 100 + max / 2) / max; }
    ok_ = ok;
    haveNews_ = true;
    (void)q;
  }
}
