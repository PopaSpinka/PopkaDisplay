#include "audio.h"

#include <pthread.h>
#include <sched.h>
#include <time.h>

#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>

#include "proto.h"

static uint64_t monoNs() {
  timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return uint64_t(ts.tv_sec) * 1000000000ull + uint64_t(ts.tv_nsec);
}

// Выход HDMI, к которому подключён монитор со звуком: в ELD (что монитор сообщил о себе) есть имя монитора и хоть
// один звуковой формат (у vc4 на Pi 5 строки monitor_present нет).
static std::string findHdmi() {
  for (int card = 0; card < 2; card++) {
    std::ifstream f("/proc/asound/card" + std::to_string(card) + "/eld#0");
    std::string line, name;
    int sads = 0;
    while (std::getline(f, line)) {
      size_t tab = line.find('\t');
      if (tab == std::string::npos) continue;
      std::string key = line.substr(0, tab), val = line.substr(line.find_first_not_of('\t', tab) == std::string::npos ? line.size() : line.find_first_not_of('\t', tab));
      if (key == "monitor_name") name = val;
      if (key == "sad_count") sads = atoi(val.c_str());
    }
    if (!name.empty() && sads > 0) return "hdmi:CARD=vc4hdmi" + std::to_string(card) + ",DEV=0";
  }
  return "";
}

bool Audio::start() {
  if (pcm) return true;
  uint64_t now = monoNs();
  if (failedAt && now - failedAt < 5000000000ull) return false;   // не вышло — снова не раньше чем через 5 с
  failedAt = now;
  dev = findHdmi();
  if (dev.empty()) { fprintf(stderr, "звук: монитора со звуком на HDMI нет\n"); return false; }
  int e = snd_pcm_open(&pcm, dev.c_str(), SND_PCM_STREAM_PLAYBACK, 0);
  if (e < 0) { fprintf(stderr, "звук: %s не открыть: %s\n", dev.c_str(), snd_strerror(e)); pcm = nullptr; return false; }
  // 15 мс в буфере ALSA: меньше — поток не успевает при нагрузке, больше — лишняя задержка
  e = snd_pcm_set_params(pcm, SND_PCM_FORMAT_S32_LE, SND_PCM_ACCESS_RW_INTERLEAVED, 2, RATE, 0, 15000);
  if (e < 0) { fprintf(stderr, "звук: параметры: %s\n", snd_strerror(e)); snd_pcm_close(pcm); pcm = nullptr; return false; }
  snd_pcm_uframes_t buf = 0, per = 0;
  snd_pcm_get_params(pcm, &buf, &per);
  fprintf(stderr, "звук: %s, 48 кГц, 24 бита, буфер ALSA %lu кадров (%.1f мс), запись по %d\n", dev.c_str(), buf,
          buf * 1000.0 / RATE, PERIOD);
  quit = false;
  failedAt = 0;
  th = std::thread([this] { loop(); });
  return true;
}

void Audio::stop() {
  if (!pcm) return;
  quit = true;
  if (th.joinable()) th.join();
  snd_pcm_close(pcm);
  pcm = nullptr;
}

void Audio::reset() {
  std::lock_guard<std::mutex> g(m);
  blocks.clear(); cur.clear(); curPos = 0;
  haveNext = haveNewest = false;
  priming = true;
}

int Audio::queuedLocked() const {
  int n = int(cur.size() - curPos) / 2;
  for (auto& b : blocks) n += int(b.second.size() / 2);
  return n;
}

void Audio::push(uint32_t seq, const uint8_t* s24, int frames, uint64_t now, std::vector<std::pair<uint32_t, uint16_t>>& missing) {
  std::lock_guard<std::mutex> g(m);
  lastPush = now;
  if (haveNext && int32_t(seq - next) < 0) { late++; return; }   // его место уже сыграно (тишиной)
  if (haveNewest && int32_t(seq - newest) > 1) {                  // дырка: дозапросить (последние 32, не больше)
    uint32_t count = std::min<uint32_t>(seq - newest - 1, 32);
    missing.emplace_back(seq - count, uint16_t(count));
  }
  if (!haveNewest || int32_t(seq - newest) > 0) { newest = seq; haveNewest = true; }
  if (!haveNext) { next = seq; haveNext = true; }
  std::vector<int32_t>& b = blocks[seq];
  b.resize(size_t(frames) * 2);
  for (int i = 0; i < frames * 2; i++) {   // 24 бита little-endian → старшие 24 бита из 32
    const uint8_t* p = s24 + i * 3;
    b[i] = int32_t(uint32_t(p[0]) << 8 | uint32_t(p[1]) << 16 | uint32_t(p[2]) << 24);
  }
}

Audio::Stat Audio::take() {
  std::lock_guard<std::mutex> g(m);
  Stat s;
  s.fill = fillN ? int(fillSum / fillN) : queuedLocked();
  s.delay = delayNow;
  s.played = played; s.gaps = gaps; s.late = late; s.underruns = underruns; s.skipped = skipped;
  s.active = monoNs() - lastPush < 500000000ull;
  fillSum = 0; fillN = 0; played = gaps = late = underruns = skipped = 0;
  return s;
}

void Audio::loop() {
  sched_param sp{};
  sp.sched_priority = 40;   // звук не должен ждать сеть и картинку
  if (pthread_setschedparam(pthread_self(), SCHED_FIFO, &sp) != 0) fprintf(stderr, "звук: без приоритета реального времени\n");
  std::vector<int32_t> out(PERIOD * 2);
  while (!quit) {
    {
      std::lock_guard<std::mutex> g(m);
      bool active = monoNs() - lastPush < 500000000ull;
      if (priming && queuedLocked() >= target) priming = false;
      size_t pos = 0;
      if (!priming) {
        while (pos < out.size()) {
          if (curPos < cur.size()) {
            size_t n = std::min(cur.size() - curPos, out.size() - pos);
            memcpy(&out[pos], &cur[curPos], n * sizeof(int32_t));
            pos += n; curPos += n;
            continue;
          }
          auto it = blocks.find(next);
          if (it != blocks.end()) {
            cur = std::move(it->second); curPos = 0;
            blocks.erase(it);
            next++;
          } else if (!blocks.empty() && int32_t(blocks.rbegin()->first - next) > 0) {   // куска нет, а новее есть — тишина
            cur.assign(size_t(proto::AUDIO_FRAMES) * 2, 0); curPos = 0;
            gaps++;
            next++;
          } else {   // запас кончился — набрать заново
            if (active) underruns++;
            priming = true;
            break;
          }
        }
        played += unsigned(pos / 2);
      }
      std::fill(out.begin() + long(pos), out.end(), 0);
      int q = queuedLocked();
      // после затора (Wi-Fi стоял, потом всё сразу) запаса больше нужного на 50 мс — устаревшее выбросить: его время
      // уже прошло (на его месте играла тишина), а держать — звук так и шёл бы с этим опозданием
      while (q > target + RATE / 20 && !blocks.empty()) {
        q -= int(blocks.begin()->second.size() / 2);
        next = blocks.begin()->first + 1;
        blocks.erase(blocks.begin());
        skipped++;
      }
      if (active) { fillSum += q; fillN++; }
    }
    snd_pcm_sframes_t w = snd_pcm_writei(pcm, out.data(), PERIOD);
    if (w < 0) {
      fprintf(stderr, "звук: ALSA %s — восстанавливаю\n", snd_strerror(int(w)));
      snd_pcm_recover(pcm, int(w), 1);
    }
    snd_pcm_sframes_t d = 0;
    if (snd_pcm_delay(pcm, &d) == 0) delayNow = unsigned(std::max<snd_pcm_sframes_t>(0, d));
  }
}
