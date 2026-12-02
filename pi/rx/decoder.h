// Аппаратная распаковка HEVC Pi 5 через libavcodec (ffmpeg Raspberry Pi OS, V4L2 stateless): кадр остаётся в
// видеопамяти (DRM PRIME) — его берёт KMS без копий. Распаковка — своим потоком: главный поток держит сеть и
// точный момент отдачи экрану, распаковка (~3–4 мс) его не задерживает.
#pragma once
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <mutex>
#include <thread>
#include <vector>

struct AVCodecContext;
struct AVBufferRef;
struct AVPacket;
struct AVFrame;

class Decoder {
 public:
  struct Out { uint32_t id; AVFrame* frame; uint64_t decodedNs; bool error; };
  ~Decoder();
  bool open();
  int eventFd() const { return efd_; }    // готов кадр или ошибка — читаемо
  void decode(uint32_t id, std::vector<uint8_t>&& data);
  void flush();                             // новый сеанс: забыть опорные
  bool take(Out& o);                        // готовое, по порядку

 private:
  void loop();
  AVCodecContext* ctx_ = nullptr;
  AVBufferRef* hw_ = nullptr;
  AVPacket* pkt_ = nullptr;
  int efd_ = -1;
  struct Job { uint32_t id; std::vector<uint8_t> data; bool flush; };
  std::mutex m_;
  std::condition_variable cv_;
  std::deque<Job> in_;
  std::deque<Out> out_;
  bool stop_ = false;
  std::thread th_;
};
