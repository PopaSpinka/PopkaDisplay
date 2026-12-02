// Вывод на HDMI через KMS (atomic). Кадр распаковщика (DRM PRIME, NV12 «колонками») — основной слой, без копий;
// курсор — свой верхний слой (ARGB, формы присылает Mac). Отдача экрану — одна на обновление монитора, за lead
// до него: самый свежий кадр и самое свежее положение курсора вместе. Смена — только в обновление: разрывов нет.
#pragma once
#include <cstdint>
#include <deque>
#include <functional>
#include <map>
#include <string>
#include <vector>
#include <xf86drmMode.h>

#include "ui.h"

struct AVFrame;

struct Monitor {
  uint16_t w = 0, h = 0;
  uint32_t refreshUhz = 0;  // точная частота, мкГц: пиксели / (строка × кадр)
  uint16_t mmW = 0, mmH = 0;
  std::string name;
};

class Kms {
 public:
  ~Kms();
  bool open();
  int fd() const { return fd_; }
  const Monitor& monitor() const { return mon_; }
  // Монитор повёрнут (по часовой: 0, 90, 180, 270; docs/ROTATION.md). Всё, что приходит сюда, — курсор (место и
  // формы), экраны Pi, часы, плашка — в положении «как видит человек» (его размеры — logicalW/H); на монитор — с
  // поворотом. Кадры Mac уже повёрнуты на Mac. Формы курсора при смене — заново (Mac пришлёт).
  void setRotation(int deg);
  int rotation() const { return rot_; }
  int logicalW() const { return rot_ % 180 ? mon_.h : mon_.w; }
  int logicalH() const { return rot_ % 180 ? mon_.w : mon_.h; }
  double periodNs() const { return period_; }
  uint64_t lastVblank() const { return lastVblank_; }
  bool busy() const { return inFlight_; }

  // Кадр ждёт своего обновления: target — момент (часы Pi), не раньше которого его показать. На отдаче
  // показывается самый свежий из «созревших»; более старые созревшие — заменены (onReplaced). Кадр принадлежит Kms.
  // src — чья картинка (сеанс Mac, видео — номер даёт приёмник): первый кадр нового src сменяет на экране
  // кадр прежнего перетеканием за 0,7 с (прежний — своим слоем над новым, его прозрачность к нулю); кадры прежнего, что
  // ещё ждут показа, — прочь.
  void setVideo(AVFrame* f, uint32_t id, uint64_t target, uint32_t src = 0);
  // Готовая картинка в чужом буфере (видео на экран, docs/VIDEO.md: NV12 строками, буфер держит Movie): так же ждёт
  // своего target; full — цвет полным диапазоном. Сошла с экрана или заменена — rel() (буфер снова у хозяина).
  void setPicture(uint32_t fb, int w, int h, bool full, uint32_t id, uint64_t target, std::function<void()> rel, uint32_t src = 0);
  // Курсор: формы — по номеру (ARGB8888, альфа умножена), положение — горячей точки, в пикселях монитора.
  bool hasShape(uint32_t id) const { return shapes_.count(id) != 0; }
  bool addShape(uint32_t id, int w, int h, int hotX, int hotY, const uint8_t* argb);
  void setCursor(int x, int y, bool visible, uint32_t shape, uint32_t seq);

  // Свои экраны Pi (часы, код сопряжения): два буфера ARGB во весь монитор. uiBack() — свободный, в нём рисуем;
  // showUi() — отдать нарисованное экрану со следующей отдачей (вместо кадров Mac); videoMode() — снова кадры Mac
  // (экран Pi уходит с первым кадром).
  ui::Canvas uiBack();
  void showUi();
  void videoMode();
  bool inUi() const { return uiWant_ != 0; }
  // Снимок экрана Pi в PNG (tools/pi shot); false — на экране не экран Pi, а кадр Mac.
  bool shotUi(const char* path);
  // Кадр Mac, что сейчас на экране, — как его распаковал Pi: обычный NV12 (SAND128 «колонками» → строки), в файл.
  // Для сверки с распаковкой на Mac (docs/STREAM.md, «Чёткость»). Номер кадра — в id.
  bool shotVideo(const char* path, uint32_t* id);
  // Плашка «нет связи» поверх кадра Mac (свой слой между кадром и курсором): текст — показать, пусто — убрать.
  // Уходит с ближайшей отдачей; экран Pi (часы) её убирает сам.
  void setBanner(const std::string& title, const std::string& sub = "");
  // Экран «Mac нет» — обои Mac и часы на них (docs/PI.md, «Обои и часы»). Обои — NV12 строками (распакованы
  // программно, те же значения пикселей, что у кадров Mac); пока экран стоит — на основном слое. Растворение — слоем
  // «покров» поверх кадра Mac: его прозрачность меняется каждое обновление монитора. Часы — свой слой ARGB.
  bool setWall(int w, int h, const uint8_t* nv12);   // false — прежние обои ещё на экране, позже
  bool hasWall() const { return wallIdx_ >= 0; }
  ui::Canvas clockBack();                             // свободный буфер часов — рисовать в нём
  void showClockFace(int w, int h, int x, int y);     // нарисованное w×h — на слой часов, левый верх — x, y
  // Обои и часы: animate — кадр Mac растворяется в обои за 0,3 с, часы въезжают сверху за 0,18 с (с ближайшего
  // обновления); иначе — сразу. Кадры, что ещё ждут показа, — прочь.
  void lock(bool animate);
  // Новая картинка идёт: часы уходят за 0,3 с (faceNow — сразу, с ближайшего обновления: Mac на связи, кадр будет;
  // иначе — с первым кадром), обои растворяются в первом кадре за 0,7 с — не раньше, чем уйдут часы.
  // src — чьего кадра ждать (0 — любого): видео, что доигрывает до первого кадра стола Mac, обои не трогает.
  void unlock(bool faceNow = false, uint32_t src = 0);
  bool locked() const { return lockWant_; }
  // Когда обои начнут растворяться в картинке (часы Pi, нс; 0 — ещё не известно): подсветка — вместе с ними.
  uint64_t fadeStart() const { return coverAnim_.dur ? coverAnim_.start : 0; }
  bool fadeWaiting() const { return coverAnim_.dur && !coverAnim_.start; }   // обои ждут первого кадра
  bool shotLock(const char* path);   // снимок экрана «Mac нет» (обои и часы) в PNG — для проверки
  // Темнота поверх всего, кроме курсора (свой слой: чёрный с прозрачностью 0…1) — плавные входы из приглушённого или
  // спящего монитора и выходы в заставку (docs/VIDEO.md, «Переходы»). to — куда, dur — за сколько (0 — сразу);
  // withFrame — начать с первого кадра (видео или Mac), иначе — с ближайшего обновления. Слоя нет — ничего.
  void shade(double to, uint64_t durNs, bool withFrame = false);
  double shadeLevel() const { return shadeAnim_.to; }   // куда идёт (или где стоит)
  bool faceShown() const { return faceNow_ > 0.002; }   // часы с датой сейчас видны
  bool shadeSettled() const { return shadeAnim_.done(lastVblank_) && shadeNow_ == shadeAnim_.to; }
  bool hasShade() const { return shadePlane_ != 0; }
  // Монитор спит или проснулся (CRTC ACTIVE). После пробуждения сетка обновлений — новая.
  void setActive(bool on);
  bool active() const { return active_; }

  // Момент ближайшей отдачи (за lead до обновления) после now.
  uint64_t nextLatch(uint64_t now) const;
  // Обновление монитора, к которому уйдёт отдача, сделанная сейчас (now).
  uint64_t vblankFor(uint64_t now) const;
  // Отдать экрану всё новое (кадр, курсор). false — нечего или прежняя отдача ещё не показана.
  bool latch(uint64_t now);
  void handleEvents();   // fd() готов к чтению
  void keepGrid(uint64_t now);   // давно не было отдач — спросить метку обновления (сетка будильника не уплывёт)

  std::function<void(uint32_t id, uint64_t commitNs)> onCommit;
  std::function<void(uint32_t id, uint64_t vblankNs)> onShown;
  std::function<void(uint32_t id)> onReplaced;
  std::function<void(uint32_t seq, uint64_t latchNs, uint64_t vblankNs)> onCursorShown;
  uint64_t leadNs = 2000000;

 private:
  // f — кадр распаковщика (fb — свой, удалить с ним); rel — чужой буфер (вернуть хозяину). w, h — размер картинки.
  struct Frame { AVFrame* f = nullptr; uint32_t fb = 0, id = 0, src = 0; uint64_t target = 0; int w = 0, h = 0; bool full = false;
                 std::function<void()> rel; };
  struct Shape { uint32_t fb = 0, handle = 0; int w = 0, h = 0, hotX = 0, hotY = 0; uint64_t used = 0; };
  struct Cursor { int x = 0, y = 0; bool visible = false; uint32_t shape = 0, seq = 0; };
  struct Argb { uint32_t fb = 0, handle = 0, pitch = 0; uint64_t size = 0; uint8_t* px = nullptr; int w = 0, h = 0; };
  int rot_ = 0;
  std::vector<uint8_t> uiTmp_, clockTmp_, bannerTmp_;   // нарисованное «как видит человек» — до поворота
  int bannerX_ = 0, bannerY_ = 0, bannerW_ = 0, bannerH_ = 0;   // место плашки на мониторе
  void toFb(int& x, int& y) const;
  void toFbRect(int& x, int& y, int& w, int& h) const;
  // sw×sh (как видит человек) → на монитор: повёрнутое — sh×sw при 90° и 270°
  void rotateInto(const uint8_t* src, int sw, int sh, int sstride, uint8_t* dst, int dstride) const;
  // Ход растворения: от from к to за dur, начало — обновление start (0 — с ближайшей отдачей; waitVideo — с первым
  // кадром Mac). Значение в обновление V: ease 0 — плавно в начале и в конце, 1 — быстро и мягкая остановка (OutCubic).
  struct Anim {
    double from = 0, to = 0;
    uint64_t start = 0, dur = 0;
    bool waitVideo = false;
    uint64_t delay = 0;   // начать на столько позже той отдачи (часы — когда картинка уже ушла)
    double at(uint64_t V, int ease) const;
    bool done(uint64_t V) const { return !dur || (start && V >= start + dur); }
  };
  static void flipped(int fd, unsigned seq, unsigned sec, unsigned usec, unsigned crtc, void* self);
  static void vblanked(int fd, unsigned seq, unsigned sec, unsigned usec, void* self);
  void release(Frame& s);
  uint32_t prop(uint32_t obj, uint32_t type, const char* name);
  bool enumValue(uint32_t propId, const char* name, uint64_t& v);
  uint64_t waitVblank();
  bool latchUi(uint64_t now);

  int fd_ = -1, crtcIndex_ = -1;
  uint32_t conn_ = 0, crtc_ = 0, plane_ = 0, cursorPlane_ = 0, modeBlob_ = 0;
  drmModeModeInfo mode_{};
  Monitor mon_;
  double period_ = 0;
  uint64_t lastVblank_ = 0;
  bool modeset_ = false, inFlight_ = false, vblankAsked_ = false;
  struct {
    uint32_t connCrtc, crtcMode, crtcActive;
    uint32_t fb, crtc, sx, sy, sw, sh, cx, cy, cw, ch, colorEnc, colorRange;
    uint32_t cFb, cCrtc, cSx, cSy, cSw, cSh, cCx, cCy, cCw, cCh, cZpos;
    uint32_t bFb, bCrtc, bSx, bSy, bSw, bSh, bCx, bCy, bCw, bCh, bZpos;
  } p_{};
  uint32_t bannerPlane_ = 0, coverPlane_ = 0, clockPlane_ = 0, shadePlane_ = 0, xfadePlane_ = 0;
  struct PlaneProps { uint32_t fb, crtc, sx, sy, sw, sh, cx, cy, cw, ch, zpos, alpha, colorEnc, colorRange; };
  PlaneProps cover_{}, face_{}, shade_{}, xfade_{};
  uint32_t cursorAlpha_ = 0;   // свойство «alpha» слоя курсора
  uint64_t coverZ_ = 0, faceZ_ = 0, shadeZ_ = 0, xfadeZ_ = 0;
  // Перетекание картинки в картинку (setVideo, src): прежний кадр — на слое xfade (над кадром, под покровом с обоями),
  // прозрачность 1 → 0. Сошёл со слоя — освободить после ближайшего обновления (xfDrop_).
  Frame xf_;
  std::vector<Frame> xfDrop_;
  Anim xfAnim_;
  uint32_t xfShown_ = 0;
  uint16_t xfShownA_ = 0;
  struct { unsigned steps = 0, gaps = 0; uint64_t first = 0, last = 0; } xfStat_;
  uint64_t coverAfterFace_ = 0;   // обои растворяются не раньше, чем через столько после начала ухода часов
  uint32_t waitSrc_ = 0;          // растворения «с первым кадром» ждут кадра этой картинки (0 — любой)
  Argb wall_[2], black_, clock_[2];   // обои (NV12 в буфере по строкам; w×h — картинка), чёрный 64×64, часы ×2
  int wallIdx_ = -1, clockBackIdx_ = 0;
  uint32_t clockWant_ = 0;
  int clockW_ = 0, clockH_ = 0, clockX_ = 0, clockY_ = 0;
  bool lockWant_ = false;
  Anim coverAnim_, faceAnim_, shadeAnim_;
  double shadeNow_ = 0;
  uint32_t shadeShown_ = 0;
  uint16_t shadeShownA_ = 0;
  // отдано экрану
  uint32_t primShown_ = 0, coverShown_ = 0, faceShown_ = 0;
  uint16_t coverShownA_ = 0, faceShownA_ = 0, cursorShownA_ = 0xFFFF;
  int faceShownY_ = 0;
  double coverNow_ = 0, faceNow_ = 0;   // значения в последней отдаче
  struct { unsigned steps = 0, gaps = 0; uint64_t first = 0, last = 0; bool logged = true; } fade_;   // замер растворения
  bool faceLogged_ = true;   // замер: часы вышли (lock)
  uint64_t faceFirst_ = 0;   // обновление, в котором часы стали видны
  struct { uint64_t last = 0; unsigned steps = 0, gaps = 0, moves = 0; int maxDy = 0; double shiftMs = 0; } faceStat_;   // замер хода часов
  std::vector<uint32_t> clockSrc_;   // часы, как нарисованы (без сдвига), clockW_ × clockH_ — для сдвига на доли пикселя
  int clockPhase_ = 0;               // в буфере clockWant_ — часы, сдвинутые вниз на clockPhase_/16 пикселя
  void shiftClock(int ph);
  uint32_t lockFb() const { return wallIdx_ >= 0 ? wall_[wallIdx_].fb : black_.fb; }
  void addPlane(drmModeAtomicReq* q, uint32_t plane, const PlaneProps& p, uint32_t fb, int sw, int sh, int x, int y, int w,
                int h, uint64_t z, uint16_t alpha, bool yuv, bool full = false);
  // Картинка sw×sh — вписать в монитор с полями (место и размер на экране).
  void fit(int sw, int sh, uint32_t& x, uint32_t& y, uint32_t& w, uint32_t& h) const;
  void planeProps(uint32_t plane, PlaneProps& p);
  void freeBuf(Argb& b);
  uint64_t bannerZ_ = 0;
  bool bannerWant_ = false, bannerShown_ = false;
  void addBanner(drmModeAtomicReq* q, bool on);
  uint64_t bt709_ = 0, limited_ = 0, fullRange_ = 0, cursorZ_ = 0;
  std::deque<Frame> queue_;      // распакованы, ждут своего обновления
  Frame pending_, onscreen_;
  std::map<uint32_t, Shape> shapes_;
  Cursor want_, shown_;          // какой нужен; какой отдан экрану
  bool cursorInFlight_ = false;
  uint32_t cursorSeqInFlight_ = 0;
  uint64_t latchNs_ = 0, useTick_ = 0;
  Argb ui_[2], banner_;
  int uiBackIdx_ = 0;
  uint32_t uiWant_ = 0, uiShown_ = 0;   // FB экрана Pi: нужен / на экране (0 — кадры Mac)
  bool active_ = true;
  bool dropOnscreenOnFlip_ = false;   // экран Pi отдан — кадр Mac освободить, когда он сойдёт с экрана
  bool makeArgb(Argb& b, int w, int h, uint32_t format = 0);
};
