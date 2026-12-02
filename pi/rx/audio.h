// Звук монитора (docs/AUDIO.md): куски PCM от Mac → очередь (запас против дрожания Wi-Fi) → свой поток пишет их в
// HDMI (ALSA, плагин hdmi: того выхода, к которому подключён монитор; S32_LE — 24 бита, сдвинутые влево) с темпом
// монитора. Дырка в кусках — тишина на кусок (дозапрос уже ушёл); запас кончился — тишина и набрать заново. Звука нет —
// поток пишет тишину: звук HDMI не прерывается, монитор не щёлкает при каждом звуке.
#pragma once
#include <atomic>
#include <cstdint>
#include <map>
#include <mutex>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#include "alsa_min.h"

class Audio {
 public:
  static constexpr int RATE = 48000, PERIOD = 240;   // кадров за запись в ALSA (5 мс)
  struct Stat { int fill = 0; unsigned delay = 0, played = 0, gaps = 0, late = 0, underruns = 0, skipped = 0; bool active = false; };

  bool start();                    // найти выход с монитором, открыть, запустить поток
  void stop();
  bool running() const { return pcm != nullptr; }
  const std::string& device() const { return dev; }
  // главный поток: кусок пришёл; в missing — какие куски дозапросить (дырка перед ним): (первый, сколько)
  void push(uint32_t seq, const uint8_t* s24, int frames, uint64_t now, std::vector<std::pair<uint32_t, uint16_t>>& missing);
  Stat take();                     // за отрезок — и сбросить
  void reset();                    // новый сеанс: очередь заново
  int target = 1920;               // запас, к которому стремимся, кадров (40 мс) — держит Mac подстройкой часов
                                   // (25 мс мало: Wi-Fi замирает на 50–150 мс — замер 24.11)

 private:
  void loop();
  int queuedLocked() const;

  snd_pcm_t* pcm = nullptr;
  std::string dev;
  std::thread th;
  std::atomic<bool> quit{false};
  std::mutex m;
  std::map<uint32_t, std::vector<int32_t>> blocks;   // номер → отсчёты (кадры × 2)
  std::vector<int32_t> cur;                          // кусок, который играется
  size_t curPos = 0;
  uint32_t next = 0, newest = 0;                     // какой кусок играть следующим; самый новый пришедший
  bool haveNext = false, haveNewest = false, priming = true;
  uint64_t lastPush = 0, failedAt = 0;
  // за отрезок
  int64_t fillSum = 0; unsigned fillN = 0, played = 0, gaps = 0, late = 0, underruns = 0, skipped = 0;
  std::atomic<unsigned> delayNow{0};
};
