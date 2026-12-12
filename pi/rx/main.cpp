// popka-rx — приёмник PopkaDisplay на Raspberry Pi 5: кадры HEVC от Mac по UDP → аппаратная распаковка →
// прямо на HDMI (KMS) по обновлению монитора. Недостающие пакеты — дозапрос (NACK); пропал кадр — восстановление
// кадром REFRESH (от подтверждённого LTR или опорным). О каждом кадре — отчёт Mac (docs/STREAM.md, docs/PROTOCOL.md).
#include "crypto.h"
#include "ddc.h"
#include "decoder.h"
#include "keys.h"
#include "mouse.h"
#include "pointer.h"
#include "kms.h"
#include "proto.h"
#include "ui.h"
#include <arpa/inet.h>

#include "wall.h"
#include "audio.h"
#include "movie.h"

extern "C" {
#include <libavutil/frame.h>
#include <linux/input-event-codes.h>
}
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <sched.h>
#include <spawn.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/timerfd.h>
#include <time.h>
#include <unistd.h>

#include <algorithm>
#include <cmath>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fstream>
#include <map>
#include <memory>
#include <mutex>
#include <set>
#include <sstream>
#include <thread>
#include <vector>

using namespace proto;

static uint64_t nowNs() {
  timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return uint64_t(ts.tv_sec) * 1000000000ull + uint64_t(ts.tv_nsec);
}
static constexpr uint64_t MS = 1000000;
static volatile sig_atomic_t stopping = 0, shot = 0;   // shot — SIGUSR1: снимок экрана Pi (tools/pi shot)
static volatile sig_atomic_t sleepNow = 0;              // SIGUSR2: «без трансляции» сейчас, не дожидаясь (tools/pi sleep)
static volatile sig_atomic_t movieCmd = 0;              // SIGRTMIN+1: видео из /run/popka-rx/movie — как от Mac (tools/pi movie)
static volatile sig_atomic_t mouseCmd = 0;              // SIGRTMIN+2: проверочная мышь из /run/popka-rx/mouse (tools/pi mouse)

// Кадр собирается из пакетов в своей ячейке; ячеек — 64 (по номеру кадра).
struct Slot {
  uint32_t frame = UINT32_MAX;
  uint16_t cnt = 0, got = 0;
  uint32_t size = 0;
  bool key = false, refresh = false, done = false;
  uint64_t first = 0, last = 0, complete = 0, capture = 0;   // capture — displayTime кадра, часы Mac
  unsigned nacks = 0;          // сколько раз дозапрашивали
  uint64_t lastNack = 0;
  uint16_t maxIdx = 0;         // наибольший пришедший кусок: ниже него дыры — точно потеря, выше — может, ещё летит
  std::vector<uint8_t> buf, have;
};
// Форма курсора собирается из кусков.
struct ShapeAsm { uint16_t w = 0, h = 0; int16_t hotX = 0, hotY = 0; uint16_t chunks = 0, got = 0; std::vector<uint8_t> data, have; };
// Кадр, от которого не пришло ни одного пакета, — дозапрашивается целиком.
struct Missing { uint32_t frame = UINT32_MAX; unsigned nacks = 0; uint64_t lastNack = 0; };
struct Times {
  uint32_t frame = UINT32_MAX;
  uint64_t first = 0, complete = 0, decoded = 0, commit = 0, capture = 0;
  int64_t n = 0;
  bool usual = false;   // обычный кадр: не опорный, не восстановления, без дозапросов — только такие подбирают J
  bool alone = false;   // одиночный: перед ним экран стоял ISOLATED_GAP+ тактов — показывается сразу, как готов
};
static constexpr uint32_t RING = 64;

struct Rx {
  int sock = -1;
  sockaddr_storage mac{};
  socklen_t macLen = 0;
  bool haveMac = false, haveSession = false;
  uint16_t session = 0;
  bool synced = false, needRecover = true, haveNewest = false;
  uint32_t next = 0, newest = 0;
  uint64_t lastRecover = 0, newestAt = 0;
  Slot slots[RING];
  Missing missing[RING];
  Times times[RING];
  Kms kms;
  Decoder dec;
  // Видео на экран (docs/VIDEO.md). Kms держит его буферы и возвращает их через weak_ptr — после конца Movie не тронет.
  std::shared_ptr<Movie> movie;
  uint32_t movieSid = 0, movieSeq = 0, movieSeqStart = 0;   // кадры этого видео — с номера movieSeqStart
  bool movieShown = false;
  uint8_t movieState = 0;
  int64_t movieMedia = 0;
  std::string movieText;
  uint64_t movieStateAt = 0;
  // Переходы (docs/VIDEO.md, «Переходы»): заставка и картинка перетекают друг в друга за 0,7 с, подсветка
  // приглушённого монитора идёт вверх или вниз в то же время; темнота — только у спящего монитора.
  static constexpr uint64_t FADE = 700 * MS;
  bool restoreOnFrame = false;   // яркость вернуть с первым кадром (видео или Mac)
  uint64_t restoreAt = 0;        // …а если на экране часы — когда они уйдут (0,3 с): яркость — вместе с картинкой
  uint64_t leavingUntil = 0;     // картинка уходит до этого мига, потом — заставка
  bool leavingMovie = false;     // вместе с ней кончить видео
  bool leavingOff = false;       // «выключить сразу»: картинка затухает в темноту, монитор засыпает
  bool leavingDim = false;       // «приглушить сразу»: подсветка гаснет вместе с уходом картинки
  // Чья картинка (Kms: первый кадр нового источника сменяет прежний перетеканием за 0,7 с, а не сразу): номер — у
  // каждого сеанса Mac с картинкой, каждого видео.
  uint32_t srcGen = 0, macSrc = 0, movieSrc = 0;
  // Видео играет, пока не покажется первый кадр следующей картинки: потом перетекает в неё
  // и кончается (было: видео убиралось сразу, как включили монитор, — на мониторе стоял его последний кадр, потом
  // смена на стол в одно обновление; а если видео как раз уходило в заставку — оно не кончалось вовсе и распаковывалось
  // дальше, пока шёл стол)
  bool movieUntilNext = false, movieStopNow = false;
  static constexpr uint32_t MOVIE_ID = 0x80000000u;   // номера кадров видео в Kms — с этим битом (кадры Mac — без)
  Ddc ddc;                 // яркость монитора по DDC/CI
  bool ddcOpen = false;
  Mouse mouse;             // мышь, подключённая к Pi, — для Mac
  uint32_t mouseSeq = 0;
  Keys keys;               // клавиатура, подключённая к Pi, — для Mac
  uint32_t keySeq = 0;
  uint64_t lastDevs = 0;     // когда Mac последний раз узнал, что подключено (0 — ещё не знает)
  std::vector<std::pair<uint64_t, KeyMsg>> keyRepeat;   // нажатие/отпускание — ещё дважды (вдруг пакет потерялся)
  std::vector<std::pair<uint64_t, MouseMsg>> mouseRepeat;   // кнопка нажата/отпущена — повторить (вдруг пакет потерялся)
  // F2 и замочек: крышка MacBook закрыта — F2 зовёт на монитор стол Mac, замочек — заставка (Mac запирается)
  bool switchKeys = false;                 // Mac сказал: F1, F2 и замочек переключают (SWITCH_KEYS)
  bool poweringOff = false;                // Mac сказал «выключись» (POWER_OFF): systemctl poweroff уже позван
  std::set<uint16_t> switchHeld;           // нажатые, что ушли на переключение: повтор и отпускание — никуда
  uint32_t macWantSeq = 0;
  std::vector<std::pair<uint64_t, MacWant>> macWantRepeat;   // «стол Mac» — ещё дважды тем же номером
  // Проверочная мышь (tools/pi mouse): пачки «понарошку» по расписанию — тем же путём, что от настоящей мыши
  std::deque<std::pair<uint64_t, Mouse::Report>> testMouse;
  // Расписание показа. displayTime кадров Mac лежат ровно на его сетке тактов, частоты Mac и Pi равны — поэтому
  // кадр такта Mac n показывается в обновление Pi n + J (номера — целые, без сдвига часов и его дрожи). J — задержка
  // в обновлениях: чтобы успевало 98 % кадров движения (растёт сразу, убывает за 2 спокойные секунды).
  // Одиночный кадр (нажатие клавиши, клик, открылось окно: перед ним экран стоял 6+ тактов) ровнять не с чем —
  // он показывается сразу, как готов, и в подбор J не идёт: тяжёлая смена всего экрана (700–800 КБ, распаковка
  // ~20 мс) иначе тянула J вверх для всех кадров на минуту (было: движение 43 мс от кабеля вместо 17).
  static constexpr int64_t ISOLATED_GAP = 6;
  static constexpr uint64_t RUN_NS = 150 * 1000 * 1000ull;   // опоздавшие подряд в пределах — один провал
  bool haveN = false, haveJ = false;
  uint64_t prevCapture = 0, V0 = 0;
  int64_t prevN = 0, J = 0;
  std::deque<std::pair<uint64_t, int64_t>> needJ;   // (когда, какое J нужно было этому кадру)
  unsigned calmSeconds = 0;
  uint64_t sessionStart = 0;
  // Шифрование (docs/PROTOCOL.md, «Шифрование»): ключ Pi, сопряжённые Mac, рукопожатие текущего Hello, ключи сеанса.
  static constexpr const char* STATE_DIR = "/var/lib/popka-rx";
  crypto::KeyPair me;
  crypto::Paired paired;
  struct Handshake {
    bool valid = false, ok = false;   // ok — Mac сопряжён, ключи сеанса готовы
    bool inputOnly = false;           // сеанс только мыши и клавиатуры (флаг Hello 2): экран Mac выключен
    uint16_t session = 0;
    crypto::Key macS{}, macE{};
    crypto::KeyPair piE;
    std::string name;
  } hs;
  crypto::Aead rxA, txA;
  uint64_t txCounter = 0;
  bool secure = false;
  // Сопряжение: Pi показывает код, Mac вводит. Сначала Pi «запечатывает» свой разовый ключ (отпечаток), потом узнаёт
  // ключ Mac, потом открывает свой — подогнать коды тому, кто посередине, нельзя.
  struct Pairing {
    bool on = false, revealed = false;
    uint16_t session = 0;
    crypto::Key macS{}, commit{}, macE{}, confirm{};
    crypto::KeyPair e;
    std::string name, code;
    int fails = 0, shownSec = -1;
    uint64_t started = 0;
  } pair;
  static constexpr uint64_t PAIR_TTL = 120000 * MS;
  // Что на мониторе: свои экраны Pi или картинка Mac.
  // Movie — видео на экран (docs/VIDEO.md): Pi сам играет файл по линии времени Mac
  enum class Screen { Clock, Pairing, Paired, Video, Movie } screen = Screen::Clock;   // Clock — обои Mac и часы
  uint64_t screenSince = 0, lastFromMac = 0;
  bool bannerOn = false;   // плашка «нет связи» на экране
  int shownMinute = -1;
  std::string host;
  // Обои Mac (docs/PI.md, «Обои и часы»): собираются из кусков, пишутся на диск, распаковываются своим потоком.
  struct WallAsm { uint32_t id = 0, size = 0; uint16_t cnt = 0, got = 0; std::vector<uint8_t> data; std::vector<bool> have;
                   uint64_t first = 0, last = 0, asked = 0; bool done = false; } wallIn;
  std::mutex wallLock;
  // Звук монитора (docs/AUDIO.md): HDMI открывается с первым звуком сеанса, закрывается с концом сеанса.
  Audio audio;
  uint64_t audioNext = 0;   // следующий отчёт о запасе (4 раза в секунду)
  Audio::Stat audioSec;     // сумма за секунду — для журнала
  bool wallReady = false;          // распакованы — отдать экрану (под wallLock)
  wall::Image wallImg;             // под wallLock
  // Монитор без трансляции (docs/PI.md, «Без трансляции»): приглушить или выключить, через сколько (-1 — никогда).
  struct Idle { bool dim = false; int percent = 10; int delay = 600; } idle;
  bool idleDone = false;           // для этого экрана «Mac нет» уже сделано
  static constexpr const char* IDLE_PATH = "/var/lib/popka-rx/idle";
  void loadIdle() {
    if (FILE* f = fopen(IDLE_PATH, "r")) {
      int d = 0, p = 10, s = 600;
      if (fscanf(f, "%d %d %d", &d, &p, &s) == 3) idle = Idle{d != 0, std::clamp(p, 0, 100), std::max(-1, s)};
      fclose(f);
    }
  }
  void saveIdle() {
    if (FILE* f = fopen(IDLE_PATH, "w")) { fprintf(f, "%d %d %d\n", idle.dim ? 1 : 0, idle.percent, idle.delay); fclose(f); }
  }
  // Поворот монитора (docs/ROTATION.md) — с прошлого раза: часы и коды рисуются повёрнутыми и без Mac.
  static constexpr const char* ROTATION_PATH = "/var/lib/popka-rx/rotation";
  void loadRotation() {
    if (FILE* f = fopen(ROTATION_PATH, "r")) { int r = 0; if (fscanf(f, "%d", &r) == 1) kms.setRotation(r); fclose(f); }
  }
  void setRotation(int r) {
    if (r == kms.rotation()) return;
    kms.setRotation(r);
    if (FILE* f = fopen(ROTATION_PATH, "w")) { fprintf(f, "%d\n", kms.rotation()); fclose(f); }
    fprintf(stderr, "монитор повёрнут на %d° по часовой — «как видит человек» %d×%d\n", kms.rotation(), kms.logicalW(), kms.logicalH());
    if (screen == Screen::Clock) drawClock();
    if (bannerOn) setMacBanner();
  }
  // Плашка «нет связи с Mac» (docs/PI.md) — на языке экрана (POPKA_LANG)
  void setMacBanner() { kms.setBanner(ui::tr("No connection to Mac", "Нет связи с Mac"), ui::tr("The picture comes back once the network does", "Картинка вернётся сама, как только Wi‑Fi оживёт")); }
  std::string idleText() const {
    char b[96];
    if (idle.delay < 0) snprintf(b, sizeof b, "не трогать");
    else snprintf(b, sizeof b, "%s через %d с", idle.dim ? ("приглушить до " + std::to_string(idle.percent) + " %").c_str() : "выключить", idle.delay);
    return b;
  }
  // Без трансляции — то, что выбрано: приглушить (DDC/CI) или выключить (CRTC). Монитор не отвечает — выключить.
  void idleNow(const char* why) {
    idleDone = true;
    if (idle.dim && ddcOpen) { fprintf(stderr, "без трансляции%s%s: приглушить до %d %%\n", *why ? " " : "", why, idle.percent); ddc.dim(idle.percent); }
    else if (kms.active()) { fprintf(stderr, "без трансляции%s%s: монитор выключается\n", *why ? " " : "", why); kms.setActive(false); }
  }
  uint32_t cursorSeq = 0;
  bool haveCursorSeq = false;
  // Курсор мыши Pi ведёт сам Pi (Mac отдал — CURSOR_PI): место — ptr, форма и «виден» — от Mac (macCur)
  Pointer ptr;
  Pointer::Gain gain;
  uint8_t ptrButtons = 0;   // кнопки мыши сейчас — для пакетов доводки курсора
  struct { bool visible = false; uint32_t shape = 0; int x = 0, y = 0; } macCur;   // x, y — последнее место от Mac
  std::deque<Pointer::Sent> sentMoves;   // сдвиги, ушедшие Mac за последние 0,3 с: принимая курсор, досчитать новые
  std::map<uint32_t, ShapeAsm> shapeAsm;
  std::map<uint32_t, uint64_t> shapeAsked;
  struct { unsigned pkts = 0, pings = 0, mouse = 0, keys = 0, frames = 0, shown = 0, replaced = 0, alone = 0, lost = 0, waitKey = 0, errors = 0, nacks = 0, retx = 0,
                    saved = 0, refresh = 0, cursor = 0, cursorPkts = 0, late = 0, bad = 0; uint64_t bytes = 0;
           std::vector<double> decode, vblank, ptrLag; } st;
  uint64_t lastVblank = 0;

  void head(Head& h, uint8_t type) { h = Head{MAGIC, type, 0, session}; }
  void sendClear(const void* p, size_t n) {
    if (haveMac) sendto(sock, p, n, 0, reinterpret_cast<sockaddr*>(&mac), macLen);
  }
  // Зашифрованное: заголовок (открыт) | номер | тело | метка; заголовок и номер — в подписи (AAD).
  void send(const void* p, size_t n) {
    if (!haveMac || !secure || n < sizeof(Head) || n + SEAL > 2048) return;
    uint8_t out[2048];
    memcpy(out, p, sizeof(Head));
    uint64_t c = ++txCounter;
    memcpy(out + 8, &c, 8);
    txA.seal(c, out, 16, static_cast<const uint8_t*>(p) + 8, n - 8, out + 16);
    sendto(sock, out, n + SEAL, 0, reinterpret_cast<sockaddr*>(&mac), macLen);
  }

  void sendMode() {
    Mode m{};
    m.h = Head{MAGIC, MODE, 0, hs.session};
    const Monitor& mon = kms.monitor();
    m.width = mon.w; m.height = mon.h; m.refresh_uhz = mon.refreshUhz; m.mm_w = mon.mmW; m.mm_h = mon.mmH;
    memcpy(m.name, mon.name.data(), std::min(mon.name.size(), sizeof m.name));   // без нуля, если ровно 14
    m.status = hs.ok ? PAIRED : NEED_PAIRING;
    memcpy(m.piStatic, me.pub.data(), 32);
    memcpy(m.piEph, hs.piE.pub.data(), 32);
    sendClear(&m, sizeof m);
  }

  static void put(std::vector<uint8_t>& v, const void* p, size_t n) {
    v.insert(v.end(), static_cast<const uint8_t*>(p), static_cast<const uint8_t*>(p) + n);
  }

  // Hello: новый сеанс — разовый ключ Pi, сопряжён ли Mac; сопряжён — ключи сеанса из X25519(разовые) и
  // X25519(постоянные), HKDF-SHA-256 с солью — отпечатком всех четырёх ключей и номера сеанса.
  void onHello(const uint8_t* buf, ssize_t len, const sockaddr_storage& from, socklen_t fl, uint64_t t) {
    if (len < ssize_t(sizeof(Hello))) return;
    const Hello* m = reinterpret_cast<const Hello*>(buf);
    if (m->version != VERSION) return;
    crypto::Key macS{};
    memcpy(macS.data(), m->macStatic, 32);
    // идёт живой сеанс — чужой Hello его не сбивает (свой Mac с новым сеансом — можно)
    if (haveSession && t - lastFromMac < 3000 * MS && m->h.session != hs.session &&
        !crypto::equal(macS.data(), hs.macS.data(), 32))
      return;
    mac = from; macLen = fl; haveMac = true;
    if (!hs.valid || hs.session != m->h.session) {
      hs = Handshake{};
      hs.valid = true;
      hs.session = m->h.session;
      hs.macS = macS;
      memcpy(hs.macE.data(), m->macEph, 32);
      hs.name.assign(m->name, std::min<size_t>(m->nameLen, sizeof m->name));
      hs.piE = crypto::KeyPair::generate();
      hs.ok = paired.has(hs.macS) && !(m->h.flags & 1);   // флаг 1 — Mac просит сопрячь заново (не знает ключа Pi)
      hs.inputOnly = (m->h.flags & 2) != 0;                  // флаг 2 — только мышь: монитор не будить
      if (hs.ok) {
        crypto::Key d1 = hs.piE.dh(hs.macE), d2 = me.dh(hs.macS);
        std::vector<uint8_t> ikm, tr;
        put(ikm, d1.data(), 32); put(ikm, d2.data(), 32);
        static const char label[] = "PopkaDisplay session v1";
        put(tr, label, sizeof label - 1);
        put(tr, hs.macS.data(), 32); put(tr, me.pub.data(), 32); put(tr, hs.macE.data(), 32); put(tr, hs.piE.pub.data(), 32);
        put(tr, &hs.session, 2);
        std::vector<uint8_t> k = crypto::hkdf(ikm, crypto::sha256(tr), "keys", 64);
        rxA.init(k.data(), 1);
        txA.init(k.data() + 32, 2);
        txCounter = 0;
        secure = true;
        newSession(hs.session, hs.inputOnly);
        fprintf(stderr, "сеанс %04x: «%s», шифрование включено%s\n", hs.session, hs.name.c_str(), hs.inputOnly ? ", только мышь" : "");
      } else {
        secure = false;
        fprintf(stderr, "Mac «%s» (%s…) не сопряжён — жду сопряжения\n", hs.name.c_str(), crypto::hex(hs.macS.data(), 4).c_str());
      }
    }
    if (hs.ok) lastFromMac = t;
    sendMode();
  }

  void showPairing(uint64_t t) {
    int left = int((PAIR_TTL - std::min(PAIR_TTL, t - pair.started)) / 1000 / MS);
    if (left == pair.shownSec) return;
    pair.shownSec = left;
    if (screen != Screen::Pairing) kms.setActive(true);
    ui::pairing(kms.uiBack(), host, pair.name.empty() ? "Mac" : pair.name, pair.code, left);
    kms.showUi();
    screen = Screen::Pairing;
  }
  void endPairing(const char* why) {
    if (!pair.on) return;
    pair.on = false;
    fprintf(stderr, "сопряжение: %s\n", why);
    if (screen == Screen::Pairing) showClock();
  }

  // Сопряжение — только для несопряжённого Mac текущего Hello.
  void onPair(const uint8_t* buf, ssize_t len, uint64_t t) {
    const Head* h = reinterpret_cast<const Head*>(buf);
    if (!hs.valid || hs.ok || h->session != hs.session) return;
    switch (h->type) {
      case PAIR_START: {
        if (!pair.on || pair.session != hs.session) {
          pair = Pairing{};
          pair.on = true;
          pair.session = hs.session;
          pair.macS = hs.macS;
          pair.name = hs.name;
          pair.e = crypto::KeyPair::generate();
          std::vector<uint8_t> c;
          static const char label[] = "PopkaDisplay commit v1";
          put(c, label, sizeof label - 1);
          put(c, pair.e.pub.data(), 32);
          pair.commit = crypto::sha256(c);
          pair.started = t;
          fprintf(stderr, "сопряжение: «%s» просит\n", pair.name.c_str());
        }
        Pair32 m{};
        m.h = Head{MAGIC, PAIR_COMMIT, 0, hs.session};
        memcpy(m.v, pair.commit.data(), 32);
        sendClear(&m, sizeof m);
        break;
      }
      case PAIR_KEY: {
        if (!pair.on || pair.session != h->session || len < ssize_t(sizeof(Pair32))) return;
        if (!pair.revealed) {
          memcpy(pair.macE.data(), reinterpret_cast<const Pair32*>(buf)->v, 32);
          crypto::Key d1 = pair.e.dh(pair.macE), d2 = me.dh(pair.macS);
          std::vector<uint8_t> ikm, tr;
          put(ikm, d1.data(), 32); put(ikm, d2.data(), 32);
          static const char label[] = "PopkaDisplay pair v1";
          put(tr, label, sizeof label - 1);
          put(tr, pair.macS.data(), 32); put(tr, me.pub.data(), 32); put(tr, pair.macE.data(), 32); put(tr, pair.e.pub.data(), 32);
          std::vector<uint8_t> k = crypto::hkdf(ikm, crypto::sha256(tr), "pair", 36);
          uint32_t v = (uint32_t(k[0]) << 24) | (uint32_t(k[1]) << 16) | (uint32_t(k[2]) << 8) | k[3];
          char code[8];
          snprintf(code, sizeof code, "%06u", v % 1000000);
          pair.code = code;
          memcpy(pair.confirm.data(), k.data() + 4, 32);
          pair.revealed = true;
          showPairing(t);
        }
        Pair32 m{};
        m.h = Head{MAGIC, PAIR_REVEAL, 0, hs.session};
        memcpy(m.v, pair.e.pub.data(), 32);
        sendClear(&m, sizeof m);
        break;
      }
      case PAIR_CONFIRM: {
        if (!pair.on || !pair.revealed || len < ssize_t(sizeof(Pair32))) return;
        static const char macOk[] = "mac ok", piOk[] = "pi ok";
        crypto::Key want = crypto::hmac(pair.confirm.data(), 32, reinterpret_cast<const uint8_t*>(macOk), sizeof macOk - 1);
        PairDone d{};
        d.h = Head{MAGIC, PAIR_DONE, 0, hs.session};
        if (crypto::equal(want.data(), reinterpret_cast<const Pair32*>(buf)->v, 32)) {
          paired.add(pair.macS, pair.name);
          d.ok = 1;
          crypto::Key mine = crypto::hmac(pair.confirm.data(), 32, reinterpret_cast<const uint8_t*>(piOk), sizeof piOk - 1);
          memcpy(d.v, mine.data(), 32);
          sendClear(&d, sizeof d);
          fprintf(stderr, "сопряжение: «%s» сопряжён\n", pair.name.c_str());
          pair.on = false;
          ui::paired(kms.uiBack(), pair.name.empty() ? "Mac" : pair.name);
          kms.showUi();
          screen = Screen::Paired;
          screenSince = t;
        } else {
          sendClear(&d, sizeof d);
          if (++pair.fails >= 3) endPairing("код не совпал трижды — отменено");
        }
        break;
      }
      case PAIR_ABORT:
        endPairing("Mac отменил");
        break;
    }
  }

  // Открытое — само; остальное — расшифровать (ключи сеанса), иначе выбросить.
  void onPacket(const uint8_t* buf, ssize_t len, const sockaddr_storage& from, socklen_t fl, uint64_t t) {
    if (len < ssize_t(sizeof(Head))) return;
    const Head* h = reinterpret_cast<const Head*>(buf);
    if (h->magic != MAGIC) return;
    if (h->type == HELLO) { onHello(buf, len, from, fl, t); return; }
    if (clearType(h->type)) { onPair(buf, len, t); return; }
    if (!secure || h->session != hs.session || len < ssize_t(sizeof(Head) + SEAL)) return;
    static uint8_t plain[2048];
    uint64_t c;
    memcpy(&c, buf + 8, 8);
    memcpy(plain, buf, sizeof(Head));
    if (!rxA.open(c, buf, 16, buf + 16, size_t(len) - 16, plain + 8)) { st.bad++; return; }
    // путь сменился (у Mac воткнули или выдернули провод USB — у него другой адрес): отвечать туда, откуда пришёл
    // последний расшифрованный пакет (подделать нельзя — он открыт ключом сеанса; docs/CABLE.md)
    if (fl != macLen || memcmp(&from, &mac, fl) != 0) {
      mac = from; macLen = fl;
      char a[64] = "?";
      if (from.ss_family == AF_INET) inet_ntop(AF_INET, &reinterpret_cast<const sockaddr_in&>(from).sin_addr, a, sizeof a);
      else if (from.ss_family == AF_INET6) inet_ntop(AF_INET6, &reinterpret_cast<const sockaddr_in6&>(from).sin6_addr, a, sizeof a);   // ::ffff:192.168.…
      fprintf(stderr, "сеанс %04x: Mac теперь с адреса %s\n", session, a);
    }
    handle(plain, len - ssize_t(SEAL), t);
  }

  void recoverRequest(uint32_t frame) {
    uint64_t t = nowNs();
    if (t - lastRecover < 100 * MS) return;
    lastRecover = t;
    Recover k{};
    head(k.h, RECOVER);
    k.frame = frame;
    send(&k, sizeof k);
  }

  // Дозапрос недостающих пакетов. Дыра ниже уже пришедших (на 3 куска и больше) — сразу; хвост кадра — когда пошёл
  // кадр новее или 6 мс тишины. Повтор — через 8 мс, до 3 раз. До первого опорного — только для опорных
  // (их собрать важнее всего: 1 % потерь — и кадр в 700 пакетов без дозапроса не собрался бы никогда).
  static constexpr unsigned NACK_TRIES = 3;
  void nacks() {
    if (!haveSession || !haveNewest) return;
    uint64_t t = nowNs();
    uint32_t from = synced ? next : newest - RING / 2;
    for (uint32_t f = from; int32_t(newest - f) >= 0 && f - from < RING; f++) {
      Slot& s = slots[f % RING];
      if (s.frame == f) {
        if (s.complete || s.done || s.nacks >= NACK_TRIES || (!synced && !s.key)) continue;
        if (s.nacks && t - s.lastNack < 8 * MS) continue;
        bool tail = int32_t(newest - f) > 0 || t - s.last > 6 * MS;
        uint16_t limit = tail ? s.cnt : (s.maxIdx > 2 ? uint16_t(s.maxIdx - 2) : 0);
        Nack n{};
        head(n.h, NACK);
        n.frame = f;
        for (uint16_t i = 0; i < limit && n.n < 64;) {
          if (s.have[i]) { i++; continue; }
          uint16_t j = i;
          while (j < limit && !s.have[j]) j++;
          n.r[n.n++] = NackRange{i, uint16_t(j - i)};
          i = j;
        }
        if (!n.n) continue;
        send(&n, sizeof(Nack) - sizeof n.r + n.n * sizeof(NackRange));
        s.nacks++; s.lastNack = t; st.nacks++;
      } else if (synced && f != newest && int32_t(f - next) >= 0) {   // от кадра ни пакета, а новее уже идёт — весь
        Missing& m = missing[f % RING];
        if (m.frame != f) m = Missing{f, 0, 0};
        if (m.nacks >= NACK_TRIES || (m.nacks && t - m.lastNack < 8 * MS)) continue;
        Nack n{};
        head(n.h, NACK);
        n.frame = f;
        n.n = 1;
        n.r[0] = NackRange{0, 0};
        send(&n, sizeof(Nack) - sizeof n.r + sizeof(NackRange));
        m.nacks++; m.lastNack = t; st.nacks++;
      }
    }
  }

  void report(uint32_t frame, uint8_t status, uint64_t shown) {
    Report r{};
    head(r.h, REPORT);
    r.frame = frame;
    r.status = status;
    const Times& t = times[frame % RING];
    if (t.frame == frame) { r.first = t.first; r.complete = t.complete; r.decoded = t.decoded; r.commit = t.commit; }
    r.shown = shown;
    send(&r, sizeof r);
  }

  // Каждую секунду: какое J нужно, чтобы 98 % обычных кадров были готовы к своей отдаче (опорные, восстановления и
  // дозапрошенные — разовые: пусть лучше такой один опоздает на обновление, чем ждут все). Окно — 3 с, а если кадров
  // меньше 20 (стол стоит, меняется изредка) — последние 60, хоть за минуту: иначе поднявшееся J не опускалось бы
  // (было: живой сеанс 16 мин, 0,8 кадра в секунду — картинка 24 / 95 % 51 мс от кабеля). Первые 1,5 с сеанса не в
  // счёт; J — не больше 3 сверх наименьшего; растёт сразу, убывает на 1 за 2 спокойные секунды.
  // Провал эфира — один случай, а не кадры: кадры, опоздавшие подряд (при нынешнем J) в пределах 150 мс, идут в
  // счёт одним — самым поздним. Иначе один провал Wi-Fi на 60–80 мс (5 кадров из 225 за 3 с — больше 2 %) поднимал J
  // на 2–3, и задержка держалась секунды, а рывок от провала был всё равно (было: провал 60 мс раз в 4 с —
  // 35 мс от кабеля вместо 12). Частые мелкие провалы — много случаев, и J растёт, как раньше.
  void tuneJ(uint64_t t) {
    while (needJ.size() > 60 && t - needJ.front().first > 3000 * MS) needJ.pop_front();
    while (!needJ.empty() && t - needJ.front().first > 60000 * MS) needJ.pop_front();
    std::vector<std::pair<uint64_t, int64_t>> ev;   // случаи: (когда, какое J нужно)
    uint64_t runStart = 0;                          // начало нынешней серии опоздавших (0 — серии нет)
    for (auto& x : needJ) {
      if (x.first - sessionStart <= 1500 * MS) continue;
      bool late = haveJ && x.second > J;
      if (late && runStart && x.first - runStart <= RUN_NS) { ev.back().second = std::max(ev.back().second, x.second); continue; }
      runStart = late ? x.first : 0;
      ev.emplace_back(x.first, x.second);
    }
    std::vector<int64_t> v, recent;
    for (auto& e : ev) { v.push_back(e.second); if (t - e.first <= 3000 * MS) recent.push_back(e.second); }
    if (recent.size() >= 20) v.swap(recent);
    if (v.size() < 10) return;
    std::sort(v.begin(), v.end());
    int64_t need = std::min<int64_t>(v[v.size() * 98 / 100], v.front() + 3);
    if (!haveJ || need > J) { J = need; haveJ = true; calmSeconds = 0; }
    else if (need < J) { if (++calmSeconds >= 2) { J--; calmSeconds = 0; } }
    else calmSeconds = 0;
  }


  // Экран «Mac нет»: обои Mac и часы на них (animate — картинка Mac растворяется в обои, docs/PI.md, «Обои и часы»).
  // Часы — по точкам стола прошлого проекта шириной 1600: на мониторе 2560 точка — 1,6 пикселя; слева 44 точки, сверху 34.
  void drawClock() {
    time_t now = time(nullptr);
    tm t{};
    localtime_r(&now, &t);
    shownMinute = t.tm_min;
    const double pt = kms.logicalW() / 1600.0;   // по ширине «как видит человек» (монитор может висеть вертикально)
    ui::Size sz = ui::lockClock(kms.clockBack(), pt);
    kms.showClockFace(sz.w, sz.h, std::max(0, int(std::lround(44 * pt)) - sz.pad), std::max(0, int(std::lround(34 * pt)) - sz.pad));
  }
  void showClock(bool animate = false, bool redraw = true) {
    if (redraw) drawClock();
    kms.videoMode();
    kms.lock(animate);
    if (screen != Screen::Clock || !screenSince) { screenSince = nowNs(); idleDone = false; }
    screen = Screen::Clock;
  }
  // Обои: кусок от Mac; собрались — на диск и распаковать (своим потоком), Mac — «всё есть».
  void onWall(const uint8_t* buf, ssize_t len, uint64_t t) {
    if (len < ssize_t(sizeof(WallChunk))) return;
    const WallChunk* c = reinterpret_cast<const WallChunk*>(buf);
    size_t n = size_t(len) - sizeof(WallChunk);
    if (!c->cnt || c->idx >= c->cnt || c->size > (12u << 20) || size_t(c->cnt) * size_t(PAYLOAD) < c->size) return;
    if (c->id != wallIn.id) {
      wallIn = WallAsm{};
      wallIn.id = c->id; wallIn.size = c->size; wallIn.cnt = c->cnt;
      wallIn.data.resize(c->size);
      wallIn.have.assign(c->cnt, false);
      wallIn.first = t;
    }
    if (c->size != wallIn.size || c->cnt != wallIn.cnt) return;
    wallIn.last = t;
    if (wallIn.done) { wallAck(); return; }   // повтор после «всё есть» — ответ потерялся
    size_t off = size_t(c->idx) * size_t(PAYLOAD);
    if (!wallIn.have[c->idx] && off + n <= wallIn.size && (n == size_t(PAYLOAD) || c->idx == c->cnt - 1)) {
      memcpy(&wallIn.data[off], buf + sizeof(WallChunk), n);
      wallIn.have[c->idx] = true;
      wallIn.got++;
    }
    if (wallIn.got < wallIn.cnt) {
      if (c->idx == c->cnt - 1) wallAck();   // последний кусок прошёл, а каких-то нет — сказать сразу
      return;
    }
    wallIn.done = true;
    bool saved = wall::save(wallIn.data);
    fprintf(stderr, "обои: %u КБ за %.0f мс от Mac%s\n", wallIn.size / 1024, (t - wallIn.first) / 1e6, saved ? ", записаны" : " — записать не вышло");
    wallAck();
    startWallDecode(wallIn.data);
  }
  void wallAck() {
    WallAck a{};
    head(a.h, WALL_ACK);
    a.id = wallIn.id;
    for (uint16_t i = 0; i < wallIn.cnt && a.n < MAX_WALL_MISSING && !wallIn.done; i++)
      if (!wallIn.have[i]) a.idx[a.n++] = i;
    send(&a, sizeof(Head) + 6 + size_t(a.n) * 2);
    wallIn.asked = nowNs();
  }
  void startWallDecode(std::vector<uint8_t> data) {
    std::thread([this, d = std::move(data)] {
      sched_param sp{};   // ~80 мс процессора — не реального времени: показ не ждёт (как видео, Movie::run)
      pthread_setschedparam(pthread_self(), SCHED_OTHER, &sp);
      uint64_t t0 = nowNs();
      wall::Image img;
      std::string err;
      bool ok = wall::decode(d, img, err);
      if (!ok) { fprintf(stderr, "обои: %s\n", err.c_str()); return; }
      fprintf(stderr, "обои: распакованы %dx%d за %.0f мс\n", img.w, img.h, (nowNs() - t0) / 1e6);
      std::lock_guard<std::mutex> g(wallLock);
      wallImg = std::move(img);
      wallReady = true;
    }).detach();
  }
  // Распакованные обои — экрану (если прежние ещё на экране — позже).
  void takeWall() {
    std::lock_guard<std::mutex> g(wallLock);
    if (!wallReady) return;
    if (kms.setWall(wallImg.w, wallImg.h, wallImg.nv12.data())) { wallReady = false; wallImg = wall::Image{}; }
  }
  // Раз в цикл: часы — новая минута; без Mac 10 мин — монитор спит; Mac пропал (5 с тишины) — сеанс кончен;
  // сопряжение — отсчёт и 2 минуты на ввод кода.
  void tickScreen(uint64_t t) {
    if (movieStopNow) {   // первый кадр следующей картинки на экране — видео перетекает в неё, распаковывать больше нечего
      movieStopNow = false;
      if (movie && movie->on()) { movie->stop(); fprintf(stderr, "видео %08x: кончено — перетекло в следующую картинку\n", movieSid); }
    }
    if (leavingUntil && t >= leavingUntil) leaveDone();
    if (restoreAt && t >= restoreAt) { restoreAt = 0; if (ddcOpen) ddc.restore(); }
    int bp; bool bok;
    if (ddcOpen && ddc.take(bp, bok) && haveSession) sendBrightness(bp, bok);   // яркость узнана или поставлена
    if (pair.on && pair.revealed) {
      if (t - pair.started > PAIR_TTL) endPairing("время вышло");
      else showPairing(t);
    }
    if (screen == Screen::Paired && t > screenSince && t - screenSince > 4000 * MS) showClock();
    takeWall();
    // обои не собрались: куски перестали идти 0,15 с — сказать Mac, каких нет
    if (!wallIn.done && wallIn.cnt && haveSession && t - wallIn.last > 150 * MS && t - wallIn.asked > 150 * MS && t - wallIn.first < 10000 * MS) wallAck();
    // Mac молчит дольше секунды (Wi-Fi пропал) — на застывшем кадре плашка; пакеты пошли — убрать
    bool macSilent = haveSession && screen == Screen::Video && lastFromMac && t > lastFromMac && t - lastFromMac > 1000 * MS;
    bool silent = macSilent;
    if (silent != bannerOn) {
      bannerOn = silent;
      if (silent) {
        setMacBanner();
        fprintf(stderr, "сеанс %04x: Mac молчит 1 с — плашка «нет связи»\n", session);
      } else {
        kms.setBanner("");
        if (haveSession) fprintf(stderr, "связь вернулась\n");
      }
    }
    if (haveSession && lastFromMac && t - lastFromMac > 5000 * MS) {
      haveSession = false;
      switchKeys = false;
      audioOff();
      fprintf(stderr, "сеанс %04x: Mac пропал (5 с тишины)\n", session);
      endPicture("Mac пропал");   // застывший кадр растворяется в обои
    }
    if (screen == Screen::Movie && movie && t - movieStateAt > 1000 * MS) {   // Mac знает, что видео живо (пакет мог потеряться)
      sendMovieState(movieSid, movieState, movieMedia, movieText);
      movieStateAt = t;
    }
    if (screen != Screen::Clock && screen != Screen::Paired) return;   // на мониторе картинка или код сопряжения
    if (screen == Screen::Clock && kms.active()) {
      time_t now = time(nullptr);
      tm tt{};
      localtime_r(&now, &tt);
      if (tt.tm_min != shownMinute) drawClock();
    }
    // без трансляции столько, сколько выбрано, — приглушить или выключить. Выключить — не раньше, чем картинка
    // растворится в обоях (0,35 с). t взят до showClock(), а screenSince — после: без проверки вычитание беззнаковых
    // давало огромное число, и монитор засыпал сразу, как Mac пропал (было)
    if (screen == Screen::Clock && !idleDone && idle.delay >= 0 && t > screenSince) {
      uint64_t wait = uint64_t(idle.delay) * 1000 * MS;
      if (!idle.dim) wait = std::max<uint64_t>(wait, 350 * MS);
      if (t - screenSince >= wait) idleNow("");
    }
    if (ddcOpen && ddc.dimFailed() && kms.active()) { fprintf(stderr, "без трансляции: приглушить не вышло — монитор выключается\n"); kms.setActive(false); }
  }

  // inputOnly — сеанс только мыши и клавиатуры (экран Mac выключен): монитор не будить, обои и часы остаются, отсчёт
  // «без трансляции» (приглушить или выключить) идёт дальше.
  void newSession(uint16_t s, bool inputOnly) {
    pair.on = false;
    // видео было у прошлого сеанса: стол Mac идёт на монитор — видео играет до его первого кадра и перетекает в него
    // (keepMovie); сеанс только мыши — видео уходит в заставку
    const bool keepMovie = !inputOnly && movie && movie->on() && (screen == Screen::Movie || movieUntilNext || (leavingUntil && leavingMovie));
    if (keepMovie) { movieUntilNext = true; fprintf(stderr, "видео %08x: играет до первого кадра стола Mac, потом перетечёт в него\n", movieSid); }
    else stopMovie("новый сеанс", inputOnly);
    if (!inputOnly) {
      macSrc = ++srcGen;
      enterPicture(keepMovie, macSrc);   // монитор спал или приглушён — картинка Mac выйдет из темноты с первым кадром
      screen = Screen::Video;
    } else if (screen != Screen::Clock && !leavingUntil) {
      showClock();
    }
    session = s;
    haveSession = true;
    audio.reset();
    synced = false;
    needRecover = true;
    haveNewest = false;
    for (Slot& x : slots) { x.frame = UINT32_MAX; x.done = false; x.cnt = x.got = 0; }
    for (Missing& m : missing) m = Missing{};
    haveCursorSeq = false;
    ptr.release();
    lastDevs = 0;
    kms.setCursor(0, 0, false, 0, 0);
    haveN = haveJ = false; needJ.clear(); calmSeconds = 0; sessionStart = nowNs(); V0 = kms.lastVblank();
    dec.flush();
    if (!inputOnly) {
      if (ddcOpen) ddc.query(); else sendBrightness(0, false);   // Mac покажет ползунок, только если монитор отвечает
    }
    fprintf(stderr, "сеанс %04x: Mac на связи%s\n", s, inputOnly ? " (только мышь — монитор не трогаю)" : "");
  }

  // Мышь: каждая пачка событий — сразу Mac (пока сеанс); смена кнопок — ещё дважды, через 3 и 10 мс, тем же seq.
  void onMouse() {
    Mouse::Report r;
    while (mouse.read(r)) {
      if (!haveSession) continue;
      MouseMsg m{};
      head(m.h, MOUSE);
      m.seq = ++mouseSeq;
      auto c16 = [](int v) { return int16_t(v < -32768 ? -32768 : v > 32767 ? 32767 : v); };
      m.dx = c16(r.dx); m.dy = c16(r.dy); m.wheel = c16(r.wheel); m.hwheel = c16(r.hwheel);
      m.buttons = r.buttons;
      m.t = r.t;
      if (ptr.own()) {   // курсор ведём сами: Mac — готовое место и упор в край
        int ex = 0, ey = 0;
        if (r.dx || r.dy) ptr.move(r.dx, r.dy, r.t, gain, kms.logicalW(), kms.logicalH(), ex, ey);
        if (r.buttons != ptrButtons) ptr.snap();   // щелчок — там, где курсор виден
        m.flags = MOUSE_OWN;
        m.x = c16(ptr.x8()); m.y = c16(ptr.y8()); m.ex = c16(ex); m.ey = c16(ey);
      }
      ptrButtons = r.buttons;
      send(&m, sizeof m);
      st.mouse++;
      if (r.dx || r.dy) {
        sentMoves.push_back(Pointer::Sent{m.seq, r.dx, r.dy, r.t});
        while (sentMoves.size() > 64 || (sentMoves.size() > 1 && r.t > sentMoves.front().t + 300 * MS)) sentMoves.pop_front();
      }
      if (r.changed) {
        uint64_t t = nowNs();
        MouseMsg again = m;
        again.dx = again.dy = again.wheel = again.hwheel = 0;   // повтор — только кнопки (сдвиг уже учтён)
        again.ex = again.ey = 0;
        mouseRepeat.emplace_back(t + 3 * MS, again);
        mouseRepeat.emplace_back(t + 10 * MS, again);
      }
    }
  }
  // Клавиши: каждое событие — сразу Mac; нажатие и отпускание — ещё дважды, через 3 и 10 мс, тем же seq
  // (потерянное «отпущена» оставило бы клавишу зажатой). Повтор зажатой (value 2) — один раз.
  void onKeys(int fd) {
    std::vector<Keys::Event> ev;
    keys.read(fd, ev);
    uint64_t t = nowNs();
    for (const Keys::Event& e : ev) {
      if (switchKey(e, t)) continue;
      if (!haveSession) continue;
      KeyMsg k{};
      head(k.h, KEYS);
      k.seq = ++keySeq;
      k.code = e.code;
      k.value = e.value;
      k.flags = e.apple ? 1 : 0;
      k.t = e.t;
      send(&k, sizeof k);
      st.keys++;
      if (e.value != 2) { keyRepeat.emplace_back(t + 3 * MS, k); keyRepeat.emplace_back(t + 10 * MS, k); }
    }
  }
  // F2 и замочек: крышка MacBook закрыта (Mac сказал SWITCH_KEYS), на мониторе не видео — F2 зовёт на монитор стол Mac
  // (MAC_WANT: Mac включает «Монитор»), замочек просит Mac запереться и убрать свой стол (MAC_WANT, MAC_LOCK): на
  // мониторе заставка. У Magic Keyboard без Fn F2 — «яркость +»: ловится и она. Ушедшая на переключение клавиша
  // (нажатие, повтор, отпускание) никуда больше не идёт. true — съедена.
  bool switchKey(const Keys::Event& e, uint64_t t) {
    const bool f2 = e.code == KEY_F2 || e.code == KEY_BRIGHTNESSUP;
    const bool lock = e.code == KEY_SCREENLOCK;
    if (!f2 && !lock) return false;
    if (e.value != 1) {
      auto it = switchHeld.find(e.code);
      if (it == switchHeld.end()) return false;
      if (e.value == 0) switchHeld.erase(it);
      return true;
    }
    if (screen == Screen::Pairing || screen == Screen::Movie) return false;   // сопряжение; видео — клавиши плееру
    if (!haveSession || !switchKeys) {
      if (lock) fprintf(stderr, "замочек: сейчас обычная клавиша (крышка MacBook открыта)\n");   // видно, что код — его
      return false;
    }
    switchHeld.insert(e.code);
    if (lock) {
      { fprintf(stderr, "замочек — прошу Mac запереться%s\n", screen == Screen::Video ? " и убрать стол с монитора" : ""); macWant(MAC_LOCK, t); }
      return true;
    }
    if (screen == Screen::Video) { fprintf(stderr, "F2: стол Mac уже на мониторе\n"); return true; }
    fprintf(stderr, "F2 — стол Mac на монитор (прошу Mac)\n");
    macWant(MAC_DESK, t);
    return true;
  }
  void macWant(uint8_t what, uint64_t t) {   // трижды тем же номером: сейчас, через 3 и 10 мс
    MacWant w{};
    head(w.h, MAC_WANT);
    w.seq = ++macWantSeq;
    w.what = what;
    send(&w, sizeof w);
    macWantRepeat.emplace_back(t + 3 * MS, w);
    macWantRepeat.emplace_back(t + 10 * MS, w);
  }
  // Проверочная мышь (tools/pi mouse): строки «dx dy сколько [кнопки]» — столько пачек по 16 мс, «wait мс» — пауза.
  // Пачки идут тем же путём, что от настоящей мыши (Mouse::inject → onMouse), время — часы Pi в миг отдачи.
  void loadTestMouse(const char* path) {
    FILE* f = fopen(path, "r");
    if (!f) { fprintf(stderr, "проверочная мышь: нет %s\n", path); return; }
    uint64_t at = std::max(nowNs(), testMouse.empty() ? 0 : testMouse.back().first) + 16 * MS;
    char line[128];
    unsigned n = 0;
    while (fgets(line, sizeof line, f)) {
      int a = 0, b = 0, c = 0, d = 0;
      if (sscanf(line, " wait %d", &a) == 1) { at += uint64_t(std::max(a, 0)) * MS; continue; }
      int k = sscanf(line, "%d %d %d %d", &a, &b, &c, &d);
      if (k < 3) continue;
      for (int i = 0; i < c; i++, at += 16 * MS, n++) {
        Mouse::Report r;
        r.dx = a; r.dy = b; r.buttons = uint8_t(k >= 4 ? d : 0);
        testMouse.emplace_back(at, r);
      }
    }
    fclose(f);
    fprintf(stderr, "проверочная мышь: %u пачек, %.1f с\n", n, double(at - nowNs()) / 1e9);
  }
  void feedTestMouse(uint64_t now) {
    bool any = false;
    while (!testMouse.empty() && testMouse.front().first <= now) {
      Mouse::Report r = testMouse.front().second;
      testMouse.pop_front();
      r.t = now;
      r.changed = r.buttons != testButtons;
      testButtons = r.buttons;
      mouse.inject(r);
      any = true;
    }
    if (any) onMouse();
  }
  uint8_t testButtons = 0;
  void mouseRepeats(uint64_t t) {
    for (size_t i = 0; i < keyRepeat.size();)
      if (t >= keyRepeat[i].first) { send(&keyRepeat[i].second, sizeof(KeyMsg)); keyRepeat.erase(keyRepeat.begin() + long(i)); }
      else i++;
    for (size_t i = 0; i < mouseRepeat.size();)
      if (t >= mouseRepeat[i].first) { send(&mouseRepeat[i].second, sizeof(MouseMsg)); mouseRepeat.erase(mouseRepeat.begin() + long(i)); }
      else i++;
    for (size_t i = 0; i < macWantRepeat.size();)
      if (t >= macWantRepeat[i].first) { send(&macWantRepeat[i].second, sizeof(MacWant)); macWantRepeat.erase(macWantRepeat.begin() + long(i)); }
      else i++;
  }

  // Что подключено к Pi (мышь, клавиатуры) — Mac, для настроек: в начале сеанса, при перемене и раз в 5 с (пакет
  // мог потеряться).
  void tickDevices(uint64_t t, bool changed) {
    if (!haveSession || (!changed && lastDevs && t - lastDevs < 5000 * MS)) return;
    lastDevs = t;
    InputDevs m{};
    head(m.h, INPUT_DEVS);
    auto add = [&](uint8_t kind, const std::string& name, uint16_t bus, uint16_t vendor) {
      if (m.count >= MAX_INPUT_DEVS) return;
      InputDevEntry& d = m.dev[m.count++];
      d.kind = kind; d.bus = uint8_t(bus); d.vendor = vendor;
      size_t n = std::min(name.size(), sizeof d.name);
      while (n < name.size() && n > 0 && (uint8_t(name[n]) & 0xC0) == 0x80) n--;   // UTF-8 не резать посреди буквы
      memcpy(d.name, name.data(), n);
    };
    if (mouse.fd() >= 0) add(1, mouse.name(), mouse.bus(), mouse.vendor());
    for (const Keys::Device& d : keys.devices()) add(d.media ? 3 : 2, d.name, d.bus, d.vendor);
    send(&m, sizeof m);
  }

  void sendBrightness(int percent, bool ok) {
    Brightness b{};
    head(b.h, BRIGHTNESS);
    b.percent = uint8_t(percent);
    b.ok = ok ? 1 : 0;
    send(&b, sizeof b);
  }

  // Расшифрованное (или открытое) сообщение сеанса.
  void handle(const uint8_t* buf, ssize_t len, uint64_t t) {
    const Head* h = reinterpret_cast<const Head*>(buf);
    switch (h->type) {
      case PING: {
        if (len < ssize_t(sizeof(Ping))) return;
        Pong p{};
        p.h = Head{MAGIC, PONG, 0, h->session};
        p.t1 = reinterpret_cast<const Ping*>(buf)->t1;
        p.t2 = t;
        p.t3 = nowNs();
        send(&p, sizeof p);
        st.pings++;
        if (haveSession && h->session == session) lastFromMac = t;
        break;
      }
      case BYE:
        if (haveSession && h->session == session) {
          haveSession = false;
          switchKeys = false;
          audioOff();
          secure = false;
          hs.valid = false;
          fprintf(stderr, "сеанс %04x: Mac ушёл%s\n", session, (h->flags & 1) ? " (уснул)" : "");
          endPicture("Mac ушёл");   // картинка Mac растворяется в его обоях, въезжают часы
        }
        break;
      case WALL:
        if (haveSession && h->session == session) onWall(buf, len, t);
        break;
      case AUDIO: {
        if (!haveSession || h->session != session || len < ssize_t(sizeof(AudioMsg))) return;
        const AudioMsg* a = reinterpret_cast<const AudioMsg*>(buf);
        if (a->frames == 0 || a->frames > AUDIO_FRAMES || len < ssize_t(sizeof(AudioMsg) + a->frames * 6u)) return;
        if (!audio.running() && !audio.start()) return;
        std::vector<std::pair<uint32_t, uint16_t>> miss;
        audio.push(a->seq, buf + sizeof(AudioMsg), a->frames, t, miss);
        for (auto& r : miss) {
          AudioNack n{};
          head(n.h, AUDIO_NACK);
          n.first = r.first; n.count = r.second;
          send(&n, sizeof n);
        }
        break;
      }
      case MOVIE_OPEN: {
        if (!haveSession || h->session != session || len < ssize_t(sizeof(MovieOpen))) return;
        const MovieOpen* m = reinterpret_cast<const MovieOpen*>(buf);
        if (len < ssize_t(sizeof(MovieOpen) + m->len)) return;
        startMovie(m->sid, std::string(reinterpret_cast<const char*>(buf + sizeof(MovieOpen)), m->len),
                   Movie::Timeline{m->media, m->rate, m->at});
        break;
      }
      case MOVIE_TIME: {
        if (!haveSession || h->session != session || len < ssize_t(sizeof(MovieTime))) return;
        const MovieTime* m = reinterpret_cast<const MovieTime*>(buf);
        if (movie && movie->on() && m->sid == movieSid) movie->setTimeline(Movie::Timeline{m->media, m->rate, m->at});
        break;
      }
      case MOVIE_STOP: {
        if (!haveSession || h->session != session || len < ssize_t(sizeof(MovieStop))) return;
        const MovieStop* m = reinterpret_cast<const MovieStop*>(buf);
        if (m->sid == movieSid) stopMovie("Mac убрал видео", true);
        sendMovieState(m->sid, Movie::STOPPED, movieMedia, "");
        break;
      }
      case VIEW:
        if (haveSession && h->session == session && len >= ssize_t(sizeof(ViewMsg))) setRotation(reinterpret_cast<const ViewMsg*>(buf)->rotation);
        break;
      case IDLE: {
        if (!haveSession || h->session != session || len < ssize_t(sizeof(IdleMsg))) return;
        const IdleMsg* m = reinterpret_cast<const IdleMsg*>(buf);
        Idle n{m->dim != 0, std::clamp(int(m->percent), 0, 100), std::max(-1, int(m->delay))};
        if (n.dim != idle.dim || n.percent != idle.percent || n.delay != idle.delay) {
          idle = n;
          saveIdle();
          fprintf(stderr, "без трансляции: %s\n", idleText().c_str());
        }
        break;
      }
      case SWITCH_KEYS: {   // крышка MacBook закрыта — F1 и F2 переключают монитор (или снова обычные клавиши)
        if (!haveSession || h->session != session || len < ssize_t(sizeof(SwitchKeys))) return;
        const bool on = reinterpret_cast<const SwitchKeys*>(buf)->on != 0;
        if (on != switchKeys) {
          switchKeys = on;
          fprintf(stderr, on ? "F2 — стол Mac, замочек — заставка (крышка MacBook закрыта)\n" : "F2 и замочек — снова обычные клавиши\n");
        }
        break;
      }
      case POWER_OFF: {   // настройки Mac, «Выключить Малинку»: завершить систему — потом можно выдернуть из розетки
        if (!haveSession || h->session != session || len < ssize_t(sizeof(PowerOff)) || poweringOff) return;
        poweringOff = true;
        fprintf(stderr, "Mac просит выключить Малинку — systemctl poweroff\n");
        kms.setActive(false);   // монитор гаснет сразу: видно, что команда дошла
        char a0[] = "systemctl", a1[] = "poweroff";
        char* argv[] = {a0, a1, nullptr};
        pid_t pid;
        if (int e = posix_spawnp(&pid, "systemctl", nullptr, nullptr, argv, environ)) {
          fprintf(stderr, "выключить не вышло: %s\n", strerror(e));
          poweringOff = false;
          kms.setActive(true);
        }
        break;
      }
      case BRIGHTNESS: {
        if (!haveSession || h->session != session || len < ssize_t(sizeof(Brightness))) return;
        int p = reinterpret_cast<const Brightness*>(buf)->percent;
        if (ddcOpen) ddc.set(p); else sendBrightness(0, false);
        break;
      }
      case CURSOR: {
        if (!haveSession || h->session != session || len < ssize_t(sizeof(Cursor))) return;
        const Cursor* c = reinterpret_cast<const Cursor*>(buf);
        st.cursorPkts++;
        if (haveCursorSeq && int32_t(c->seq - cursorSeq) <= 0) return;   // старое (пакеты могли перепутаться)
        cursorSeq = c->seq;
        haveCursorSeq = true;
        gain = Pointer::Gain{c->speed / 1000.0, c->scale ? c->scale / 1000.0 : 1.0, (c->flags & CURSOR_ACCEL) != 0};
        macCur.visible = c->visible; macCur.shape = c->shape;
        if (c->flags & CURSOR_PI) {   // на нашем мониторе и его ведёт наша мышь — вести самим (место — в отдаче)
          if (!ptr.own())
            ptr.take(c->x, c->y, t, c->mouseSeq, sentMoves, gain, kms.logicalW(), kms.logicalH(), macCur.x, macCur.y);
          kms.setCursor(ptr.x(), ptr.y(), c->visible, c->shape, 0);
        } else {
          ptr.release();
          macCur.x = c->x; macCur.y = c->y;
          kms.setCursor(c->x, c->y, c->visible, c->shape, c->seq);
        }
        if (c->visible && !kms.hasShape(c->shape) && !shapeAsm.count(c->shape)) {
          uint64_t& asked = shapeAsked[c->shape];
          if (t - asked > 100 * MS) {
            asked = t;
            ShapeNeed n{};
            head(n.h, SHAPE_NEED);
            n.shape = c->shape;
            send(&n, sizeof n);
          }
        }
        break;
      }
      case SHAPE: {
        if (!haveSession || h->session != session || len < ssize_t(sizeof(Shape))) return;
        const Shape* sp = reinterpret_cast<const Shape*>(buf);
        if (kms.hasShape(sp->shape) || !sp->chunks || sp->chunk >= sp->chunks || sp->w > 256 || sp->hgt > 256) return;
        ShapeAsm& a = shapeAsm[sp->shape];
        if (a.chunks != sp->chunks || a.w != sp->w || a.h != sp->hgt) {
          a = ShapeAsm{sp->w, sp->hgt, sp->hotX, sp->hotY, sp->chunks, 0, {}, {}};
          a.data.assign(size_t(sp->w) * sp->hgt * 4, 0);
          a.have.assign(sp->chunks, 0);
        }
        size_t off = size_t(sp->chunk) * PAYLOAD, pl = size_t(len) - sizeof(Shape);
        if (a.have[sp->chunk] || off + pl > a.data.size()) return;
        memcpy(a.data.data() + off, buf + sizeof(Shape), pl);
        a.have[sp->chunk] = 1;
        if (++a.got == a.chunks) {
          kms.addShape(sp->shape, a.w, a.h, a.hotX, a.hotY, a.data.data());
          shapeAsm.erase(sp->shape);
          shapeAsked.erase(sp->shape);
        }
        break;
      }
      case VIDEO: {
        if (!haveSession || h->session != session || len < ssize_t(sizeof(Video))) return;
        lastFromMac = t;
        const Video* v = reinterpret_cast<const Video*>(buf);
        size_t pl = size_t(len) - sizeof(Video);
        if (!v->cnt || v->idx >= v->cnt || v->size > (16u << 20)) return;
        st.pkts++; st.bytes += size_t(len);
        Slot& s = slots[v->frame % RING];
        if (s.frame != v->frame) {
          if (s.frame != UINT32_MAX && int32_t(v->frame - s.frame) < 0) return;   // запоздалый пакет старого кадра
          s.frame = v->frame; s.cnt = v->cnt; s.got = 0; s.size = v->size;
          s.key = h->flags & KEY; s.refresh = h->flags & (KEY | REFRESH);
          s.done = false; s.first = t; s.complete = 0; s.nacks = 0; s.lastNack = 0; s.maxIdx = 0; s.capture = v->capture;
          s.buf.resize(v->size);
          s.have.assign(v->cnt, 0);
        }
        size_t off = size_t(v->idx) * PAYLOAD;
        if (h->flags & RETX) st.retx++;
        if (s.have[v->idx] || off + pl > s.size) return;
        memcpy(s.buf.data() + off, buf + sizeof(Video), pl);
        s.have[v->idx] = 1;
        s.last = t;
        if (v->idx > s.maxIdx) s.maxIdx = v->idx;
        if (++s.got == s.cnt) { s.complete = t; if (s.nacks) st.saved++; }
        if (!haveNewest || int32_t(v->frame - newest) > 0) { newest = v->frame; haveNewest = true; newestAt = t; }
        break;
      }
    }
  }

  // Кадры — в распаковщик строго по порядку. Кадр не собрался и после дозапросов — «потерян», дальше — с кадра
  // восстановления (REFRESH): битых кадров на экране не бывает.
  void pump() {
    if (!haveSession) return;
    for (;;) {
      if (!synced) {
        int best = -1;
        bool keyComing = false;   // опорный уже собирается — не просить второй
        for (uint32_t i = 0; i < RING; i++) {
          const Slot& s = slots[i];
          if (s.complete && !s.done && s.key && (best < 0 || int32_t(s.frame - slots[best].frame) > 0)) best = int(i);
          if (s.key && !s.complete && s.cnt && (s.nacks < NACK_TRIES || nowNs() - s.lastNack < 10 * MS)) keyComing = true;
        }
        if (best < 0) { if (haveNewest && !keyComing) recoverRequest(newest); return; }
        next = slots[best].frame;
        synced = true;
      }
      Slot& s = slots[next % RING];
      if (s.frame == next && s.complete && !s.done) { process(s); next++; continue; }
      if (!haveNewest || int32_t(newest - next) <= 0) {
        // новее ничего нет: кадр собирается или застрял (а экран стоит — новых не будет). Застрял — 100 мс без
        // единого его пакета: большой кадр по медленной сети идёт и дольше, пока пакеты приходят — он не потерян
        // (было: от первого пакета — на 40 Мбит/с кадр 750 КБ «терялся», а восстановление шло по кругу)
        if (s.frame == next && !s.complete && nowNs() - s.last > 100 * MS) skip(false);
        else return;
        continue;
      }
      // кадр новее уже пошёл: ждём дозапрошенное — после последнего дозапроса ещё 10 мс, потом «потерян»
      uint64_t t = nowNs();
      bool hopeless = s.frame == next ? (s.nacks >= NACK_TRIES && t - s.lastNack > 10 * MS)
                                      : (missing[next % RING].frame == next && missing[next % RING].nacks >= NACK_TRIES &&
                                         t - missing[next % RING].lastNack > 10 * MS);
      uint64_t since = s.frame == next ? s.last : newestAt;   // от последнего пришедшего пакета кадра
      bool far = newest - next >= RING / 2;
      if (far || hopeless || t - since > 60 * MS) { skip(far); continue; }
      return;
    }
  }

  void skip(bool far) {
    st.lost++;
    Times& t = times[next % RING];
    const Slot& s = slots[next % RING];
    t = Times{next, s.frame == next ? s.first : 0, 0, 0, 0, 0};
    report(next, LOST, 0);
    needRecover = true;
    recoverRequest(next);
    next = far ? newest - RING / 4 : next + 1;
  }

  void process(Slot& s) {
    s.done = true;
    int64_t n = 0;
    bool alone = true;
    if (s.capture) {
      n = haveN ? prevN + llround(double(int64_t(s.capture - prevCapture)) / kms.periodNs()) : 0;
      alone = !haveN || n - prevN >= ISOLATED_GAP;
      prevN = n; prevCapture = s.capture; haveN = true;
    }
    times[s.frame % RING] = Times{s.frame, s.first, s.complete, 0, 0, s.capture, n, !s.refresh && s.nacks == 0, alone};
    if (needRecover && !s.refresh) { st.waitKey++; report(s.frame, WAIT_RECOVER, 0); recoverRequest(s.frame); return; }
    if (needRecover && !s.key) st.refresh++;
    needRecover = false;
    st.frames++;
    std::vector<uint8_t> data;
    data.swap(s.buf);   // ячейка возьмёт новый буфер под следующий кадр
    data.resize(s.size);
    dec.decode(s.frame, std::move(data));
  }

  // Готовое из потока распаковки.
  void decoded() {
    uint64_t n;
    if (read(dec.eventFd(), &n, sizeof n) < 0) {}
    Decoder::Out o;
    while (dec.take(o)) {
      if (o.error) {
        st.errors++; needRecover = true; report(o.id, DECODE_ERROR, 0); recoverRequest(o.id);
        continue;
      }
      Times& t = times[o.id % RING];
      uint64_t target = 0;   // одиночный или J ещё не известно — сразу
      if (t.frame == o.id) {
        t.decoded = o.decodedNs;
        st.decode.push_back((t.decoded - t.complete) / 1e6);
        if (t.alone) st.alone++;
        else if (t.capture && V0) {
          // самое раннее обновление, к отдаче которого кадр готов, — его номер минус номер такта Mac
          int64_t ready = int64_t(std::ceil(double(int64_t(t.decoded + kms.leadNs - V0)) / kms.periodNs()));
          if (t.usual) needJ.emplace_back(t.decoded, ready - t.n);
          if (haveJ) {
            target = V0 + uint64_t(double(t.n + J) * kms.periodNs());
            if (ready > t.n + J) st.late++;
          }
        }
      }
      present(o.frame, o.id, target);
    }
  }

  // Кадр — в своё обновление по расписанию (displayTime + delay), отдача — за lead до обновления, вместе с курсором.
  void present(AVFrame* f, uint32_t id, uint64_t target) {
    kms.setVideo(f, id, target, macSrc);
  }

  // ── видео на экран (docs/VIDEO.md) ──
  void sendMovieState(uint32_t sid, uint8_t state, int64_t media, const std::string& text) {
    if (!haveSession) return;
    uint8_t b[sizeof(MovieState) + 200];
    MovieState* m = reinterpret_cast<MovieState*>(b);
    *m = MovieState{};
    head(m->h, MOVIE_STATE);
    m->sid = sid;
    m->state = state;
    m->media = media;
    size_t n = std::min<size_t>(text.size(), 200);
    while (n < text.size() && n > 0 && (uint8_t(text[n]) & 0xC0) == 0x80) n--;   // UTF-8 не резать посреди буквы
    m->len = uint8_t(n);
    memcpy(b + sizeof(MovieState), text.data(), n);
    send(b, sizeof(MovieState) + n);
  }
  // Mac прислал видео: монитор будится, обои растворяются в первом кадре. Повтор того же sid — только линия времени.
  void startMovie(uint32_t sid, const std::string& url, Movie::Timeline tl) {
    if (screen == Screen::Video) { sendMovieState(sid, Movie::ERROR, 0, "на мониторе идёт трансляция стола"); return; }
    if (movie && movie->on() && sid == movieSid) {
      movie->setTimeline(tl);
      sendMovieState(sid, movieState, movieMedia, movieText);
      return;
    }
    if (!movie) movie = std::make_shared<Movie>(kms.fd());
    movieUntilNext = false;   // прежнее видео (если уходило) сменит это: Movie::open его кончит
    movieSrc = ++srcGen;
    movieSid = sid;
    movieSeqStart = (movieSeq + 1) & 0x7FFFFFFFu;
    movieShown = false;
    movieState = Movie::OPENING;
    movieMedia = tl.media;
    movieText.clear();
    enterPicture(false, movieSrc);   // экран не трогаем, пока не готов первый кадр: с ним — из темноты (или из обоев)
    screen = Screen::Movie;
    fprintf(stderr, "видео %08x: %s (с %.3f с, скорость %.3f)\n", sid, url.c_str(), tl.media / 1e6, tl.rate / 1000.0);
    movie->open(sid, url, tl);
    // сеанс одной мыши яркость не спрашивает (монитор не будит), а под видео у Mac — ползунок яркости монитора
    if (ddcOpen) ddc.query(); else sendBrightness(0, false);
  }
  void stopMovie(const char* why, bool toClock) {
    if (movieUntilNext) { movieUntilNext = false; if (movie) movie->stop(); fprintf(stderr, "видео %08x: убрано — %s\n", movieSid, why); return; }
    if (!movie || !movie->on() || (leavingUntil && leavingMovie)) return;
    movieState = Movie::STOPPED;
    fprintf(stderr, "видео %08x: убрано — %s (опоздавших кадров %u)\n", movieSid, why, movie->late());
    if (toClock && screen == Screen::Movie) { leavePicture(true); return; }   // видео идёт, пока уходит в темноту
    movie->stop();
  }
  // Экран загорается картинкой (видео или трансляция): заставка ничего не делает, пока нет первого кадра, с ним — она
  // перетекает в картинку за 0,7 с, а подсветка приглушённого монитора поднимается в то же время (без вспышки
  // темноты — просьба пользователя). Монитор спал — проснётся в темноту (он и так был чёрный), картинка выйдет из неё.
  void enterPicture(bool keepMovie, uint32_t src) {
    // прежняя картинка ещё уходила и гасила подсветку (видео убрали — следом стол Mac: «Видео — на планшет», крышка) —
    // вернуть и её; было: стол шёл на 0 %, «возвращаю» ждало конца ухода (idleDone), а его уже не было
    const bool dimming = leavingUntil && leavingDim;
    // уходившее видео кончить (его уход в заставку отменён — иначе оно распаковывалось бы дальше, пока идёт стол);
    // keepMovie — играет до первого кадра новой картинки (movieUntilNext)
    if (leavingUntil && leavingMovie && !keepMovie && movie) movie->stop();
    leavingMovie = false;
    leavingUntil = 0;
    leavingDim = false;
    bool asleep = !kms.active() || kms.shadeLevel() > 0.5;
    if (asleep && kms.hasShade()) { kms.shade(1, 0); kms.shade(0, FADE, true); }
    else kms.shade(0, 0);
    restoreOnFrame = ddcOpen && (idleDone || dimming);
    if (dimming && ddcOpen) ddc.hold();   // подсветка гасла вместе с уходом — стоп; вверх — вместе с растворением
    if (!kms.active()) kms.setActive(true);
    if (ddcOpen) ddc.powerOn();   // выключен кнопкой — включить
    idleDone = false;
    kms.videoMode();
    kms.unlock(true, src);   // часы уходят сразу: картинка идёт (обои растворятся в её первом кадре, не в видео, что доигрывает)
  }
  // Первый кадр картинки готов (видео) или отдан экрану — подсветка вверх вместе с растворением.
  void firstFrame() {
    if (!restoreOnFrame) return;
    if (kms.fadeWaiting()) return;   // кадр не той картинки (видео доигрывает до стола) — подсветка ждёт растворения
    restoreOnFrame = false;
    // подсветка — вместе с растворением обоев в картинке: оно начинается, когда уйдут часы (Kms::unlock)
    const uint64_t t = nowNs(), at = kms.fadeStart();
    if (ddcOpen && at > t + 5 * MS) {
      restoreAt = at;
      fprintf(stderr, "яркость — вместе с растворением, через %.0f мс\n", (at - t) / 1e6);
    } else if (ddcOpen && kms.faceShown()) {
      restoreAt = t + 300 * MS;
      fprintf(stderr, "яркость — когда уйдут часы, через 300 мс\n");
    } else if (ddcOpen) ddc.restore();
  }
  // Картинка уходит (видео убрали, трансляция кончилась): перетекает в заставку за 0,7 с (видео идёт, пока не
  // растворится), «приглушить сразу» — подсветка гаснет в то же время; «выключить сразу» — картинка затухает в темноту
  // и монитор засыпает.
  void leavePicture(bool movieToo) {
    restoreOnFrame = false;
    restoreAt = 0;   // картинка уходит, не успев показаться, — яркость не поднимать
    leavingMovie = movieToo || movieUntilNext;   // видео ещё ждало стола — уходит в заставку вместе с ним
    movieUntilNext = false;
    leavingUntil = nowNs() + FADE + 30 * MS;
    const bool now0 = idle.delay == 0, dimNow = now0 && idle.dim && ddcOpen;
    leavingOff = now0 && !dimNow && kms.hasShade();
    leavingDim = dimNow;
    if (leavingOff) { kms.shade(1, FADE); return; }
    drawClock();
    kms.videoMode();
    kms.lock(true);
    if (dimNow) ddc.dim(idle.percent);
  }
  void leaveDone() {
    leavingUntil = 0;
    leavingDim = false;
    if (leavingMovie && movie) movie->stop();
    leavingMovie = false;
    // уже растворилась (или под темнотой) — только состояние; часы не перерисовывать: нарисованы в начале растворения,
    // а перерисовка (текст и тень — процессором) занимает больше такта монитора, и часы, что как раз выходят,
    // спотыкались (замер 25.11: пропуск обновления через 0,73 с — в 5 из 8 раз)
    showClock(false, false);
    if (idle.delay == 0) {
      idleDone = true;
      if (leavingOff || !(idle.dim && ddcOpen)) { kms.setActive(false); fprintf(stderr, "без трансляции сразу: монитор выключается\n"); }
      else fprintf(stderr, "без трансляции сразу: заставка приглушена\n");
    }
    leavingOff = false;
  }
  // Сеанс кончился: картинка (трансляция или видео) уходит в темноту и заставку.
  void endPicture(const char* why) {
    bool mv = movie && movie->on();
    if (mv) { movieState = Movie::STOPPED; fprintf(stderr, "видео %08x: убрано — %s\n", movieSid, why); }
    if (screen == Screen::Video || screen == Screen::Movie) leavePicture(mv);
    else { if (mv) movie->stop(); showClock(true); }
  }
  // События Movie — Mac (он передаст странице); ошибка — убрать видео самим.
  void movieEvents() {
    if (!movie) return;
    Movie::Event e;
    while (movie->takeEvent(e)) {
      if (e.sid != movieSid) continue;
      if (e.state != Movie::BUFFERING && e.state != Movie::PLAYING) { movieState = e.state; }
      movieMedia = e.media;
      movieText = e.text;
      sendMovieState(e.sid, e.state, e.media, e.text);
      movieStateAt = nowNs();
      if (e.state == Movie::BUFFERING) fprintf(stderr, "видео %08x: не успеваю (кадр %.3f с)\n", e.sid, e.media / 1e6);
      if (e.state == Movie::READY) firstFrame();   // кадр готов — подсветка трогается чуть раньше показа (DDC медленный)
      if (e.state == Movie::ERROR) stopMovie(e.text.c_str(), true);
    }
  }
  // Перед отдачей экрану: кадры видео, которым пора в ближайшие два обновления, — Kms (он выберет созревший).
  void feedMovie(uint64_t now) {
    // видео идёт: на экране оно, ждёт первого кадра стола (movieUntilNext) или уходит в заставку вместе со столом
    if (!movie || !movie->on() || (screen != Screen::Movie && !movieUntilNext && !(leavingUntil && leavingMovie))) return;
    const double period = kms.periodNs();
    const uint64_t until = kms.vblankFor(now) + uint64_t(2 * period);
    std::weak_ptr<Movie> w = movie;
    Movie::Pic p;
    while (movie->takeDue(now, until, period, p)) {
      int idx = p.idx;
      kms.setPicture(p.fb, p.w, p.h, p.full, MOVIE_ID | (++movieSeq & 0x7FFFFFFFu), p.target, [w, idx] {
        if (auto m = w.lock()) m->release(idx);
      }, movieSrc);
    }
  }

  void onShown(uint32_t id, uint64_t vblank) {
    if (id & MOVIE_ID) {   // кадр видео: первый на экране — Mac (страница уберёт картинку у себя)
      if (!movieShown && screen == Screen::Movie && (id & 0x7FFFFFFFu) >= movieSeqStart) {   // не кадр прежнего видео
        movieShown = true;
        movieState = Movie::SHOWN;
        sendMovieState(movieSid, Movie::SHOWN, movieMedia, "");
        movieStateAt = nowNs();
        fprintf(stderr, "видео %08x: первый кадр на экране\n", movieSid);
      }
      return;
    }
    st.shown++;
    if (lastVblank && vblank - lastVblank < 30 * MS) st.vblank.push_back((vblank - lastVblank) / 1e6);
    lastVblank = vblank;
    report(id, SHOWN, vblank);
  }

  // Перед отдачей экрану: курсор ведём сами — место к обновлению V (между отчётами мыши, pointer.h). Замер — от
  // последнего отчёта мыши до обновления, пока мышь движется.
  void cursorTick(uint64_t V) {
    if (!ptr.own()) return;
    uint64_t now = nowNs();
    if (haveSession && ptr.settle(now)) {   // мышь стоит, курсор доезжает — Mac тоже
      MouseMsg m{};
      head(m.h, MOUSE);
      m.seq = ++mouseSeq;
      m.buttons = ptrButtons;
      m.flags = MOUSE_OWN;
      m.t = now;
      m.x = int16_t(ptr.x8()); m.y = int16_t(ptr.y8());
      send(&m, sizeof m);
    }
    int x, y;
    ptr.at(V, x, y);
    kms.setCursor(x, y, macCur.visible, macCur.shape, 0);
    uint64_t r = ptr.lastReport();
    if (r && V > r && V - r < uint64_t(2.5 * ptr.stepNs())) st.ptrLag.push_back(double(V - r) / 1e6);
  }

  void onCursorShown(uint32_t seq, uint64_t latch, uint64_t vblank) {
    if (!seq) return;   // своё место (ведём сами) — Mac его не снимал
    st.cursor++;
    CursorShown c{};
    head(c.h, CURSOR_SHOWN);
    c.seq = seq; c.latch = latch; c.vblank = vblank;
    send(&c, sizeof c);
  }

  void audioOff() {
    if (!audio.running()) return;
    audio.stop();
    fprintf(stderr, "звук: выключен (сеанс кончился)\n");
  }

  // 4 раза в секунду: запас — Mac (подстроить часы своего звукового устройства под часы HDMI); раз в секунду — журнал.
  void audioTick(uint64_t now) {
    if (!audio.running() || now < audioNext) return;
    bool second = audioNext / (1000 * MS) != (audioNext + 250 * MS) / (1000 * MS);
    audioNext = now + 250 * MS;
    Audio::Stat s = audio.take();
    audioSec.played += s.played; audioSec.gaps += s.gaps; audioSec.late += s.late; audioSec.underruns += s.underruns;
    audioSec.skipped += s.skipped;
    if (s.active && haveSession) {
      AudioStat a{};
      head(a.h, AUDIO_STAT);
      a.fill = s.fill; a.delay = s.delay; a.played = s.played; a.gaps = s.gaps; a.late = s.late; a.underruns = s.underruns;
      send(&a, sizeof a);
    }
    if (second && (s.active || audioSec.played)) {
      fprintf(stderr, "звук: сыграно %.2f с, запас %.1f мс (цель %.1f), ALSA %.1f мс; дыр %u, поздних %u, опустошений %u, выброшено %u\n",
              audioSec.played / 48000.0, s.fill / 48.0, audio.target / 48.0, s.delay / 48.0, audioSec.gaps, audioSec.late,
              audioSec.underruns, audioSec.skipped);
      audioSec = {};
    }
  }


  void logSecond() {
    if (!st.pkts && !st.shown && !st.cursor && !st.pings) return;
    std::sort(st.decode.begin(), st.decode.end());
    double med = st.decode.empty() ? 0 : st.decode[st.decode.size() / 2];
    double mx = st.decode.empty() ? 0 : st.decode.back();
    tuneJ(nowNs());
    fprintf(stderr, "кадров %u (%.1f Мбит/с), показано %u, заменено %u, опоздало %u, сразу (одиночные) %u, J %lld; дозапросов %u, дослано пакетов %u, спасено кадров %u; "
            "потеряно %u, ждали восстановления %u, восстановлено LTR %u, ошибок %u, не прошли проверку %u; курсор: пакетов %u, отдач %u; "
            "распаковка %.2f / макс %.2f мс; шаг показа %.3f…%.3f мс; сверок часов %u; мышь %u, клавиш %u\n",
            st.frames, st.bytes * 8 / 1e6, st.shown, st.replaced, st.late, st.alone, (long long)J, st.nacks, st.retx, st.saved, st.lost, st.waitKey,
            st.refresh, st.errors, st.bad, st.cursorPkts, st.cursor, med, mx,
            st.vblank.empty() ? 0 : *std::min_element(st.vblank.begin(), st.vblank.end()),
            st.vblank.empty() ? 0 : *std::max_element(st.vblank.begin(), st.vblank.end()), st.pings, st.mouse, st.keys);
    if (!st.ptrLag.empty()) {
      std::sort(st.ptrLag.begin(), st.ptrLag.end());
      fprintf(stderr, "курсор ведёт Pi: обновлений %zu, от отчёта мыши до экрана %.1f / 95 %% %.1f мс (рисуется на %.1f мс назад)\n",
              st.ptrLag.size(), st.ptrLag[st.ptrLag.size() / 2], st.ptrLag[st.ptrLag.size() * 95 / 100], 1.25 * ptr.stepNs() / 1e6);
    }
    st = {};
  }
};

// Объявление в сети (Bonjour через avahi): _popkadisplay._udp, в TXT — версия, отпечаток ключа Pi, имя монитора.
// Пишется, только если поменялось (avahi подхватывает файл сам).
static void announce(const std::string& monitor, const crypto::Key& pub) {
  std::string m;
  for (char c : monitor) m += c == '&' ? std::string("&amp;") : c == '<' ? std::string("&lt;") : c == '>' ? std::string("&gt;") : std::string(1, c);
  std::ostringstream x;
  x << "<?xml version=\"1.0\" standalone='no'?>\n<!DOCTYPE service-group SYSTEM \"avahi-service.dtd\">\n"
    << "<!-- PopkaDisplay: приёмник второго монитора Mac (пишет popka-rx при запуске) -->\n"
    << "<service-group>\n  <name replace-wildcards=\"yes\">%h</name>\n  <service>\n    <type>_popkadisplay._udp</type>\n"
    << "    <port>" << PORT << "</port>\n    <txt-record>v=" << VERSION << "</txt-record>\n"
    << "    <txt-record>id=" << crypto::hex(pub.data(), 8) << "</txt-record>\n"
    << "    <txt-record>monitor=" << m << "</txt-record>\n  </service>\n</service-group>\n";
  const char* path = "/etc/avahi/services/popkadisplay.service";
  std::ifstream in(path);
  std::stringstream old;
  old << in.rdbuf();
  if (old.str() == x.str()) return;
  std::ofstream(path) << x.str();
  fprintf(stderr, "объявлен в сети: _popkadisplay._udp, id %s\n", crypto::hex(pub.data(), 8).c_str());
}

int main() {
  signal(SIGINT, [](int) { stopping = 1; });
  signal(SIGTERM, [](int) { stopping = 1; });
  signal(SIGUSR1, [](int) { shot = 1; });
  signal(SIGUSR2, [](int) { sleepNow = 1; });
  signal(SIGRTMIN + 1, [](int) { movieCmd = 1; });
  signal(SIGRTMIN + 2, [](int) { mouseCmd = 1; });
  ui::setLang(getenv("POPKA_LANG"));   // надписи на мониторе: английский, «ru» — русский (/etc/default/popka-rx)
  static Rx rx;
  if (!rx.kms.open() || !rx.dec.open()) return 1;
  {
    char hn[64] = {};
    gethostname(hn, sizeof hn - 1);
    rx.host = hn;
  }
  rx.me = crypto::identity(Rx::STATE_DIR);
  rx.paired.load(Rx::STATE_DIR);
  fprintf(stderr, "шифрование: ключ Pi %s…, сопряжённых Mac %zu\n", crypto::hex(rx.me.pub.data(), 4).c_str(), rx.paired.list.size());
  announce(rx.kms.monitor().name, rx.me.pub);
  rx.loadIdle();
  rx.loadRotation();
  fprintf(stderr, "без трансляции: %s\n", rx.idleText().c_str());
  fprintf(stderr, "надписи на мониторе: %s\n", ui::tr("English", "русский"));
  rx.ddcOpen = rx.ddc.open();
  fprintf(stderr, "яркость монитора (DDC/CI): %s\n", rx.ddcOpen ? rx.ddc.bus().c_str() : "шины нет");
  {   // обои с прошлого раза — сразу (до первого экрана), чтобы не мигнуть чёрным
    std::vector<uint8_t> d;
    wall::Image img;
    std::string err;
    uint64_t t0 = nowNs();
    if (wall::load(d) && wall::decode(d, img, err) && rx.kms.setWall(img.w, img.h, img.nv12.data()))
      fprintf(stderr, "обои: с диска, %dx%d, распакованы за %.0f мс\n", img.w, img.h, (nowNs() - t0) / 1e6);
    else fprintf(stderr, "обои: %s\n", err.empty() ? "ещё нет (пришлёт Mac)" : err.c_str());
  }
  rx.showClock();   // вместо консоли Linux — обои Mac и часы, пока Mac не пришёл
  if (const char* lead = getenv("POPKA_RX_LEAD_US")) rx.kms.leadNs = uint64_t(atoi(lead)) * 1000;
  rx.kms.onShown = [](uint32_t id, uint64_t t) { rx.onShown(id, t); };
  rx.kms.onCommit = [](uint32_t id, uint64_t t) {
    if (rx.movieUntilNext && !(id & Rx::MOVIE_ID)) { rx.movieUntilNext = false; rx.movieStopNow = true; }   // стол пошёл — видео кончить
    rx.firstFrame();
    if (!(id & Rx::MOVIE_ID) && rx.times[id % RING].frame == id) rx.times[id % RING].commit = t;
  };
  rx.kms.onReplaced = [](uint32_t id) {
    if (id & Rx::MOVIE_ID) return;
    rx.st.replaced++;
    rx.report(id, REPLACED, 0);
  };
  rx.kms.onCursorShown = [](uint32_t seq, uint64_t l, uint64_t v) { rx.onCursorShown(seq, l, v); };

  rx.sock = socket(AF_INET6, SOCK_DGRAM, 0);
  int zero = 0, big = 8 << 20;
  setsockopt(rx.sock, IPPROTO_IPV6, IPV6_V6ONLY, &zero, sizeof zero);
  if (setsockopt(rx.sock, SOL_SOCKET, SO_RCVBUFFORCE, &big, sizeof big)) setsockopt(rx.sock, SOL_SOCKET, SO_RCVBUF, &big, sizeof big);
  sockaddr_in6 a{};
  a.sin6_family = AF_INET6;
  a.sin6_port = htons(PORT);
  a.sin6_addr = in6addr_any;
  if (bind(rx.sock, reinterpret_cast<sockaddr*>(&a), sizeof a)) { perror("bind"); return 1; }
  fprintf(stderr, "жду Mac на UDP %u\n", PORT);

  // Показ — выше всех потоков службы (она SCHED_FIFO 20, его наследуют распаковщики, DDC): отдача экрану
  // за 2 мс до обновления не ждёт ни одного из них. Видео и обои распаковываются с обычным приоритетом (Movie::run,
  // startWallDecode); звук — 40, выше показа (audio.cpp).
  {
    sched_param sp{};
    sp.sched_priority = 30;
    if (pthread_setschedparam(pthread_self(), SCHED_FIFO, &sp)) fprintf(stderr, "показ: приоритет 30 не поставить\n");
  }
  // будильник отдачи экрану: за lead до каждого обновления монитора
  int tfd = timerfd_create(CLOCK_MONOTONIC, TFD_NONBLOCK | TFD_CLOEXEC);
  uint64_t armed = 0;
  fprintf(stderr, "отдача экрану — за %.1f мс до обновления\n", rx.kms.leadNs / 1e6);

  static uint8_t buf[2048];
  uint64_t nextLog = nowNs() + 1000 * MS;
  while (!stopping) {
    // будильник — заново только после срабатывания: перезавести его «на всякий случай» нельзя — если он уже сработал,
    // а цикл разбудил пакет, пересчёт решил бы, что эта отдача прошла, и срабатывание стёрлось бы (было: ~20 %
    // обновлений без отдачи, кадры «заменены свежим»)
    if (!armed) {
      uint64_t latchAt = rx.kms.nextLatch(nowNs());
      itimerspec its{};
      its.it_value.tv_sec = time_t(latchAt / 1000000000ull);
      its.it_value.tv_nsec = long(latchAt % 1000000000ull);
      timerfd_settime(tfd, TFD_TIMER_ABSTIME, &its, nullptr);
      armed = latchAt;
    }
    rx.mouse.tick(nowNs());
    rx.feedTestMouse(nowNs());
    rx.keys.tick(nowNs());
    bool devChanged = rx.mouse.takeChanged();
    if (rx.keys.takeChanged()) devChanged = true;
    pollfd p[20] = {{rx.sock, POLLIN, 0}, {rx.kms.fd(), POLLIN, 0}, {tfd, POLLIN, 0}, {rx.dec.eventFd(), POLLIN, 0},
                    {rx.mouse.fd(), POLLIN, 0}};
    nfds_t np = 5;
    const nfds_t KEYS0 = np;
    for (int kfd : rx.keys.fds()) if (np < 20) p[np++] = pollfd{kfd, POLLIN, 0};
    poll(p, np, 1);
    if (p[2].revents & POLLIN) {   // отдача — первым делом: её момент точный
      uint64_t n;
      if (read(tfd, &n, sizeof n) > 0) {
        rx.onMouse();   // отчёт мыши, уже пришедший, — в эту отдачу (иначе курсор недоезжал бы на шаг)
        uint64_t now = nowNs();
        rx.cursorTick(rx.kms.vblankFor(now));
        rx.feedMovie(now);
        rx.kms.latch(now);
      }
      armed = 0;
    }
    if (p[1].revents & POLLIN) rx.kms.handleEvents();
    if (p[3].revents & POLLIN) rx.decoded();
    if (p[4].revents & (POLLIN | POLLERR | POLLHUP)) rx.onMouse();   // мышь — сразу, до остального
    for (nfds_t i = KEYS0; i < np; i++) if (p[i].revents & (POLLIN | POLLERR | POLLHUP)) rx.onKeys(p[i].fd);
    if (rx.mouse.takeChanged() || rx.keys.takeChanged()) devChanged = true;   // выдернули — видно при чтении
    rx.tickDevices(nowNs(), devChanged);
    rx.mouseRepeats(nowNs());
    rx.kms.keepGrid(nowNs());
    rx.tickScreen(nowNs());
    if (sleepNow) {   // проверка: приглушить или выключить сейчас, Mac вернёт (docs/PI.md, «Без трансляции»)
      sleepNow = 0;
      if (rx.haveSession) fprintf(stderr, "идёт сеанс — «без трансляции» по команде не делаю\n");
      else rx.idleNow("по команде");
    }
    if (movieCmd) {   // проверка переходов без плеера: видео (файл или адрес) — как от Mac, «stop» — убрать (docs/PI.md)
      movieCmd = 0;
      std::string url;
      if (FILE* f = fopen("/run/popka-rx/movie", "r")) {
        char b[512] = {};
        if (fgets(b, sizeof b, f)) url = b;
        fclose(f);
      }
      while (!url.empty() && (url.back() == '\n' || url.back() == ' ')) url.pop_back();
      if (url.empty() || url == "stop") rx.stopMovie("проверка (tools/pi movie stop)", true);
      else rx.startMovie(0x7E570000u | (nowNs() / 1000000 & 0xFFFF), url, Movie::Timeline{0, 1000, nowNs() + 100 * MS});
    }
    if (mouseCmd) { mouseCmd = 0; rx.loadTestMouse("/run/popka-rx/mouse"); }
    if (shot) {
      shot = 0;
      mkdir("/run/popka-rx", 0700);
      uint32_t id = 0;
      // сначала во временный файл, потом — переименовать: PNG пишется 2–3 с, tools/pi shot забирал недописанный
      // (низ снимка выходил чёрным, на разную высоту — 24.11)
      if (rx.kms.shotUi("/run/popka-rx/screen.tmp") || rx.kms.shotLock("/run/popka-rx/screen.tmp")) {
        rename("/run/popka-rx/screen.tmp", "/run/popka-rx/screen.png");
        fprintf(stderr, "снимок экрана Pi: /run/popka-rx/screen.png\n");
      } else if (rx.kms.shotVideo("/run/popka-rx/frame.tmp", &id)) {
        rename("/run/popka-rx/frame.tmp", "/run/popka-rx/frame.nv12");
        fprintf(stderr, "снимок кадра Mac %u: /run/popka-rx/frame.nv12\n", id);
      }
      else fprintf(stderr, "снимка нет\n");
    }
    if (p[0].revents & POLLIN)
      for (int i = 0; i < 512; i++) {
        sockaddr_storage from;
        socklen_t fl = sizeof from;
        ssize_t n = recvfrom(rx.sock, buf, sizeof buf, MSG_DONTWAIT, reinterpret_cast<sockaddr*>(&from), &fl);
        if (n < 0) break;
        rx.onPacket(buf, n, from, fl, nowNs());
      }
    rx.movieEvents();
    rx.nacks();
    rx.pump();
    rx.audioTick(nowNs());
    if (nowNs() >= nextLog) { rx.logSecond(); nextLog += 1000 * MS; }
  }
  if (rx.ddcOpen) rx.ddc.close();
  fprintf(stderr, "выход\n");
  return 0;
}
