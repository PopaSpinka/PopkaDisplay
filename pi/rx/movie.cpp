#include "movie.h"

extern "C" {
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/pixdesc.h>
}
#include <drm_fourcc.h>
#include <pthread.h>
#include <sched.h>
#include <sys/eventfd.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#include <xf86drm.h>
#include <xf86drmMode.h>

#include <chrono>
#include <cstdio>
#include <cstring>

static uint64_t nowNs() {
  timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return uint64_t(ts.tv_sec) * 1000000000ull + uint64_t(ts.tv_nsec);
}

static constexpr size_t AHEAD = 4;    // распаковано и скопировано наперёд, кадров
static constexpr int POOL = 10;       // буферов экрана: наперёд + очередь Kms + отдаётся + на экране
static constexpr int64_t US = 1;

Movie::Movie(int drmFd) : fd_(drmFd) {
  efd_ = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
  bufs_.reserve(POOL * 3);   // вектор не переезжает: поток распаковки пишет в буфер вне блокировки
}

Movie::~Movie() {
  stop();
  for (Buf& b : bufs_) freeBuf(b);
  if (efd_ >= 0) close(efd_);
}

void Movie::open(uint32_t sid, const std::string& url, Timeline tl) {
  stop();
  {
    std::lock_guard<std::mutex> g(m_);
    tl_ = tl;
    seek_ = false;
    still_ = true;
  }
  abort_ = false;
  late_ = 0;
  sid_ = sid;
  on_ = true;
  th_ = std::thread(&Movie::run, this, sid, url);
}

void Movie::stop() {
  if (!on_ && !th_.joinable()) return;
  abort_ = true;
  cv_.notify_all();
  if (th_.joinable()) th_.join();
  on_ = false;
  clearReady();
}

void Movie::clearReady() {
  std::lock_guard<std::mutex> g(m_);
  for (Pic& p : ready_) bufs_[size_t(p.idx)].busy = false;
  ready_.clear();
  cv_.notify_all();
}

int64_t Movie::mediaAt(const Timeline& tl, uint64_t t) const {
  if (tl.rate <= 0) return tl.media;
  return tl.media + (int64_t(t) - int64_t(tl.at)) / 1000 * tl.rate / 1000;   // нс → мкс, × скорость
}

void Movie::setTimeline(Timeline tl) {
  std::lock_guard<std::mutex> g(m_);
  uint64_t t = nowNs();
  int64_t was = mediaAt(tl_, t), will = mediaAt(tl, t);
  // прыжок больше 0,4 с — перемотка (и на паузе — показать кадр нового места)
  if (std::llabs(will - was) > 400000 * US) { seek_ = true; still_ = true; }
  tl_ = tl;
  cv_.notify_all();
}

void Movie::event(uint32_t sid, State s, int64_t media, const std::string& text) {
  {
    std::lock_guard<std::mutex> g(m_);
    events_.push_back(Event{sid, s, media, text});
  }
  uint64_t one = 1;
  if (write(efd_, &one, sizeof one) < 0) {}
}

bool Movie::takeEvent(Event& e) {
  std::lock_guard<std::mutex> g(m_);
  if (events_.empty()) {
    uint64_t n;
    while (read(efd_, &n, sizeof n) > 0) {}
    return false;
  }
  e = events_.front();
  events_.pop_front();
  return true;
}

bool Movie::takeDue(uint64_t now, uint64_t until, double periodNs, Pic& p) {
  std::lock_guard<std::mutex> g(m_);
  while (!ready_.empty()) {
    Pic& f = ready_.front();
    if (tl_.rate <= 0) {
      // пауза: один кадр — на месте media (последний не позже него); после него — ждать
      if (!still_) return false;
      if (ready_.size() > 1 && ready_[1].pts <= tl_.media + 1000) {
        bufs_[size_t(f.idx)].busy = false;
        ready_.pop_front();
        cv_.notify_all();
        continue;
      }
      if (f.pts > tl_.media + 50000 && ready_.size() < AHEAD) return false;   // нужный ещё не распакован
      p = f;
      p.target = now;
      ready_.pop_front();
      still_ = false;
      cv_.notify_all();
      return true;
    }
    uint64_t target = uint64_t(int64_t(tl_.at) + (f.pts - tl_.media) * 1000 * 1000 / tl_.rate);
    if (int64_t(target) < int64_t(now) - int64_t(periodNs)) {   // опоздал — прочь
      bufs_[size_t(f.idx)].busy = false;
      ready_.pop_front();
      late_++;
      cv_.notify_all();
      continue;
    }
    if (target > until) return false;
    p = f;
    p.target = target;
    ready_.pop_front();
    still_ = false;
    cv_.notify_all();
    return true;
  }
  return false;
}

void Movie::release(int idx) {
  std::lock_guard<std::mutex> g(m_);
  if (idx >= 0 && size_t(idx) < bufs_.size()) bufs_[size_t(idx)].busy = false;
  cv_.notify_all();
}

void Movie::freeBuf(Buf& b) {
  if (b.fb) drmModeRmFB(fd_, b.fb);
  if (b.px) munmap(b.px, b.size);
  if (b.handle) drmModeDestroyDumbBuffer(fd_, b.handle);
  b = Buf{};
}

// Свободный буфер экрана под кадр w×h (NV12 строками: яркость, под ней цвет парами). Нет — сделать (до POOL на
// размер); все заняты — ждать, пока Kms отпустит. Буферы другого размера (сменилось качество) — убрать, как освободятся.
int Movie::getBuf(int w, int h, uint32_t fourcc) {
  std::unique_lock<std::mutex> lk(m_);
  for (;;) {
    if (abort_ || seek_) return -1;
    int count = 0;
    for (size_t i = 0; i < bufs_.size(); i++) {
      Buf& b = bufs_[i];
      if (!b.fb) continue;
      if (b.w != w || b.h != h || b.fourcc != fourcc) { if (!b.busy) freeBuf(b); continue; }
      count++;
      if (!b.busy) { b.busy = true; return int(i); }
    }
    if (count < POOL) {
      size_t i = 0;
      while (i < bufs_.size() && bufs_[i].fb) i++;
      if (i == bufs_.size()) {
        if (bufs_.size() == bufs_.capacity()) { cv_.wait_for(lk, std::chrono::milliseconds(20)); continue; }
        bufs_.push_back(Buf{});
      }
      Buf& b = bufs_[i];
      if (drmModeCreateDumbBuffer(fd_, uint32_t(w), uint32_t(h * 3 / 2), 8, 0, &b.handle, &b.pitch, &b.size)) {
        perror("видео: буфер экрана");
        b = Buf{};
        return -1;
      }
      uint64_t off = 0;
      void* m = MAP_FAILED;
      if (!drmModeMapDumbBuffer(fd_, b.handle, &off)) m = mmap(nullptr, b.size, PROT_READ | PROT_WRITE, MAP_SHARED, fd_, off);
      if (m == MAP_FAILED) { perror("видео: mmap"); freeBuf(b); return -1; }
      b.px = static_cast<uint8_t*>(m);
      uint32_t handles[4] = {b.handle, b.handle}, pitches[4] = {b.pitch, b.pitch}, offsets[4] = {0, b.pitch * uint32_t(h)};
      if (drmModeAddFB2(fd_, uint32_t(w), uint32_t(h), fourcc, handles, pitches, offsets, &b.fb, 0)) {
        perror("видео: FB");
        freeBuf(b);
        return -1;
      }
      b.w = w;
      b.h = h;
      b.fourcc = fourcc;
      b.busy = true;
      return int(i);
    }
    cv_.wait_for(lk, std::chrono::milliseconds(20));
  }
}

// Кадр распаковщика → буфер экрана NV12. 8 бит: яркость строками, цвет — U и V парами; 10 бит — старшие 8.
bool Movie::fill(Buf& b, const AVFrame* f) {
  const int w = f->width, h = f->height, cw = (w + 1) / 2, ch = (h + 1) / 2;
  uint8_t* y0 = b.px;
  uint8_t* uv0 = b.px + size_t(b.pitch) * size_t(b.h);
  switch (f->format) {
    case AV_PIX_FMT_YUV420P:
    case AV_PIX_FMT_YUVJ420P:
      for (int y = 0; y < h; y++) memcpy(y0 + size_t(y) * b.pitch, f->data[0] + size_t(y) * size_t(f->linesize[0]), size_t(w));
      for (int y = 0; y < ch; y++) {
        const uint8_t* u = f->data[1] + size_t(y) * size_t(f->linesize[1]);
        const uint8_t* v = f->data[2] + size_t(y) * size_t(f->linesize[2]);
        uint8_t* d = uv0 + size_t(y) * b.pitch;
        for (int x = 0; x < cw; x++) { d[2 * x] = u[x]; d[2 * x + 1] = v[x]; }
      }
      return true;
    case AV_PIX_FMT_NV12:
      for (int y = 0; y < h; y++) memcpy(y0 + size_t(y) * b.pitch, f->data[0] + size_t(y) * size_t(f->linesize[0]), size_t(w));
      for (int y = 0; y < ch; y++) memcpy(uv0 + size_t(y) * b.pitch, f->data[1] + size_t(y) * size_t(f->linesize[1]), size_t(cw * 2));
      return true;
    case AV_PIX_FMT_YUV420P10LE:
      for (int y = 0; y < h; y++) {
        const uint16_t* s = reinterpret_cast<const uint16_t*>(f->data[0] + size_t(y) * size_t(f->linesize[0]));
        uint8_t* d = y0 + size_t(y) * b.pitch;
        for (int x = 0; x < w; x++) d[x] = uint8_t(s[x] >> 2);
      }
      for (int y = 0; y < ch; y++) {
        const uint16_t* u = reinterpret_cast<const uint16_t*>(f->data[1] + size_t(y) * size_t(f->linesize[1]));
        const uint16_t* v = reinterpret_cast<const uint16_t*>(f->data[2] + size_t(y) * size_t(f->linesize[2]));
        uint8_t* d = uv0 + size_t(y) * b.pitch;
        for (int x = 0; x < cw; x++) { d[2 * x] = uint8_t(u[x] >> 2); d[2 * x + 1] = uint8_t(v[x] >> 2); }
      }
      return true;
    default:
      return false;
  }
}

static int interruptCb(void* p) { return static_cast<std::atomic<bool>*>(p)->load() ? 1 : 0; }

void Movie::run(uint32_t sid, std::string url) {
  // Обычный приоритет, не реального времени: служба — SCHED_FIFO, и потоки распаковщика (их libavcodec создаёт от этого
  // потока — приоритет наследуют) делили процессор с показом кадров на равных — VP9 1080p занимал все 4 ядра, и
  // растворение теряло до 14 обновлений из 48 (журнал 29.11). Показ (главный поток) — выше всех, видео — в остаток.
  sched_param sp{};
  pthread_setschedparam(pthread_self(), SCHED_OTHER, &sp);
  event(sid, OPENING, 0);
  auto fail = [&](const char* what, int err) {
    if (abort_) return;
    char e[128] = "";
    if (err) av_strerror(err, e, sizeof e);
    fprintf(stderr, "видео %08x: %s%s%s\n", sid, what, err ? " — " : "", e);
    event(sid, ERROR, 0, std::string(what) + (err ? std::string(" — ") + e : std::string()));
  };
  AVFormatContext* fmt = avformat_alloc_context();
  fmt->interrupt_callback.callback = interruptCb;
  fmt->interrupt_callback.opaque = &abort_;
  // Живой поток PopkaTV с Mac (docs/VIDEO.md, «PopkaTV»): кадр приходит перед самым показом — открыть, не читая
  // наперёд 40 кадров ради частоты (у Matroska время грубое), и разжимать без задержки.
  const bool live = url.find("live=1") != std::string::npos;
  AVDictionary* o = nullptr;
  av_dict_set(&o, "rw_timeout", "15000000", 0);            // сеть молчит 15 с — ошибка
  if (live) av_dict_set(&o, "fpsprobesize", "0", 0);
  av_dict_set(&o, "reconnect", "1", 0);
  av_dict_set(&o, "reconnect_on_network_error", "1", 0);
  av_dict_set(&o, "reconnect_delay_max", "4", 0);
  uint64_t t0 = nowNs();
  int r = avformat_open_input(&fmt, url.c_str(), nullptr, &o);   // не вышло — fmt освобождён им самим
  av_dict_free(&o);
  if (r < 0) { fail("не открыть видео", r); return; }
  if ((r = avformat_find_stream_info(fmt, nullptr)) < 0) { fail("не разобрать видео", r); avformat_close_input(&fmt); return; }
  const AVCodec* codec = nullptr;
  int vs = av_find_best_stream(fmt, AVMEDIA_TYPE_VIDEO, -1, -1, &codec, 0);
  if (vs < 0 || !codec) { fail("в файле нет видео", vs < 0 ? vs : 0); avformat_close_input(&fmt); return; }
  for (unsigned i = 0; i < fmt->nb_streams; i++)
    if (int(i) != vs) fmt->streams[i]->discard = AVDISCARD_ALL;   // звук и прочее — не читать
  AVStream* st = fmt->streams[vs];
  AVCodecContext* c = avcodec_alloc_context3(codec);
  avcodec_parameters_to_context(c, st->codecpar);
  c->thread_count = 4;
  // потоки по кадрам держат 3 кадра в распаковщике (у 24 к/с — 125 мс): живому потоку — только по частям кадра
  c->thread_type = live ? FF_THREAD_SLICE : FF_THREAD_FRAME | FF_THREAD_SLICE;
  if (live) c->flags |= AV_CODEC_FLAG_LOW_DELAY;
  if ((r = avcodec_open2(c, codec, nullptr)) < 0) {
    fail("распаковщик не открылся", r);
    avcodec_free_context(&c);
    avformat_close_input(&fmt);
    return;
  }
  // начало потока — 0 фильма (у файлов); раздача кусков YouTube с Mac начинается с середины ролика, и время в ней —
  // уже время ролика (было: 534,9 с → 0, все кадры «опоздали», экран молчал)
  const bool mse = url.find("/mse/") != std::string::npos;
  const int64_t start = !mse && st->start_time != AV_NOPTS_VALUE ? st->start_time : 0;
  // Поток без перемотки (раздача кусков YouTube с Mac — уже с нужного места, docs/VIDEO.md «YouTube»): не перематывать
  // (было: av_seek_frame тянул поток до места указателя Cues из настоящего файла и висел) — распаковать и пропустить
  // кадры до нужного; большой прыжок — Mac откроет видео заново.
  const bool streamed = !fmt->pb || !(fmt->pb->seekable & AVIO_SEEKABLE_NORMAL);
  fprintf(stderr, "видео %08x: %s, %s %dx%d %s, открыто за %.0f мс%s\n", sid, fmt->iformat->name, codec->name, c->width,
          c->height, av_get_pix_fmt_name(c->pix_fmt) ? av_get_pix_fmt_name(c->pix_fmt) : "?", (nowNs() - t0) / 1e6,
          live ? ", живой поток" : streamed ? ", поток без перемотки" : "");
  AVPacket* pkt = av_packet_alloc();
  AVFrame* f = av_frame_alloc();
  bool eof = false, ended = false, needReady = true, buffering = false, badFormat = false;
  int64_t lastPts = INT64_MIN;
  unsigned frames = 0, late = 0, badRun = 0;   // late — опоздали к показу; badRun — ошибок распаковки подряд
  auto doSeek = [&](int64_t media) {
    if (streamed) {   // перемотать нельзя — кадры до нужного места пропускаются сами (опоздали)
      needReady = true;
      buffering = false;
      return;
    }
    int64_t ts = av_rescale_q(media, AVRational{1, 1000000}, st->time_base) + start;
    if (av_seek_frame(fmt, vs, ts, AVSEEK_FLAG_BACKWARD) < 0) av_seek_frame(fmt, -1, media, AVSEEK_FLAG_BACKWARD);
    avcodec_flush_buffers(c);
    eof = ended = false;
    needReady = true;
    buffering = false;
    lastPts = INT64_MIN;
    fprintf(stderr, "видео %08x: перемотка на %.3f с\n", sid, media / 1e6);
  };
  {
    std::unique_lock<std::mutex> lk(m_);
    int64_t want = mediaAt(tl_, nowNs());
    lk.unlock();
    if (want > 500000) doSeek(want);   // начать с того, что слышно сейчас
  }
  while (!abort_) {
    {
      std::unique_lock<std::mutex> lk(m_);
      if (seek_) {
        seek_ = false;
        int64_t want = mediaAt(tl_, nowNs());
        for (Pic& p : ready_) bufs_[size_t(p.idx)].busy = false;
        ready_.clear();
        lk.unlock();
        doSeek(want);
        continue;
      }
      // догнать: впереди не видно конца, а играет — проверить, не отстали ли настолько, что надо прыгнуть
      if (ready_.size() >= AHEAD || ended || badFormat) { cv_.wait_for(lk, std::chrono::milliseconds(5)); continue; }
      if (tl_.rate > 0 && ready_.empty() && !needReady && !buffering && lastPts != INT64_MIN &&
          lastPts < mediaAt(tl_, nowNs()) - 150000) {
        buffering = true;
        lk.unlock();
        event(sid, BUFFERING, lastPts);
        continue;
      }
    }
    r = avcodec_receive_frame(c, f);
    if (r == 0) {
      int64_t ts = f->best_effort_timestamp;
      int64_t pts = ts == AV_NOPTS_VALUE ? (lastPts == INT64_MIN ? 0 : lastPts + 16667)
                                         : av_rescale_q(ts - start, st->time_base, AVRational{1, 1000000});
      lastPts = pts;
      Timeline tl;
      { std::lock_guard<std::mutex> g(m_); tl = tl_; }
      int64_t now = mediaAt(tl, nowNs());
      // уже не успеть (играет — позже, чем слышно; пауза — далеко до нужного места) — не копировать
      if ((tl.rate > 0 && pts < now - 20000) || (tl.rate <= 0 && pts < now - 60000)) {
        if (!needReady && tl.rate > 0) late++;   // до первого кадра — догоняем «сейчас» нарочно, не считается
        av_frame_unref(f);
        continue;
      }
      uint32_t fourcc = DRM_FORMAT_NV12;
      int bw = (f->width + 1) & ~1, bh = (f->height + 1) & ~1;
      if (f->format != AV_PIX_FMT_YUV420P && f->format != AV_PIX_FMT_YUVJ420P && f->format != AV_PIX_FMT_NV12 &&
          f->format != AV_PIX_FMT_YUV420P10LE) {
        const char* n = av_get_pix_fmt_name(AVPixelFormat(f->format));
        fail((std::string("формат кадра ") + (n ? n : "?") + " — показать не умею").c_str(), 0);
        badFormat = true;
        av_frame_unref(f);
        continue;
      }
      int idx = getBuf(bw, bh, fourcc);
      if (idx < 0) { av_frame_unref(f); continue; }   // стоп или перемотка
      Buf& b = bufs_[size_t(idx)];
      fill(b, f);
      bool full = f->color_range == AVCOL_RANGE_JPEG || f->format == AV_PIX_FMT_YUVJ420P;
      av_frame_unref(f);
      {
        std::lock_guard<std::mutex> g(m_);
        ready_.push_back(Pic{b.fb, bw, bh, idx, pts, 0, full});
      }
      frames++;
      badRun = 0;
      if (needReady) { needReady = false; event(sid, READY, pts); }
      if (buffering) { buffering = false; event(sid, PLAYING, pts); }
      continue;
    }
    if (r == AVERROR_EOF) {
      if (!ended) { ended = true; event(sid, ENDED, lastPts == INT64_MIN ? 0 : lastPts); fprintf(stderr, "видео %08x: конец файла, кадров %u\n", sid, frames); }
      continue;
    }
    if (r != AVERROR(EAGAIN)) {
      // испорченный кадр (у кусков YouTube бывает — «Invalid data found») — пропустить, видео дальше; подряд 60 — сдаться
      if (++badRun > 60) { fail("ошибка распаковки", r); break; }
      if (badRun == 1) { char e[96]; av_strerror(r, e, sizeof e); fprintf(stderr, "видео %08x: кадр не распаковался — %s, дальше\n", sid, e); }
      continue;
    }
    if (eof) continue;   // распаковщику отдано всё — ждём хвост
    r = av_read_frame(fmt, pkt);
    if (r < 0) {
      if (abort_) break;
      if (r == AVERROR(EAGAIN)) continue;
      if (r != AVERROR_EOF) fprintf(stderr, "видео %08x: чтение кончилось — %d\n", sid, r);
      eof = true;
      avcodec_send_packet(c, nullptr);
      continue;
    }
    if (pkt->stream_index == vs && avcodec_send_packet(c, pkt) < 0 && ++badRun == 1)
      fprintf(stderr, "видео %08x: кусок не принят распаковщиком — дальше\n", sid);
    av_packet_unref(pkt);
  }
  if (frames || late) fprintf(stderr, "видео %08x: кончено — распаковано к показу %u, опоздало %u\n", sid, frames, late);
  av_frame_free(&f);
  av_packet_free(&pkt);
  avcodec_free_context(&c);
  avformat_close_input(&fmt);
}
