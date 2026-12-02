// Видео на экран (docs/VIDEO.md): Pi сам скачивает файл по адресу от Mac и распаковывает его процессором (libavformat,
// libavcodec: H.264, VP9, AV1, HEVC — до 1440p60 с запасом, замер в docs/RESEARCH.md), а показывает каждый кадр в тот
// миг, когда этот момент фильма слышен на Mac: линия времени приходит от Mac уже в часах Pi. Звук остаётся на Mac.
// Свой поток: чтение, распаковка, копия кадра в буфер экрана (YUV 4:2:0 строками, пул буферов DRM) — главный поток
// только отдаёт созревшие кадры Kms (takeDue) и возвращает отпущенные буферы (release).
#pragma once
#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

struct AVFrame;

class Movie {
 public:
  // В момент at (часы Pi, нс) слышен кадр media (мкс от начала фильма); rate — скорость в тысячных (1000 — обычная,
  // 0 — пауза или ожидание).
  struct Timeline { int64_t media = 0; int32_t rate = 0; uint64_t at = 0; };
  enum State : uint8_t { OPENING = 1, READY = 2, SHOWN = 3, BUFFERING = 4, PLAYING = 5, ERROR = 6, ENDED = 7, STOPPED = 8 };
  struct Event { uint32_t sid = 0; State state = OPENING; int64_t media = 0; std::string text; };
  // Готовый кадр: буфер экрана (fb из пула), его номер в пуле, время кадра в фильме, когда показать (часы Pi).
  struct Pic { uint32_t fb = 0; int w = 0, h = 0, idx = -1; int64_t pts = 0; uint64_t target = 0; bool full = false; };

  explicit Movie(int drmFd);
  ~Movie();
  void open(uint32_t sid, const std::string& url, Timeline tl);
  void setTimeline(Timeline tl);
  void stop();
  uint32_t sid() const { return sid_; }
  bool on() const { return on_; }
  int eventFd() const { return efd_; }
  bool takeEvent(Event& e);
  // Кадр, которому пора: показать до until (часы Pi). Опоздавшие (раньше now − период) — прочь. Главный поток.
  bool takeDue(uint64_t now, uint64_t until, double periodNs, Pic& p);
  // Kms отпустил буфер — снова свободен. Любой поток.
  void release(int idx);
  // Сколько кадров опоздало и выброшено с начала (для журнала).
  unsigned late() const { return late_; }

 private:
  struct Buf { uint32_t handle = 0, pitch = 0, fb = 0; uint64_t size = 0; uint8_t* px = nullptr; int w = 0, h = 0;
               uint32_t fourcc = 0; bool busy = false, stale = false; };
  void run(uint32_t sid, std::string url);
  void event(uint32_t sid, State s, int64_t media, const std::string& text = "");
  int64_t mediaAt(const Timeline& tl, uint64_t t) const;
  int getBuf(int w, int h, uint32_t fourcc);   // свободный буфер нужного размера (ждёт, если все заняты); −1 — стоп
  bool fill(Buf& b, const AVFrame* f);
  void freeBuf(Buf& b);
  void clearReady();

  int fd_ = -1, efd_ = -1;
  std::thread th_;
  std::atomic<bool> abort_{false};
  bool on_ = false;
  uint32_t sid_ = 0;
  std::mutex m_;
  std::condition_variable cv_;
  Timeline tl_;
  bool seek_ = false;          // линия времени прыгнула — перемотать
  bool still_ = false;         // на паузе показать один кадр (после открытия или перемотки)
  std::deque<Pic> ready_;      // распакованы и скопированы, ждут своего мига
  std::vector<Buf> bufs_;
  std::deque<Event> events_;
  std::atomic<unsigned> late_{0};
};
