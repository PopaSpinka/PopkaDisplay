#include "decoder.h"

extern "C" {
#include <libavcodec/avcodec.h>
#include <libavutil/hwcontext.h>
#include <libavutil/pixdesc.h>
}
#include <sys/eventfd.h>
#include <time.h>
#include <unistd.h>

#include <cstdio>

static AVPixelFormat pickDrmPrime(AVCodecContext*, const AVPixelFormat* f) {
  for (; *f != AV_PIX_FMT_NONE; f++)
    if (*f == AV_PIX_FMT_DRM_PRIME) return *f;
  fprintf(stderr, "decoder: распаковщик не предлагает DRM PRIME\n");
  return AV_PIX_FMT_NONE;
}

static uint64_t nowNs() {
  timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return uint64_t(ts.tv_sec) * 1000000000ull + uint64_t(ts.tv_nsec);
}

Decoder::~Decoder() {
  {
    std::lock_guard<std::mutex> g(m_);
    stop_ = true;
  }
  cv_.notify_all();
  if (th_.joinable()) th_.join();
  for (Out& o : out_) av_frame_free(&o.frame);
  av_packet_free(&pkt_);
  avcodec_free_context(&ctx_);
  av_buffer_unref(&hw_);
  if (efd_ >= 0) close(efd_);
}

bool Decoder::open() {
  const AVCodec* c = avcodec_find_decoder(AV_CODEC_ID_HEVC);
  if (!c) { fprintf(stderr, "decoder: нет HEVC\n"); return false; }
  ctx_ = avcodec_alloc_context3(c);
  if (av_hwdevice_ctx_create(&hw_, AV_HWDEVICE_TYPE_DRM, nullptr, nullptr, 0) < 0) {
    fprintf(stderr, "decoder: нет устройства DRM\n");
    return false;
  }
  ctx_->hw_device_ctx = av_buffer_ref(hw_);
  ctx_->get_format = pickDrmPrime;
  ctx_->flags |= AV_CODEC_FLAG_LOW_DELAY;
  ctx_->thread_count = 1;      // без очереди потоков: кадр — сразу
  ctx_->extra_hw_frames = 4;   // на экране, отдан экрану, ждёт отдачи — сверх опорных
  if (avcodec_open2(ctx_, c, nullptr) < 0) { fprintf(stderr, "decoder: не открыть\n"); return false; }
  pkt_ = av_packet_alloc();
  efd_ = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
  th_ = std::thread([this] { loop(); });
  return true;
}

void Decoder::decode(uint32_t id, std::vector<uint8_t>&& data) {
  {
    std::lock_guard<std::mutex> g(m_);
    in_.push_back(Job{id, std::move(data), false});
  }
  cv_.notify_one();
}

void Decoder::flush() {
  {
    std::lock_guard<std::mutex> g(m_);
    in_.clear();
    in_.push_back(Job{0, {}, true});
  }
  cv_.notify_one();
}

bool Decoder::take(Out& o) {
  std::lock_guard<std::mutex> g(m_);
  if (out_.empty()) return false;
  o = out_.front();
  out_.pop_front();
  return true;
}

void Decoder::loop() {
  for (;;) {
    Job j;
    {
      std::unique_lock<std::mutex> g(m_);
      cv_.wait(g, [this] { return stop_ || !in_.empty(); });
      if (stop_) return;
      j = std::move(in_.front());
      in_.pop_front();
    }
    std::deque<Out> done;
    if (j.flush) {
      avcodec_flush_buffers(ctx_);
    } else {
      pkt_->data = j.data.data();
      pkt_->size = int(j.data.size());
      pkt_->pts = pkt_->dts = j.id;
      int r = avcodec_send_packet(ctx_, pkt_);
      if (r < 0 && r != AVERROR(EAGAIN)) done.push_back(Out{j.id, nullptr, nowNs(), true});
      for (;;) {
        AVFrame* f = av_frame_alloc();
        if (avcodec_receive_frame(ctx_, f) < 0) { av_frame_free(&f); break; }
        if (f->format != AV_PIX_FMT_DRM_PRIME) {
          fprintf(stderr, "decoder: кадр не в видеопамяти (%s)\n", av_get_pix_fmt_name(AVPixelFormat(f->format)));
          av_frame_free(&f);
          done.push_back(Out{j.id, nullptr, nowNs(), true});
          continue;
        }
        done.push_back(Out{uint32_t(f->pts), f, nowNs(), false});
      }
    }
    if (done.empty()) continue;
    {
      std::lock_guard<std::mutex> g(m_);
      for (Out& o : done) out_.push_back(o);
    }
    uint64_t one = 1;
    if (write(efd_, &one, sizeof one) < 0) {}
  }
}
