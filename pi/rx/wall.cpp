#include "wall.h"

extern "C" {
#include <libavcodec/avcodec.h>
#include <libavutil/frame.h>
#include <libavutil/pixfmt.h>
}
#include <cstdio>
#include <cstring>
#include <unistd.h>

namespace wall {

bool decode(const std::vector<uint8_t>& hevc, Image& out, std::string& err) {
  const AVCodec* c = avcodec_find_decoder(AV_CODEC_ID_HEVC);
  AVCodecContext* ctx = c ? avcodec_alloc_context3(c) : nullptr;
  AVPacket* pkt = av_packet_alloc();
  AVFrame* f = av_frame_alloc();
  bool ok = false;
  err.clear();
  if (!ctx || !pkt || !f) err = "нет распаковщика HEVC";
  else {
    ctx->thread_count = 1;
    if (avcodec_open2(ctx, c, nullptr) < 0) err = "распаковщик не открылся";
  }
  if (err.empty()) {
    std::vector<uint8_t> buf(hevc.size() + AV_INPUT_BUFFER_PADDING_SIZE, 0);
    memcpy(buf.data(), hevc.data(), hevc.size());
    pkt->data = buf.data();
    pkt->size = int(hevc.size());
    int r = avcodec_send_packet(ctx, pkt);
    if (r >= 0) avcodec_send_packet(ctx, nullptr);   // кадр один — сразу «больше не будет»
    if (r < 0 || avcodec_receive_frame(ctx, f) < 0) err = "кадр не распаковался";
    else if (f->format != AV_PIX_FMT_YUV420P && f->format != AV_PIX_FMT_YUVJ420P) err = "не 8-битный 4:2:0";
    else {
      const int w = f->width, h = f->height;
      out.w = w;
      out.h = h;
      out.nv12.resize(size_t(w) * h * 3 / 2);
      for (int y = 0; y < h; y++) memcpy(&out.nv12[size_t(y) * w], f->data[0] + size_t(y) * f->linesize[0], w);
      uint8_t* uv = &out.nv12[size_t(w) * h];
      for (int y = 0; y < h / 2; y++)
        for (int x = 0; x < w / 2; x++) {
          uv[size_t(y) * w + 2 * x] = f->data[1][size_t(y) * f->linesize[1] + x];
          uv[size_t(y) * w + 2 * x + 1] = f->data[2][size_t(y) * f->linesize[2] + x];
        }
      ok = true;
    }
  }
  av_frame_free(&f);
  av_packet_free(&pkt);
  avcodec_free_context(&ctx);
  return ok;
}

bool load(std::vector<uint8_t>& out) {
  FILE* fp = fopen(PATH, "rb");
  if (!fp) return false;
  fseek(fp, 0, SEEK_END);
  long n = ftell(fp);
  fseek(fp, 0, SEEK_SET);
  bool ok = n > 0 && n < (16 << 20);
  if (ok) { out.resize(size_t(n)); ok = fread(out.data(), 1, out.size(), fp) == out.size(); }
  fclose(fp);
  return ok;
}

bool save(const std::vector<uint8_t>& data) {
  std::string tmp = std::string(PATH) + ".tmp";
  FILE* fp = fopen(tmp.c_str(), "wb");
  if (!fp) return false;
  bool ok = fwrite(data.data(), 1, data.size(), fp) == data.size();
  ok = fflush(fp) == 0 && ok;
  if (ok) fsync(fileno(fp));
  fclose(fp);
  return ok && rename(tmp.c_str(), PATH) == 0;
}

}  // namespace wall
