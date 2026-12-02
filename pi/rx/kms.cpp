#include "kms.h"

extern "C" {
#include <libavutil/frame.h>
#include <libavutil/hwcontext_drm.h>
}
#include <drm_fourcc.h>

#include "gfx_min.h"
#include <fcntl.h>
#include <linux/dma-buf.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>
#include <xf86drm.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <vector>

static double hz(const drmModeModeInfo& m) { return m.clock * 1000.0 / (double(m.htotal) * m.vtotal); }

Kms::~Kms() {
  for (Frame& f : queue_) release(f);
  release(pending_);
  release(onscreen_);
  release(xf_);
  for (Frame& f : xfDrop_) release(f);
  for (Argb& b : ui_) freeBuf(b);
  for (Argb& b : wall_) freeBuf(b);
  for (Argb& b : clock_) freeBuf(b);
  freeBuf(black_);
  freeBuf(banner_);
  for (auto& [id, s] : shapes_) {
    drmModeRmFB(fd_, s.fb);
    drmModeDestroyDumbBuffer(fd_, s.handle);
  }
  if (fd_ >= 0) close(fd_);
}

uint32_t Kms::prop(uint32_t obj, uint32_t type, const char* name) {
  drmModeObjectProperties* ps = drmModeObjectGetProperties(fd_, obj, type);
  uint32_t id = 0;
  for (uint32_t i = 0; ps && i < ps->count_props && !id; i++) {
    drmModePropertyRes* r = drmModeGetProperty(fd_, ps->props[i]);
    if (r && !strcmp(r->name, name)) id = r->prop_id;
    drmModeFreeProperty(r);
  }
  drmModeFreeObjectProperties(ps);
  return id;
}

bool Kms::enumValue(uint32_t propId, const char* name, uint64_t& v) {
  drmModePropertyRes* r = drmModeGetProperty(fd_, propId);
  bool ok = false;
  for (int i = 0; r && i < r->count_enums; i++)
    if (!strcmp(r->enums[i].name, name)) { v = r->enums[i].value; ok = true; }
  drmModeFreeProperty(r);
  return ok;
}

static std::string edidName(int fd, uint32_t conn, uint32_t edidProp) {
  if (!edidProp) return "";
  drmModeObjectProperties* ps = drmModeObjectGetProperties(fd, conn, DRM_MODE_OBJECT_CONNECTOR);
  std::string name;
  for (uint32_t i = 0; ps && i < ps->count_props; i++) {
    if (ps->props[i] != edidProp || !ps->prop_values[i]) continue;
    drmModePropertyBlobRes* b = drmModeGetPropertyBlob(fd, ps->prop_values[i]);
    const uint8_t* e = b ? (const uint8_t*)b->data : nullptr;
    for (int d = 54; e && b->length >= 128 && d <= 108; d += 18)   // четыре описателя; 0xFC — имя монитора
      if (!e[d] && !e[d + 1] && e[d + 3] == 0xFC) {
        for (int k = 5; k < 18 && e[d + k] != '\n'; k++) name += char(e[d + k]);
        while (!name.empty() && name.back() == ' ') name.pop_back();
      }
    drmModeFreePropertyBlob(b);
  }
  drmModeFreeObjectProperties(ps);
  return name;
}

// Тип слоя и умеет ли он формат.
static uint64_t planeType(int fd, uint32_t plane) {
  uint64_t t = ~0ull;
  drmModeObjectProperties* ps = drmModeObjectGetProperties(fd, plane, DRM_MODE_OBJECT_PLANE);
  for (uint32_t q = 0; ps && q < ps->count_props; q++) {
    drmModePropertyRes* r = drmModeGetProperty(fd, ps->props[q]);
    if (r && !strcmp(r->name, "type")) t = ps->prop_values[q];
    drmModeFreeProperty(r);
  }
  drmModeFreeObjectProperties(ps);
  return t;
}

bool Kms::open() {
  char path[32];
  for (int n = 0; n < 4 && !conn_; n++) {
    snprintf(path, sizeof path, "/dev/dri/card%d", n);
    int fd = ::open(path, O_RDWR | O_CLOEXEC);
    if (fd < 0) continue;
    drmModeRes* res = drmModeGetResources(fd);
    for (int i = 0; res && i < res->count_connectors && !conn_; i++) {
      drmModeConnector* c = drmModeGetConnector(fd, res->connectors[i]);
      if (c && c->connection == DRM_MODE_CONNECTED && c->count_modes > 0) {
        fd_ = fd;
        conn_ = c->connector_id;
        // разрешение — родное (предпочтительное у монитора), частота — наибольшая при нём
        const drmModeModeInfo* best = &c->modes[0];
        for (int m = 0; m < c->count_modes; m++)
          if (c->modes[m].type & DRM_MODE_TYPE_PREFERRED) { best = &c->modes[m]; break; }
        for (int m = 0; m < c->count_modes; m++) {
          const drmModeModeInfo& x = c->modes[m];
          if (x.hdisplay == best->hdisplay && x.vdisplay == best->vdisplay && !(x.flags & DRM_MODE_FLAG_INTERLACE) &&
              hz(x) > hz(*best) + 0.001)
            best = &x;
        }
        mode_ = *best;
        period_ = 1e9 / hz(mode_);
        mon_.w = mode_.hdisplay;
        mon_.h = mode_.vdisplay;
        mon_.refreshUhz = uint32_t(hz(mode_) * 1e6 + 0.5);
        mon_.mmW = c->mmWidth;
        mon_.mmH = c->mmHeight;
        // CRTC: тот, что уже ведёт разъём, иначе первый возможный
        drmModeEncoder* enc = c->encoder_id ? drmModeGetEncoder(fd, c->encoder_id) : nullptr;
        crtc_ = enc ? enc->crtc_id : 0;
        if (!crtc_ && c->count_encoders) {
          drmModeEncoder* e = drmModeGetEncoder(fd, c->encoders[0]);
          for (int k = 0; e && k < res->count_crtcs && !crtc_; k++)
            if (e->possible_crtcs & (1u << k)) crtc_ = res->crtcs[k];
          drmModeFreeEncoder(e);
        }
        drmModeFreeEncoder(enc);
        for (int k = 0; k < res->count_crtcs; k++)
          if (res->crtcs[k] == crtc_) crtcIndex_ = k;
        drmSetClientCap(fd, DRM_CLIENT_CAP_UNIVERSAL_PLANES, 1);
        drmSetClientCap(fd, DRM_CLIENT_CAP_ATOMIC, 1);
        // слои: основной этого CRTC с NV12 — кадр; верхний (overlay) с ARGB8888 — курсор
        drmModePlaneRes* pr = drmModeGetPlaneResources(fd);
        for (uint32_t k = 0; pr && k < pr->count_planes; k++) {
          drmModePlane* pl = drmModeGetPlane(fd, pr->planes[k]);
          if (pl && crtcIndex_ >= 0 && (pl->possible_crtcs & (1u << crtcIndex_))) {
            bool nv12 = false, argb = false;
            for (uint32_t f = 0; f < pl->count_formats; f++) {
              nv12 |= pl->formats[f] == DRM_FORMAT_NV12;
              argb |= pl->formats[f] == DRM_FORMAT_ARGB8888;
            }
            uint64_t t = planeType(fd, pl->plane_id);
            if (!plane_ && nv12 && t == DRM_PLANE_TYPE_PRIMARY) plane_ = pl->plane_id;
            if (!cursorPlane_ && argb && (t == DRM_PLANE_TYPE_OVERLAY || t == DRM_PLANE_TYPE_CURSOR)) cursorPlane_ = pl->plane_id;
            else if (!bannerPlane_ && argb && t == DRM_PLANE_TYPE_OVERLAY && pl->plane_id != cursorPlane_) bannerPlane_ = pl->plane_id;
            else if (!coverPlane_ && nv12 && argb && t == DRM_PLANE_TYPE_OVERLAY) coverPlane_ = pl->plane_id;   // покров: обои или чёрный
            else if (!clockPlane_ && argb && t == DRM_PLANE_TYPE_OVERLAY) clockPlane_ = pl->plane_id;            // часы
            else if (!shadePlane_ && argb && t == DRM_PLANE_TYPE_OVERLAY) shadePlane_ = pl->plane_id;            // темнота
            else if (!xfadePlane_ && nv12 && t == DRM_PLANE_TYPE_OVERLAY) xfadePlane_ = pl->plane_id;            // прежняя картинка
          }
          drmModeFreePlane(pl);
        }
        drmModeFreePlaneResources(pr);
        mon_.name = edidName(fd, conn_, prop(conn_, DRM_MODE_OBJECT_CONNECTOR, "EDID"));
      }
      drmModeFreeConnector(c);
    }
    drmModeFreeResources(res);
    if (!conn_) close(fd);
  }
  if (!conn_ || !crtc_ || !plane_) {
    fprintf(stderr, "kms: нет монитора, CRTC или слоя NV12 (разъём %u, CRTC %u, слой %u)\n", conn_, crtc_, plane_);
    return false;
  }
  p_.connCrtc = prop(conn_, DRM_MODE_OBJECT_CONNECTOR, "CRTC_ID");
  p_.crtcMode = prop(crtc_, DRM_MODE_OBJECT_CRTC, "MODE_ID");
  p_.crtcActive = prop(crtc_, DRM_MODE_OBJECT_CRTC, "ACTIVE");
  const uint32_t P = DRM_MODE_OBJECT_PLANE;
  p_.fb = prop(plane_, P, "FB_ID");
  p_.crtc = prop(plane_, P, "CRTC_ID");
  p_.sx = prop(plane_, P, "SRC_X"); p_.sy = prop(plane_, P, "SRC_Y");
  p_.sw = prop(plane_, P, "SRC_W"); p_.sh = prop(plane_, P, "SRC_H");
  p_.cx = prop(plane_, P, "CRTC_X"); p_.cy = prop(plane_, P, "CRTC_Y");
  p_.cw = prop(plane_, P, "CRTC_W"); p_.ch = prop(plane_, P, "CRTC_H");
  p_.colorEnc = prop(plane_, P, "COLOR_ENCODING");
  p_.colorRange = prop(plane_, P, "COLOR_RANGE");
  if (p_.colorEnc && !enumValue(p_.colorEnc, "ITU-R BT.709 YCbCr", bt709_)) p_.colorEnc = 0;
  if (p_.colorRange && !enumValue(p_.colorRange, "YCbCr limited range", limited_)) p_.colorRange = 0;
  if (p_.colorRange) enumValue(p_.colorRange, "YCbCr full range", fullRange_);
  if (cursorPlane_) {
    p_.cFb = prop(cursorPlane_, P, "FB_ID");
    p_.cCrtc = prop(cursorPlane_, P, "CRTC_ID");
    p_.cSx = prop(cursorPlane_, P, "SRC_X"); p_.cSy = prop(cursorPlane_, P, "SRC_Y");
    p_.cSw = prop(cursorPlane_, P, "SRC_W"); p_.cSh = prop(cursorPlane_, P, "SRC_H");
    p_.cCx = prop(cursorPlane_, P, "CRTC_X"); p_.cCy = prop(cursorPlane_, P, "CRTC_Y");
    p_.cCw = prop(cursorPlane_, P, "CRTC_W"); p_.cCh = prop(cursorPlane_, P, "CRTC_H");
    p_.cZpos = prop(cursorPlane_, P, "zpos");
    if (drmModePropertyRes* z = p_.cZpos ? drmModeGetProperty(fd_, p_.cZpos) : nullptr) {   // курсор — выше всех
      if ((z->flags & DRM_MODE_PROP_RANGE) && z->count_values >= 2 && !(z->flags & DRM_MODE_PROP_IMMUTABLE)) cursorZ_ = z->values[1];
      else p_.cZpos = 0;   // неизменяемый (у основного слоя vc4 — 0…0): не трогать
      drmModeFreeProperty(z);
    }
  }
  if (bannerPlane_) {   // плашка «нет связи»: под курсором, над кадром
    p_.bFb = prop(bannerPlane_, P, "FB_ID"); p_.bCrtc = prop(bannerPlane_, P, "CRTC_ID");
    p_.bSx = prop(bannerPlane_, P, "SRC_X"); p_.bSy = prop(bannerPlane_, P, "SRC_Y");
    p_.bSw = prop(bannerPlane_, P, "SRC_W"); p_.bSh = prop(bannerPlane_, P, "SRC_H");
    p_.bCx = prop(bannerPlane_, P, "CRTC_X"); p_.bCy = prop(bannerPlane_, P, "CRTC_Y");
    p_.bCw = prop(bannerPlane_, P, "CRTC_W"); p_.bCh = prop(bannerPlane_, P, "CRTC_H");
    p_.bZpos = prop(bannerPlane_, P, "zpos");
    if (drmModePropertyRes* z = p_.bZpos ? drmModeGetProperty(fd_, p_.bZpos) : nullptr) {
      if ((z->flags & DRM_MODE_PROP_RANGE) && z->count_values >= 2 && !(z->flags & DRM_MODE_PROP_IMMUTABLE) && z->values[1] > 1)
        bannerZ_ = z->values[1] - 1;
      else p_.bZpos = 0;
      drmModeFreeProperty(z);
    }
  }
  if (cursorPlane_) cursorAlpha_ = prop(cursorPlane_, P, "alpha");
  // прежняя картинка, покров и часы: над кадром, под плашкой и курсором (zpos — снизу диапазона: кадр 0, прежняя
  // картинка 1, покров 2, часы 3, темнота 4)
  if (coverPlane_ && clockPlane_) {
    planeProps(coverPlane_, cover_);
    planeProps(clockPlane_, face_);
    if (xfadePlane_) planeProps(xfadePlane_, xfade_);
    if (drmModePropertyRes* z = cover_.zpos ? drmModeGetProperty(fd_, cover_.zpos) : nullptr) {
      if ((z->flags & DRM_MODE_PROP_RANGE) && z->count_values >= 2 && !(z->flags & DRM_MODE_PROP_IMMUTABLE) && z->values[1] >= z->values[0] + 5) {
        xfadeZ_ = z->values[0] + 1;
        coverZ_ = z->values[0] + 2;
        faceZ_ = z->values[0] + 3;
        shadeZ_ = z->values[0] + 4;   // темнота — над часами, под плашкой и курсором
      } else cover_.zpos = face_.zpos = 0;
      drmModeFreeProperty(z);
    }
    if (!cover_.zpos || !xfade_.zpos || !xfade_.alpha) xfadePlane_ = 0;   // без своего места и прозрачности — смена сразу
    if (!cover_.alpha || !face_.alpha) { fprintf(stderr, "kms: у слоёв нет прозрачности — обои и часы без растворения\n"); }
    if (shadePlane_) { planeProps(shadePlane_, shade_); if (!shade_.alpha || !cover_.zpos) shadePlane_ = 0; }
  } else {
    coverPlane_ = clockPlane_ = xfadePlane_ = 0;
    fprintf(stderr, "kms: свободных слоёв для обоев и часов нет\n");
  }
  if (drmModeCreatePropertyBlob(fd_, &mode_, sizeof mode_, &modeBlob_)) { perror("kms: режим"); return false; }
  if (!makeArgb(ui_[0], mode_.hdisplay, mode_.vdisplay) || !makeArgb(ui_[1], mode_.hdisplay, mode_.vdisplay)) return false;
  // плашка и часы — квадратом: повёрнутые (монитор висит вертикально) они в нём тоже помещаются
  if (bannerPlane_ && !makeArgb(banner_, mode_.vdisplay * 760 / 1440, mode_.vdisplay * 760 / 1440)) bannerPlane_ = 0;
  if (!makeArgb(black_, 64, 64)) return false;
  memset(black_.px, 0, black_.size);
  if (clockPlane_ && (!makeArgb(clock_[0], mode_.hdisplay / 2, mode_.hdisplay / 2, DRM_FORMAT_ARGB8888) ||
                      !makeArgb(clock_[1], mode_.hdisplay / 2, mode_.hdisplay / 2, DRM_FORMAT_ARGB8888)))
    clockPlane_ = 0;
  lastVblank_ = waitVblank();
  fprintf(stderr, "kms: %s, монитор «%s» %u×%u @ %.4f Гц, %u×%u мм; CRTC %u, слои: кадр %u, прежняя картинка %u, покров %u, часы %u, темнота %u, курсор %u%s\n", path,
          mon_.name.c_str(), mon_.w, mon_.h, mon_.refreshUhz / 1e6, mon_.mmW, mon_.mmH, crtc_, plane_, xfadePlane_, coverPlane_, clockPlane_, shadePlane_, cursorPlane_,
          p_.colorEnc && p_.colorRange ? ", BT.709 узкий" : ", цвет по умолчанию слоя");
  return true;
}

bool Kms::makeArgb(Argb& b, int w, int h, uint32_t format) {
  b.w = w;
  b.h = h;
  if (drmModeCreateDumbBuffer(fd_, w, h, 32, 0, &b.handle, &b.pitch, &b.size)) { perror("kms: буфер экрана"); return false; }
  uint64_t off = 0;
  if (drmModeMapDumbBuffer(fd_, b.handle, &off)) { perror("kms: map экрана"); return false; }
  void* m = mmap(nullptr, b.size, PROT_READ | PROT_WRITE, MAP_SHARED, fd_, off);
  if (m == MAP_FAILED) { perror("kms: mmap экрана"); return false; }
  b.px = static_cast<uint8_t*>(m);
  uint32_t handles[4] = {b.handle}, pitches[4] = {b.pitch}, offsets[4] = {};
  if (drmModeAddFB2(fd_, w, h, format ? format : DRM_FORMAT_XRGB8888, handles, pitches, offsets, &b.fb, 0)) { perror("kms: FB экрана"); return false; }
  return true;
}

void Kms::freeBuf(Argb& b) {
  if (b.fb) drmModeRmFB(fd_, b.fb);
  if (b.px) munmap(b.px, b.size);
  if (b.handle) drmModeDestroyDumbBuffer(fd_, b.handle);
  b = Argb{};
}

void Kms::planeProps(uint32_t plane, PlaneProps& p) {
  const uint32_t P = DRM_MODE_OBJECT_PLANE;
  p.fb = prop(plane, P, "FB_ID"); p.crtc = prop(plane, P, "CRTC_ID");
  p.sx = prop(plane, P, "SRC_X"); p.sy = prop(plane, P, "SRC_Y"); p.sw = prop(plane, P, "SRC_W"); p.sh = prop(plane, P, "SRC_H");
  p.cx = prop(plane, P, "CRTC_X"); p.cy = prop(plane, P, "CRTC_Y"); p.cw = prop(plane, P, "CRTC_W"); p.ch = prop(plane, P, "CRTC_H");
  p.zpos = prop(plane, P, "zpos");
  p.alpha = prop(plane, P, "alpha");
  p.colorEnc = prop(plane, P, "COLOR_ENCODING");
  p.colorRange = prop(plane, P, "COLOR_RANGE");
}

// Слой: fb (0 — убрать), источник sw×sh, на экране — x, y, w×h; yuv — цвет как у кадров Mac (BT.709 узкий).
void Kms::addPlane(drmModeAtomicReq* q, uint32_t plane, const PlaneProps& p, uint32_t fb, int sw, int sh, int x, int y, int w,
                   int h, uint64_t z, uint16_t alpha, bool yuv, bool full) {
  if (!fb) {
    drmModeAtomicAddProperty(q, plane, p.fb, 0);
    drmModeAtomicAddProperty(q, plane, p.crtc, 0);
    return;
  }
  drmModeAtomicAddProperty(q, plane, p.fb, fb);
  drmModeAtomicAddProperty(q, plane, p.crtc, crtc_);
  drmModeAtomicAddProperty(q, plane, p.sx, 0);
  drmModeAtomicAddProperty(q, plane, p.sy, 0);
  drmModeAtomicAddProperty(q, plane, p.sw, uint64_t(sw) << 16);
  drmModeAtomicAddProperty(q, plane, p.sh, uint64_t(sh) << 16);
  drmModeAtomicAddProperty(q, plane, p.cx, uint64_t(int64_t(x)));
  drmModeAtomicAddProperty(q, plane, p.cy, uint64_t(int64_t(y)));
  drmModeAtomicAddProperty(q, plane, p.cw, w);
  drmModeAtomicAddProperty(q, plane, p.ch, h);
  if (p.zpos) drmModeAtomicAddProperty(q, plane, p.zpos, z);
  if (p.alpha) drmModeAtomicAddProperty(q, plane, p.alpha, alpha);
  if (yuv && p.colorEnc && bt709_) drmModeAtomicAddProperty(q, plane, p.colorEnc, bt709_);
  if (yuv && p.colorRange && limited_) drmModeAtomicAddProperty(q, plane, p.colorRange, full && fullRange_ ? fullRange_ : limited_);
}

void Kms::fit(int sw, int sh, uint32_t& x, uint32_t& y, uint32_t& w, uint32_t& h) const {
  const uint32_t W = mode_.hdisplay, H = mode_.vdisplay;
  w = W;
  h = sw > 0 ? uint32_t(uint64_t(W) * uint32_t(sh) / uint32_t(sw)) : H;
  if (h > H) { h = H; w = sh > 0 ? uint32_t(uint64_t(H) * uint32_t(sw) / uint32_t(sh)) : W; }
  x = (W - w) / 2;
  y = (H - h) / 2;
}

double Kms::Anim::at(uint64_t V, int ease) const {
  if (!dur) return to;
  if (!start || V <= start) return from;
  double t = std::min(1.0, double(V - start) / double(dur));
  if (t >= 1) return to;
  double e = ease == 0 ? (t < 0.5 ? 4 * t * t * t : 1 - std::pow(-2 * t + 2, 3) / 2)   // плавно в начале и в конце
                       : 1 - std::pow(1 - t, 3);                                         // OutCubic
  return from + (to - from) * e;
}

bool Kms::setWall(int w, int h, const uint8_t* nv12) {
  int idx = wallIdx_ < 0 ? 0 : wallIdx_ ^ 1;
  Argb& b = wall_[idx];
  if (b.fb && (b.fb == primShown_ || b.fb == coverShown_)) return false;
  freeBuf(b);
  // NV12 строками: яркость h строк, под ней цвет h/2 строк — один буфер, шаг у обеих частей один
  if (drmModeCreateDumbBuffer(fd_, w, h * 3 / 2, 8, 0, &b.handle, &b.pitch, &b.size)) { perror("kms: буфер обоев"); return false; }
  uint64_t off = 0;
  if (drmModeMapDumbBuffer(fd_, b.handle, &off)) { perror("kms: map обоев"); freeBuf(b); return false; }
  void* m = mmap(nullptr, b.size, PROT_READ | PROT_WRITE, MAP_SHARED, fd_, off);
  if (m == MAP_FAILED) { perror("kms: mmap обоев"); b.px = nullptr; freeBuf(b); return false; }
  b.px = static_cast<uint8_t*>(m);
  for (int y = 0; y < h * 3 / 2; y++) memcpy(b.px + size_t(y) * b.pitch, nv12 + size_t(y) * w, w);
  uint32_t handles[4] = {b.handle, b.handle}, pitches[4] = {b.pitch, b.pitch}, offsets[4] = {0, b.pitch * uint32_t(h)};
  if (drmModeAddFB2(fd_, w, h, DRM_FORMAT_NV12, handles, pitches, offsets, &b.fb, 0)) { perror("kms: FB обоев"); freeBuf(b); return false; }
  b.w = w;
  b.h = h;
  wallIdx_ = idx;
  return true;
}

// ── поворот (docs/ROTATION.md): «как видит человек» → монитор ──
// Монитор повернули по часовой на 90° — Mac повернул кадр против часовой (FrameRotator): точка (x, y) человека — на
// мониторе (y, Lw−1−x); на 270° — (Lh−1−y, x); на 180° — (W−1−x, H−1−y). Lw, Lh — размеры «как видит человек».

void Kms::setRotation(int deg) {
  if (deg != 90 && deg != 180 && deg != 270) deg = 0;
  if (deg == rot_) return;
  rot_ = deg;
  for (auto& s : shapes_) { drmModeRmFB(fd_, s.second.fb); drmModeDestroyDumbBuffer(fd_, s.second.handle); }
  shapes_.clear();   // формы курсора — повёрнутыми, заново
  want_.visible = false;
}

void Kms::toFb(int& x, int& y) const {
  int lw = logicalW(), lh = logicalH(), X = x, Y = y;
  if (rot_ == 90) { x = Y; y = lw - 1 - X; }
  else if (rot_ == 270) { x = lh - 1 - Y; y = X; }
  else if (rot_ == 180) { x = mon_.w - 1 - X; y = mon_.h - 1 - Y; }
}

void Kms::toFbRect(int& x, int& y, int& w, int& h) const {
  int lw = logicalW(), lh = logicalH(), X = x, Y = y, W = w, H = h;
  if (rot_ == 90) { x = Y; y = lw - (X + W); w = H; h = W; }
  else if (rot_ == 270) { x = lh - (Y + H); y = X; w = H; h = W; }
  else if (rot_ == 180) { x = mon_.w - (X + W); y = mon_.h - (Y + H); }
}

void Kms::rotateInto(const uint8_t* src, int sw, int sh, int sstride, uint8_t* dst, int dstride) const {
  for (int y = 0; y < sh; y++) {
    const uint32_t* s = reinterpret_cast<const uint32_t*>(src + size_t(y) * sstride);
    for (int x = 0; x < sw; x++) {
      int dx = x, dy = y;
      if (rot_ == 90) { dx = y; dy = sw - 1 - x; }
      else if (rot_ == 270) { dx = sh - 1 - y; dy = x; }
      else if (rot_ == 180) { dx = sw - 1 - x; dy = sh - 1 - y; }
      reinterpret_cast<uint32_t*>(dst + size_t(dy) * dstride)[dx] = s[x];
    }
  }
}

ui::Canvas Kms::clockBack() {
  if (clock_[clockBackIdx_].fb == faceShown_ || clock_[clockBackIdx_].fb == clockWant_) clockBackIdx_ ^= 1;
  Argb& b = clock_[clockBackIdx_];
  // рисовать — в памяти программы, «как видит человек»; на монитор (и в clockSrc_ — для сдвига на доли пикселя) —
  // в showClockFace: буфер монитора читать медленно
  clockTmp_.assign(size_t(b.w) * b.h * 4, 0);
  return ui::Canvas{clockTmp_.data(), b.w, b.h, b.w * 4};
}

// Смешать два пикселя ARGB (альфа умножена): t/16 — доля b. По два канала в 32 битах (каждый ×16 — не больше 4088).
static inline uint32_t mix16(uint32_t a, uint32_t b, uint32_t t) {
  uint32_t rb = (((a & 0x00FF00FFu) * (16 - t) + (b & 0x00FF00FFu) * t + 0x00080008u) >> 4) & 0x00FF00FFu;
  uint32_t ag = ((((a >> 8) & 0x00FF00FFu) * (16 - t) + ((b >> 8) & 0x00FF00FFu) * t + 0x00080008u) >> 4) & 0x00FF00FFu;
  return rb | ag << 8;
}

// Часы, сдвинутые вниз на ph/16 пикселя (строка — смесь своей и верхней), — в свободный буфер; он и будет показан.
// Слой ставится только в целые пиксели: часы съезжали 13 пикселей девятью рывками по пикселю (замер 25.11), с долями —
// ровно. Только неповёрнутый монитор.
void Kms::shiftClock(int ph) {
  if (clock_[clockBackIdx_].fb == faceShown_ || clock_[clockBackIdx_].fb == clockWant_) clockBackIdx_ ^= 1;
  Argb& b = clock_[clockBackIdx_];
  const int w = clockW_, h = clockH_;
  for (int y = 0; y < h; y++) {
    uint32_t* out = reinterpret_cast<uint32_t*>(b.px + size_t(y) * b.pitch);
    const uint32_t* cur = &clockSrc_[size_t(y) * w];
    if (!ph) { memcpy(out, cur, size_t(w) * 4); continue; }
    const uint32_t* up = y > 0 ? &clockSrc_[size_t(y - 1) * w] : nullptr;
    for (int x = 0; x < w; x++) out[x] = mix16(cur[x], up ? up[x] : 0, uint32_t(ph));
  }
  clockWant_ = b.fb;
  clockPhase_ = ph;
}

void Kms::showClockFace(int w, int h, int x, int y) {
  if (!clockPlane_) return;
  Argb& b = clock_[clockBackIdx_];
  w = std::min(w, b.w); h = std::min(h, b.h);
  if (rot_) {
    rotateInto(clockTmp_.data(), w, h, b.w * 4, b.px, int(b.pitch));
    toFbRect(x, y, w, h);
    clockSrc_.clear();
  } else {
    clockSrc_.resize(size_t(w) * h);
    for (int yy = 0; yy < h; yy++) {
      const uint8_t* src = clockTmp_.data() + size_t(yy) * b.w * 4;
      memcpy(b.px + size_t(yy) * b.pitch, src, size_t(w) * 4);
      memcpy(&clockSrc_[size_t(yy) * w], src, size_t(w) * 4);
    }
  }
  clockPhase_ = 0;
  clockWant_ = b.fb;
  clockW_ = w;
  clockH_ = h;
  clockX_ = x;
  clockY_ = y;
}

void Kms::lock(bool animate) {
  for (Frame& f : queue_) { uint32_t id = f.id; release(f); if (onReplaced) onReplaced(id); }
  queue_.clear();
  bannerWant_ = false;
  bool videoUp = !uiShown_ && ((onscreen_.fb && primShown_ == onscreen_.fb) || (pending_.fb && primShown_ == pending_.fb));
  if (lockWant_ && coverAnim_.to == 1) return;
  lockWant_ = true;
  coverAfterFace_ = 0;
  waitSrc_ = 0;
  if (animate && videoUp && coverPlane_) {
    fade_ = {};
    fade_.logged = false;
    uint64_t cd = uint64_t(700e6 * std::max(0.2, 1 - coverNow_));   // 0,7 с — просьба пользователя: «чуть медленнее»
    coverAnim_ = Anim{coverNow_, 1, 0, cd, false};
    // часы с датой — когда картинка почти ушла: через 0,5 с от начала растворения, не спеша, за 0,9 с (как на планшете —
    // просьбы пользователя 25.11: «сначала пропал интерфейс, потом потихонечку часы», «промежуток немножко сократить»;
    // было — за 0,4 с вместе с растворением, раньше, чем уходил стол)
    faceAnim_ = Anim{faceNow_, 1, 0, 900000000ull, false, std::min<uint64_t>(cd, 500000000ull)};
    faceLogged_ = false;
    faceFirst_ = 0;
  } else {
    coverAnim_ = Anim{1, 1, 0, 0, false};
    // часы ушли раньше (картинку ждали, а она не пришла — unlock(faceNow)): вернуть их тем же ходом, что после растворения
    faceAnim_ = clockPlane_ && faceNow_ < 0.998 && primShown_ ? Anim{faceNow_, 1, 0, 900000000ull, false} : Anim{1, 1, 0, 0, false};
  }
}

void Kms::unlock(bool faceNow, uint32_t src) {
  waitSrc_ = src;
  if (!lockWant_ && coverAnim_.to == 0) return;
  lockWant_ = false;
  bool shown = primShown_ && primShown_ == lockFb();   // обои стоят — уходить с первым кадром Mac
  double c = shown ? 1 : coverNow_;
  if (coverPlane_ && c > 0) {
    fade_ = {};
    fade_.logged = false;
    // сначала уходят часы (0,3 с), потом обои растворяются в картинку (0,7 с) — как на планшете (просьба пользователя
    // 25.11: «сначала исчезают часы, а потом плавненько проявляется экран»; было — вместе, часы за 0,4 с). faceNow — часы
    // уходят сразу (Mac на связи), не дожидаясь первого кадра: было — от нажатия до начала ухода часов 0,45–0,6 с тишины
    // (дисплей, захват, первый кадр), и только потом ещё 0,3 с часов
    bool face = faceNow_ > 0.002;
    coverAnim_ = Anim{c, 0, 0, 700000000ull, true, 0};
    coverAfterFace_ = face ? 300000000ull : 0;
    faceAnim_ = Anim{faceNow_, 0, 0, face ? 300000000ull : 0, !faceNow};
  } else {
    coverAnim_ = Anim{0, 0, 0, 0, false};
    faceAnim_ = Anim{0, 0, 0, 0, false};
    coverAfterFace_ = 0;
  }
}

void Kms::shade(double to, uint64_t durNs, bool withFrame) {
  if (!shadePlane_) return;
  to = std::clamp(to, 0.0, 1.0);
  if (shadeAnim_.to == to && (shadeNow_ == to || shadeAnim_.dur)) return;   // туда и идёт
  double from = shadeAnim_.dur ? shadeNow_ : shadeAnim_.to;   // прежнее «сразу» ещё не отдано — от него
  shadeAnim_ = durNs ? Anim{from, to, 0, durNs, withFrame} : Anim{to, to, 0, 0, false};
}

// Снимок экрана «Mac нет»: обои (NV12 узкий BT.709 → RGB) и часы поверх — PNG.
bool Kms::shotLock(const char* path) {
  if (!lockWant_) return false;
  const int W = mode_.hdisplay, H = mode_.vdisplay;
  std::vector<uint32_t> px(size_t(W) * H, 0xFF000000u);
  if (wallIdx_ >= 0) {
    const Argb& b = wall_[wallIdx_];
    for (int y = 0; y < H; y++)
      for (int x = 0; x < W; x++) {
        int sx = x * b.w / W, sy = y * b.h / H;
        double Y = (b.px[size_t(sy) * b.pitch + sx] - 16) * 255.0 / 219;
        const uint8_t* uv = b.px + size_t(b.h + sy / 2) * b.pitch + (sx & ~1);
        double U = (uv[0] - 128) * 255.0 / 224, V = (uv[1] - 128) * 255.0 / 224;
        auto c = [](double v) { return uint32_t(std::clamp(std::lround(v), 0l, 255l)); };
        px[size_t(y) * W + x] = 0xFF000000u | c(Y + 1.5748 * V) << 16 | c(Y - 0.1873 * U - 0.4681 * V) << 8 | c(Y + 1.8556 * U);
      }
  }
  if (faceShown_ || clockWant_) {
    const Argb* f = clock_[0].fb == (faceShown_ ? faceShown_ : clockWant_) ? &clock_[0] : &clock_[1];
    for (int y = 0; y < clockH_; y++)
      for (int x = 0; x < clockW_; x++) {
        int X = clockX_ + x, Y = clockY_ + y;
        if (X < 0 || Y < 0 || X >= W || Y >= H) continue;
        uint32_t s = reinterpret_cast<const uint32_t*>(f->px + size_t(y) * f->pitch)[x], d = px[size_t(Y) * W + X];
        uint32_t a = s >> 24, out = 0xFF000000u;
        for (int k = 0; k < 24; k += 8) out |= std::min(255u, ((s >> k) & 255) + ((d >> k) & 255) * (255 - a) / 255) << k;
        px[size_t(Y) * W + X] = out;
      }
  }
  cairo_surface_t* cs = cairo_image_surface_create_for_data(reinterpret_cast<unsigned char*>(px.data()), CAIRO_FORMAT_ARGB32, W, H, W * 4);
  int r = cairo_surface_write_to_png(cs, path);
  cairo_surface_destroy(cs);
  return r == 0;
}

ui::Canvas Kms::uiBack() {
  // свободный — тот, что не на экране и не отдан
  if (ui_[uiBackIdx_].fb == uiShown_ || ui_[uiBackIdx_].fb == uiWant_) uiBackIdx_ ^= 1;
  Argb& b = ui_[uiBackIdx_];
  if (!rot_) return ui::Canvas{b.px, mode_.hdisplay, mode_.vdisplay, int(b.pitch)};
  uiTmp_.resize(size_t(logicalW()) * logicalH() * 4);   // «как видит человек»; на монитор — в showUi
  return ui::Canvas{uiTmp_.data(), logicalW(), logicalH(), logicalW() * 4};
}

void Kms::showUi() {
  if (rot_ && uiTmp_.size() >= size_t(logicalW()) * logicalH() * 4)
    rotateInto(uiTmp_.data(), logicalW(), logicalH(), logicalW() * 4, ui_[uiBackIdx_].px, int(ui_[uiBackIdx_].pitch));
  uiWant_ = ui_[uiBackIdx_].fb;
}

bool Kms::shotUi(const char* path) {
  for (Argb& b : ui_)
    if (b.fb && b.fb == uiShown_) {
      cairo_surface_t* s = cairo_image_surface_create_for_data(b.px, CAIRO_FORMAT_ARGB32, mode_.hdisplay, mode_.vdisplay, int(b.pitch));
      int r = cairo_surface_write_to_png(s, path);
      cairo_surface_destroy(s);
      return r == 0;
    }
  return false;
}

void Kms::videoMode() { uiWant_ = 0; }

void Kms::setActive(bool on) {
  if (on == active_ || !modeset_) return;
  for (int i = 0; i < 50 && inFlight_; i++) { handleEvents(); usleep(2000); }   // прежняя отдача — дождаться
  drmModeAtomicReq* q = drmModeAtomicAlloc();
  drmModeAtomicAddProperty(q, crtc_, p_.crtcActive, on ? 1 : 0);
  if (on) drmModeAtomicAddProperty(q, crtc_, p_.crtcMode, modeBlob_);
  int r = drmModeAtomicCommit(fd_, q, DRM_MODE_ATOMIC_ALLOW_MODESET, this);
  drmModeAtomicFree(q);
  if (r) { perror(on ? "kms: монитор — проснуться" : "kms: монитор — спать"); return; }
  active_ = on;
  fprintf(stderr, "kms: монитор %s\n", on ? "проснулся" : "спит");
  if (on) lastVblank_ = waitVblank();
}

// Время ближайшего обновления монитора (ждёт его).
uint64_t Kms::waitVblank() {
  drmVBlank vb{};
  uint32_t sel = crtcIndex_ > 1 ? ((uint32_t(crtcIndex_) << DRM_VBLANK_HIGH_CRTC_SHIFT) & DRM_VBLANK_HIGH_CRTC_MASK)
                                : crtcIndex_ == 1 ? DRM_VBLANK_SECONDARY : 0;
  vb.request.type = drmVBlankSeqType(DRM_VBLANK_RELATIVE | sel);
  vb.request.sequence = 1;
  if (drmWaitVBlank(fd_, &vb)) { perror("kms: drmWaitVBlank"); return 0; }
  return uint64_t(vb.reply.tval_sec) * 1000000000ull + uint64_t(vb.reply.tval_usec) * 1000ull;
}

uint64_t Kms::vblankFor(uint64_t now) const {
  if (!lastVblank_ || period_ <= 0) return now + leadNs;
  double k = double(int64_t(now + leadNs / 2 - lastVblank_)) / period_;
  return lastVblank_ + uint64_t(std::max(1.0, std::ceil(k)) * period_);
}

uint64_t Kms::nextLatch(uint64_t now) const {
  if (!lastVblank_ || period_ <= 0) return now + 1000000;
  double k = std::max(0.0, double(int64_t(now + leadNs + 200000 - lastVblank_)) / period_);   // отдача — не раньше чем через 0,2 мс
  uint64_t v = lastVblank_ + uint64_t((uint64_t(k) + 1) * period_);
  return v - leadNs;
}

bool Kms::shotVideo(const char* path, uint32_t* id) {
  if (!onscreen_.f || uiShown_) return false;
  auto* d = reinterpret_cast<const AVDRMFrameDescriptor*>(onscreen_.f->data[0]);
  const int w = onscreen_.f->width, h = onscreen_.f->height;
  if (d->nb_layers < 1 || d->layers[0].nb_planes < 2) return false;
  const AVDRMPlaneDescriptor &py = d->layers[0].planes[0], &puv = d->layers[0].planes[1];
  uint64_t mod = d->objects[py.object_index].format_modifier;
  fprintf(stderr, "kms: снимок кадра %u — %dx%d, формат %.4s, модификатор %#llx, Y: объект %d смещение %td шаг %td, UV: объект %d смещение %td шаг %td\n",
          onscreen_.id, w, h, reinterpret_cast<const char*>(&d->layers[0].format), (unsigned long long)mod, py.object_index, py.offset,
          py.pitch, puv.object_index, puv.offset, puv.pitch);
  std::vector<uint8_t> out(size_t(w) * h * 3 / 2);
  // плоскость: Y — h строк по w байт, UV — h/2 строк; у каждой свой объект (буфер) и шаг
  auto plane = [&](const AVDRMPlaneDescriptor& pl, int rows, uint8_t* dst) {
    const AVDRMObjectDescriptor& o = d->objects[pl.object_index];
    void* m = mmap(nullptr, o.size, PROT_READ, MAP_SHARED, o.fd, 0);
    if (m == MAP_FAILED) { perror("kms: снимок кадра — mmap"); return false; }
    dma_buf_sync sync{DMA_BUF_SYNC_START | DMA_BUF_SYNC_READ};
    ioctl(o.fd, DMA_BUF_IOCTL_SYNC, &sync);
    const uint8_t* b = static_cast<const uint8_t*>(m) + pl.offset;
    if (fourcc_mod_broadcom_mod(o.format_modifier) == DRM_FORMAT_MOD_BROADCOM_SAND128) {
      // колонки по 128 байт; в колонке — строки подряд; высота колонки — шаг плоскости (или параметр модификатора)
      size_t colH = fourcc_mod_broadcom_param(o.format_modifier);
      if (!colH) colH = size_t(pl.pitch);
      for (int y = 0; y < rows; y++)
        for (int x = 0; x < w; x++) dst[size_t(y) * w + x] = b[(x / 128) * 128 * colH + size_t(y) * 128 + x % 128];
    } else {
      for (int y = 0; y < rows; y++) memcpy(dst + size_t(y) * w, b + size_t(y) * pl.pitch, w);
    }
    sync.flags = DMA_BUF_SYNC_END | DMA_BUF_SYNC_READ;
    ioctl(o.fd, DMA_BUF_IOCTL_SYNC, &sync);
    munmap(m, o.size);
    return true;
  };
  if (!plane(py, h, out.data()) || !plane(puv, h / 2, out.data() + size_t(w) * h)) return false;
  FILE* f = fopen(path, "wb");
  if (!f) return false;
  bool ok = fwrite(out.data(), 1, out.size(), f) == out.size();
  fclose(f);
  if (id) *id = onscreen_.id;
  return ok;
}

void Kms::setBanner(const std::string& title, const std::string& sub) {
  if (!bannerPlane_) return;
  bool on = !title.empty();
  // размер — от короткой стороны монитора (вертикальный — та же плашка); место — сверху по центру, как видит человек
  int s = std::min(mode_.hdisplay, mode_.vdisplay), w = s * 760 / 1440, h = s * 120 / 1440;
  int x = (logicalW() - w) / 2, y = s * 60 / 1440;
  if (on && !rot_) ui::banner(ui::Canvas{banner_.px, w, h, int(banner_.pitch)}, s / 1440.0, title, sub);
  if (on && rot_) {
    bannerTmp_.assign(size_t(w) * h * 4, 0);
    ui::banner(ui::Canvas{bannerTmp_.data(), w, h, w * 4}, s / 1440.0, title, sub);
    rotateInto(bannerTmp_.data(), w, h, w * 4, banner_.px, int(banner_.pitch));
  }
  toFbRect(x, y, w, h);
  bannerX_ = x; bannerY_ = y; bannerW_ = w; bannerH_ = h;
  bannerWant_ = on;
}

void Kms::addBanner(drmModeAtomicReq* q, bool on) {
  if (!on) {
    drmModeAtomicAddProperty(q, bannerPlane_, p_.bFb, 0);
    drmModeAtomicAddProperty(q, bannerPlane_, p_.bCrtc, 0);
    return;
  }
  int w = bannerW_, h = bannerH_;
  drmModeAtomicAddProperty(q, bannerPlane_, p_.bFb, banner_.fb);
  drmModeAtomicAddProperty(q, bannerPlane_, p_.bCrtc, crtc_);
  drmModeAtomicAddProperty(q, bannerPlane_, p_.bSx, 0);
  drmModeAtomicAddProperty(q, bannerPlane_, p_.bSy, 0);
  drmModeAtomicAddProperty(q, bannerPlane_, p_.bSw, uint64_t(w) << 16);
  drmModeAtomicAddProperty(q, bannerPlane_, p_.bSh, uint64_t(h) << 16);
  drmModeAtomicAddProperty(q, bannerPlane_, p_.bCx, bannerX_);
  drmModeAtomicAddProperty(q, bannerPlane_, p_.bCy, bannerY_);
  drmModeAtomicAddProperty(q, bannerPlane_, p_.bCw, w);
  drmModeAtomicAddProperty(q, bannerPlane_, p_.bCh, h);
  if (p_.bZpos) drmModeAtomicAddProperty(q, bannerPlane_, p_.bZpos, bannerZ_);
}

void Kms::release(Frame& s) {
  if (s.rel) {   // чужой буфер — хозяину; FB его
    std::function<void()> r = std::move(s.rel);
    s = Frame{};
    r();
    return;
  }
  if (s.fb) drmModeRmFB(fd_, s.fb);
  if (s.f) av_frame_free(&s.f);
  s = Frame{};
}

void Kms::setPicture(uint32_t fb, int w, int h, bool full, uint32_t id, uint64_t target, std::function<void()> rel, uint32_t src) {
  Frame fr;
  fr.fb = fb; fr.id = id; fr.src = src; fr.target = target; fr.w = w; fr.h = h; fr.full = full; fr.rel = std::move(rel);
  queue_.push_back(std::move(fr));
  while (queue_.size() > 6) {
    uint32_t old = queue_.front().id;
    release(queue_.front());
    queue_.pop_front();
    if (onReplaced) onReplaced(old);
  }
}

void Kms::setVideo(AVFrame* f, uint32_t id, uint64_t target, uint32_t src) {
  auto* d = reinterpret_cast<const AVDRMFrameDescriptor*>(f->data[0]);
  uint32_t bo[AV_DRM_MAX_PLANES] = {}, handles[4] = {}, pitches[4] = {}, offsets[4] = {};
  uint64_t mods[4] = {};
  for (int i = 0; i < d->nb_objects; i++)
    if (drmPrimeFDToHandle(fd_, d->objects[i].fd, &bo[i])) { perror("kms: PRIME"); av_frame_free(&f); return; }
  int n = 0;
  for (int l = 0; l < d->nb_layers; l++)
    for (int k = 0; k < d->layers[l].nb_planes && n < 4; k++, n++) {
      const AVDRMPlaneDescriptor& pl = d->layers[l].planes[k];
      handles[n] = bo[pl.object_index];
      pitches[n] = uint32_t(pl.pitch);
      offsets[n] = uint32_t(pl.offset);
      mods[n] = d->objects[pl.object_index].format_modifier;
    }
  uint32_t fb = 0;
  int r = drmModeAddFB2WithModifiers(fd_, f->width, f->height, d->layers[0].format, handles, pitches, offsets, mods, &fb,
                                     DRM_MODE_FB_MODIFIERS);
  for (int i = 0; i < d->nb_objects; i++)   // кадр держит буфер сам; ручка больше не нужна
    if (bo[i]) drmCloseBufferHandle(fd_, bo[i]);
  if (r) { perror("kms: AddFB2"); av_frame_free(&f); return; }
  Frame fr;
  fr.f = f; fr.fb = fb; fr.id = id; fr.src = src; fr.target = target; fr.w = f->width; fr.h = f->height;
  queue_.push_back(std::move(fr));
  while (queue_.size() > 6) {   // очередь не растёт: старейший — заменён
    uint32_t old = queue_.front().id;
    release(queue_.front());
    queue_.pop_front();
    if (onReplaced) onReplaced(old);
  }
}

bool Kms::addShape(uint32_t id, int w, int h, int hotX, int hotY, const uint8_t* argb) {
  if (shapes_.count(id) || w <= 0 || h <= 0 || w > 256 || h > 256) return shapes_.count(id) != 0;
  if (shapes_.size() >= 48) {   // запас форм — старейшую, кроме той, что на экране
    auto old = shapes_.end();
    for (auto it = shapes_.begin(); it != shapes_.end(); ++it)
      if (it->first != shown_.shape && it->first != want_.shape && (old == shapes_.end() || it->second.used < old->second.used)) old = it;
    if (old != shapes_.end()) {
      drmModeRmFB(fd_, old->second.fb);
      drmModeDestroyDumbBuffer(fd_, old->second.handle);
      shapes_.erase(old);
    }
  }
  Shape s{};
  uint32_t pitch = 0;
  uint64_t size = 0, off = 0;
  int fw = rot_ % 180 ? h : w, fh = rot_ % 180 ? w : h;   // монитор повёрнут — форма тоже (docs/ROTATION.md)
  if (drmModeCreateDumbBuffer(fd_, fw, fh, 32, 0, &s.handle, &pitch, &size)) { perror("kms: буфер курсора"); return false; }
  if (drmModeMapDumbBuffer(fd_, s.handle, &off)) { perror("kms: map"); drmModeDestroyDumbBuffer(fd_, s.handle); return false; }
  void* m = mmap(nullptr, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd_, off);
  if (m == MAP_FAILED) { perror("kms: mmap"); drmModeDestroyDumbBuffer(fd_, s.handle); return false; }
  if (!rot_) for (int y = 0; y < h; y++) memcpy(static_cast<uint8_t*>(m) + size_t(y) * pitch, argb + size_t(y) * w * 4, size_t(w) * 4);
  else rotateInto(argb, w, h, w * 4, static_cast<uint8_t*>(m), int(pitch));
  munmap(m, size);
  if (rot_ == 90) { int hx = hotY, hy = w - 1 - hotX; hotX = hx; hotY = hy; }
  else if (rot_ == 270) { int hx = h - 1 - hotY, hy = hotX; hotX = hx; hotY = hy; }
  else if (rot_ == 180) { hotX = w - 1 - hotX; hotY = h - 1 - hotY; }
  w = fw; h = fh;
  uint32_t handles[4] = {s.handle}, pitches[4] = {pitch}, offsets[4] = {};
  if (drmModeAddFB2(fd_, fw, fh, DRM_FORMAT_ARGB8888, handles, pitches, offsets, &s.fb, 0)) {
    perror("kms: AddFB2 курсора");
    drmModeDestroyDumbBuffer(fd_, s.handle);
    return false;
  }
  s.w = w; s.h = h; s.hotX = hotX; s.hotY = hotY; s.used = ++useTick_;
  shapes_[id] = s;
  return true;
}

void Kms::setCursor(int x, int y, bool visible, uint32_t shape, uint32_t seq) {
  toFb(x, y);   // «как видит человек» → монитор
  want_ = Cursor{x, y, visible, shape, seq};
}

// Экран Pi вместо кадров Mac: основной слой — буфер ARGB во весь монитор, курсор убран.
bool Kms::latchUi(uint64_t now) {
  if (uiWant_ == uiShown_ && modeset_) return false;
  drmModeAtomicReq* q = drmModeAtomicAlloc();
  uint32_t flags = DRM_MODE_PAGE_FLIP_EVENT | DRM_MODE_ATOMIC_NONBLOCK;
  if (!modeset_) {
    drmModeAtomicAddProperty(q, conn_, p_.connCrtc, crtc_);
    drmModeAtomicAddProperty(q, crtc_, p_.crtcMode, modeBlob_);
    drmModeAtomicAddProperty(q, crtc_, p_.crtcActive, 1);
    flags = DRM_MODE_PAGE_FLIP_EVENT | DRM_MODE_ATOMIC_ALLOW_MODESET;
  }
  drmModeAtomicAddProperty(q, plane_, p_.fb, uiWant_);
  drmModeAtomicAddProperty(q, plane_, p_.crtc, crtc_);
  drmModeAtomicAddProperty(q, plane_, p_.sx, 0);
  drmModeAtomicAddProperty(q, plane_, p_.sy, 0);
  drmModeAtomicAddProperty(q, plane_, p_.sw, uint64_t(mode_.hdisplay) << 16);
  drmModeAtomicAddProperty(q, plane_, p_.sh, uint64_t(mode_.vdisplay) << 16);
  drmModeAtomicAddProperty(q, plane_, p_.cx, 0);
  drmModeAtomicAddProperty(q, plane_, p_.cy, 0);
  drmModeAtomicAddProperty(q, plane_, p_.cw, mode_.hdisplay);
  drmModeAtomicAddProperty(q, plane_, p_.ch, mode_.vdisplay);
  bool hideBanner = bannerPlane_ && bannerShown_;   // экран Pi — плашка «нет связи» не нужна
  if (hideBanner) { addBanner(q, false); bannerWant_ = false; }
  bool hideCursor = cursorPlane_ && shown_.visible;
  if (hideCursor) {
    drmModeAtomicAddProperty(q, cursorPlane_, p_.cFb, 0);
    drmModeAtomicAddProperty(q, cursorPlane_, p_.cCrtc, 0);
  }
  if (coverShown_) addPlane(q, coverPlane_, cover_, 0, 0, 0, 0, 0, 0, 0, 0, 0, false);   // обои и часы — прочь
  if (faceShown_) addPlane(q, clockPlane_, face_, 0, 0, 0, 0, 0, 0, 0, 0, 0, false);
  if (shadeShown_) addPlane(q, shadePlane_, shade_, 0, 0, 0, 0, 0, 0, 0, 0, 0, false);   // экран Pi (код) — без темноты
  if (xfShown_) addPlane(q, xfadePlane_, xfade_, 0, 0, 0, 0, 0, 0, 0, 0, 0, false);
  int r = drmModeAtomicCommit(fd_, q, flags, this);
  drmModeAtomicFree(q);
  if (r) { perror(modeset_ ? "kms: экран Pi" : "kms: первый экран Pi (режим)"); return false; }
  primShown_ = uiWant_;
  coverShown_ = faceShown_ = shadeShown_ = xfShown_ = 0;
  if (xf_.fb) { xfDrop_.push_back(std::move(xf_)); xf_ = Frame{}; }
  coverNow_ = faceNow_ = shadeNow_ = 0;
  shadeAnim_ = Anim{};
  modeset_ = true;
  inFlight_ = true;
  latchNs_ = now;
  uiShown_ = uiWant_;
  if (hideCursor) shown_.visible = false;
  if (hideBanner) bannerShown_ = false;
  dropOnscreenOnFlip_ = onscreen_.fb != 0;   // кадр Mac освободить, когда экран Pi его сменит (не раньше)
  return true;
}

bool Kms::latch(uint64_t now) {
  if (inFlight_ || !active_) return false;
  const auto latchT0 = std::chrono::steady_clock::now();
  if (uiWant_) return latchUi(now);
  // обновление, к которому эта отдача, — и самый свежий кадр, которому уже пора (более старые созревшие — заменены)
  uint64_t V = vblankFor(now);
  Frame next_{};
  // кадры идут и пока картинка растворяется в обоях (видео не замирает); растворилась — стоп
  while ((!lockWant_ || !coverAnim_.done(V)) && !queue_.empty() && queue_.front().target <= V + uint64_t(period_ / 2)) {
    if (next_.fb) { uint32_t old = next_.id; release(next_); if (onReplaced) onReplaced(old); }
    next_ = std::move(queue_.front());
    queue_.pop_front();
  }
  bool video = next_.fb != 0;
  if (video) {
    // кадры другой картинки, что ещё ждут своего мига, — прочь: на экран пошла эта (видео не мелькнёт поверх стола Mac)
    for (auto it = queue_.begin(); it != queue_.end();) {
      if (it->src == next_.src) { ++it; continue; }
      uint32_t old = it->id;
      release(*it);
      it = queue_.erase(it);
      if (onReplaced) onReplaced(old);
    }
    // первый кадр новой картинки (видео → стол Mac, сеанс → новый сеанс): прежняя уходит со
    // своего основного слоя на слой xfade над новой и тает за 0,7 с (было: смена — сразу, в одно обновление)
    if (xfadePlane_ && !uiShown_ && onscreen_.fb && primShown_ == onscreen_.fb && onscreen_.src != next_.src) {
      if (xf_.fb) { xfDrop_.push_back(std::move(xf_)); xf_ = Frame{}; }   // прежнее перетекание ещё шло — сменить
      xf_ = std::move(onscreen_);
      onscreen_ = Frame{};
      xfAnim_ = Anim{1, 0, V, 700000000ull, false};
      xfStat_ = {};
    }
  }
  // обои и часы: растворение начинается в это обновление (или с первым кадром нового сеанса); обои — не раньше, чем
  // часы успеют уйти (coverAfterFace_)
  const bool awaited = video && (!waitSrc_ || next_.src == waitSrc_);   // кадр той картинки, которую ждут
  for (Anim* a : {&faceAnim_, &coverAnim_, &shadeAnim_})
    if (a->dur && !a->start && (!a->waitVideo || awaited)) {
      a->start = V + a->delay;
      if (a == &coverAnim_ && coverAfterFace_ && faceAnim_.start) a->start = std::max(a->start, faceAnim_.start + coverAfterFace_);
      a->waitVideo = false;
    }
  // часы появляются плавно в начале и в конце (не спеша), уходят — быстро и мягко
  double cv = coverAnim_.at(V, 0), fv = faceAnim_.at(V, faceAnim_.to > 0.5 ? 0 : 1), sv = shadeAnim_.at(V, 0);
  bool shadeOn = shadePlane_ && sv > 0.002;
  uint32_t shadeWant = shadeOn ? black_.fb : 0;
  uint16_t shadeA = uint16_t(std::lround(std::min(1.0, sv) * 0xFFFF));
  bool shadeCh = shadePlane_ && (shadeWant != shadeShown_ || (shadeWant && shadeA != shadeShownA_));
  bool settled = lockWant_ && coverAnim_.done(V);   // обои целиком — на основной слой, покров убрать
  // прежняя картинка над новой: тает; обои встали целиком — она уже не видна
  const double xv = xf_.fb ? xfAnim_.at(V, 0) : 0;
  const bool xfOn = xfadePlane_ && xf_.fb && xv > 0.002 && !settled;
  const uint32_t xfWant = xfOn ? xf_.fb : 0;
  const uint16_t xfA = uint16_t(std::lround(std::min(1.0, xv) * 0xFFFF));
  const bool xfCh = xfadePlane_ && (xfWant != xfShown_ || (xfWant && xfA != xfShownA_));
  uint32_t lf = lockFb();
  bool wallYuv = wallIdx_ >= 0;
  int lw = wallYuv ? wall_[wallIdx_].w : black_.w, lh = wallYuv ? wall_[wallIdx_].h : black_.h;
  uint32_t primWant = video ? next_.fb : settled ? lf : primShown_;
  bool prim = !video && primWant != primShown_;
  uint32_t coverWant = coverPlane_ && !settled && cv > 0.002 ? lf : 0;
  uint16_t coverA = uint16_t(std::lround(cv * 0xFFFF));
  bool coverCh = coverWant != coverShown_ || (coverWant && coverA != coverShownA_);
  // часы въезжают сверху на 4 % своей высоты: верх — с долями пикселя (слой — в целых, остаток — сдвигом картинки)
  int faceY;
  if (!rot_ && !clockSrc_.empty()) {
    double pos = clockY_ - (1 - fv) * 0.04 * clockH_;
    int Y = int(std::floor(pos)), ph = int(std::lround((pos - Y) * 16));
    if (ph == 16) { Y++; ph = 0; }
    if (Y < 0) { Y = 0; ph = 0; }
    if (fv > 0.002 && ph != clockPhase_) {
      auto t0 = std::chrono::steady_clock::now();
      shiftClock(ph);
      faceStat_.shiftMs = std::max(faceStat_.shiftMs, std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count());
    }
    faceY = Y;
  } else {
    faceY = std::max(0, clockY_ - int(std::lround((1 - fv) * 0.04 * clockH_)));
  }
  bool faceOn = clockPlane_ && clockWant_ && fv > 0.002;
  uint32_t faceWant = faceOn ? clockWant_ : 0;
  uint16_t faceA = uint16_t(std::lround(fv * 0xFFFF));
  bool faceCh = faceWant != faceShown_ || (faceWant && (faceA != faceShownA_ || faceY != faceShownY_));
  if (settled && want_.visible) want_.visible = false;   // обои стоят — курсора нет
  // курсор: что должно быть на экране (видим, форма есть) — и отличается ли от отданного
  auto sh = shapes_.find(want_.shape);
  bool canShow = cursorPlane_ && want_.visible && sh != shapes_.end();
  bool cursor = cursorPlane_ && modeset_ &&
                (canShow != shown_.visible || (canShow && (want_.x != shown_.x || want_.y != shown_.y || want_.shape != shown_.shape)));
  uint16_t cursorA = uint16_t(std::lround((1 - cv) * 0xFFFF));   // курсор тает и проявляется вместе с картинкой Mac
  bool cursorAlpha = cursorAlpha_ && canShow && cursorA != cursorShownA_;
  bool banner = bannerPlane_ && modeset_ && bannerWant_ != bannerShown_;
  if (!modeset_ && !video && !prim) return false;   // первая отдача — с кадром или обоями
  if (!video && !prim && !cursor && !cursorAlpha && !banner && !coverCh && !faceCh && !shadeCh && !xfCh) { shadeNow_ = sv; return false; }

  drmModeAtomicReq* q = drmModeAtomicAlloc();
  uint32_t flags = DRM_MODE_PAGE_FLIP_EVENT | DRM_MODE_ATOMIC_NONBLOCK;
  if (!modeset_) {
    drmModeAtomicAddProperty(q, conn_, p_.connCrtc, crtc_);
    drmModeAtomicAddProperty(q, crtc_, p_.crtcMode, modeBlob_);
    drmModeAtomicAddProperty(q, crtc_, p_.crtcActive, 1);
    flags = DRM_MODE_PAGE_FLIP_EVENT | DRM_MODE_ATOMIC_ALLOW_MODESET;
  }
  if (video || prim) {
    int sw = video ? next_.w : lw, sh2 = video ? next_.h : lh;
    uint32_t W = mode_.hdisplay, H = mode_.vdisplay, cw = W, ch = uint32_t(uint64_t(W) * sh2 / sw);
    if (ch > H) { ch = H; cw = uint32_t(uint64_t(H) * sw / sh2); }
    if (!video && !wallYuv) { cw = W; ch = H; }   // чёрный — во весь монитор
    drmModeAtomicAddProperty(q, plane_, p_.fb, primWant);
    drmModeAtomicAddProperty(q, plane_, p_.crtc, crtc_);
    drmModeAtomicAddProperty(q, plane_, p_.sx, 0);
    drmModeAtomicAddProperty(q, plane_, p_.sy, 0);
    drmModeAtomicAddProperty(q, plane_, p_.sw, uint64_t(sw) << 16);
    drmModeAtomicAddProperty(q, plane_, p_.sh, uint64_t(sh2) << 16);
    drmModeAtomicAddProperty(q, plane_, p_.cx, (W - cw) / 2);
    drmModeAtomicAddProperty(q, plane_, p_.cy, (H - ch) / 2);
    drmModeAtomicAddProperty(q, plane_, p_.cw, cw);
    drmModeAtomicAddProperty(q, plane_, p_.ch, ch);
    if (video || wallYuv) {
      if (p_.colorEnc) drmModeAtomicAddProperty(q, plane_, p_.colorEnc, bt709_);
      if (p_.colorRange) drmModeAtomicAddProperty(q, plane_, p_.colorRange, video && next_.full && fullRange_ ? fullRange_ : limited_);
    }
  }
  if (xfCh) {
    uint32_t xx = 0, xy = 0, xw = 0, xh = 0;
    if (xfWant) fit(xf_.w, xf_.h, xx, xy, xw, xh);
    addPlane(q, xfadePlane_, xfade_, xfWant, xf_.w, xf_.h, int(xx), int(xy), int(xw), int(xh), xfadeZ_, xfA, true, xf_.full);
  }
  if (coverCh) addPlane(q, coverPlane_, cover_, coverWant, lw, lh, 0, 0, mode_.hdisplay, mode_.vdisplay, coverZ_, coverA, wallYuv);
  if (faceCh) addPlane(q, clockPlane_, face_, faceWant, clockW_, clockH_, clockX_, faceY, clockW_, clockH_, faceZ_, faceA, false);
  if (shadeCh) addPlane(q, shadePlane_, shade_, shadeWant, black_.w, black_.h, 0, 0, mode_.hdisplay, mode_.vdisplay, shadeZ_, shadeA, false);
  if (cursorAlpha) drmModeAtomicAddProperty(q, cursorPlane_, cursorAlpha_, cursorA);
  if (banner) addBanner(q, bannerWant_);
  Cursor sent = shown_;
  if (cursor) {
    int x0 = 0, y0 = 0, x1 = 0, y1 = 0;
    if (canShow) {   // слой курсора обрезается краями монитора сам по себе — считаем видимую часть
      const Shape& s = sh->second;
      int left = want_.x - s.hotX, top = want_.y - s.hotY;
      x0 = std::max(0, left); y0 = std::max(0, top);
      x1 = std::min<int>(mode_.hdisplay, left + s.w); y1 = std::min<int>(mode_.vdisplay, top + s.h);
      if (x1 > x0 && y1 > y0) {
        drmModeAtomicAddProperty(q, cursorPlane_, p_.cFb, s.fb);
        drmModeAtomicAddProperty(q, cursorPlane_, p_.cCrtc, crtc_);
        drmModeAtomicAddProperty(q, cursorPlane_, p_.cSx, uint64_t(x0 - left) << 16);
        drmModeAtomicAddProperty(q, cursorPlane_, p_.cSy, uint64_t(y0 - top) << 16);
        drmModeAtomicAddProperty(q, cursorPlane_, p_.cSw, uint64_t(x1 - x0) << 16);
        drmModeAtomicAddProperty(q, cursorPlane_, p_.cSh, uint64_t(y1 - y0) << 16);
        drmModeAtomicAddProperty(q, cursorPlane_, p_.cCx, x0);
        drmModeAtomicAddProperty(q, cursorPlane_, p_.cCy, y0);
        drmModeAtomicAddProperty(q, cursorPlane_, p_.cCw, x1 - x0);
        drmModeAtomicAddProperty(q, cursorPlane_, p_.cCh, y1 - y0);
        if (p_.cZpos) drmModeAtomicAddProperty(q, cursorPlane_, p_.cZpos, cursorZ_);
        sh->second.used = ++useTick_;
      } else canShow = false;
    }
    if (!canShow) {
      drmModeAtomicAddProperty(q, cursorPlane_, p_.cFb, 0);
      drmModeAtomicAddProperty(q, cursorPlane_, p_.cCrtc, 0);
    }
    sent = Cursor{want_.x, want_.y, canShow, want_.shape, want_.seq};
  }
  int r = drmModeAtomicCommit(fd_, q, flags, this);
  drmModeAtomicFree(q);
  if (r) {
    perror(modeset_ ? "kms: отдача" : "kms: первая отдача (режим)");
    if (video) { uint32_t id = next_.id; release(next_); if (onReplaced) onReplaced(id); }
    if (xfCh && xfWant && !xfShown_) {   // слой прежней картинки не взял её кадр — дальше смена картинок сразу, как было
      fprintf(stderr, "kms: слой прежней картинки не берёт её кадр (%dx%d) — смена картинок без перетекания\n", xf_.w, xf_.h);
      xfadePlane_ = 0;
      if (!onscreen_.fb) { onscreen_ = std::move(xf_); xf_ = Frame{}; }   // она по-прежнему на основном слое
    }
    return false;
  }
  modeset_ = true;
  inFlight_ = true;
  latchNs_ = now;
  if (video) {
    pending_ = next_;
    uiShown_ = 0;   // экран Pi ушёл — на экране кадр Mac
    primShown_ = next_.fb;
    if (onCommit) onCommit(pending_.id, now);
  } else if (prim) {
    primShown_ = primWant;
    uiShown_ = 0;
    dropOnscreenOnFlip_ = onscreen_.fb != 0;   // кадр Mac освободить, когда обои его сменят
  }
  if (coverCh) { coverShown_ = coverWant; coverShownA_ = coverA; }
  if (xfCh) {
    if (xfWant) {   // замер перетекания: каждое ли обновление получило свой шаг
      if (xfStat_.last && V - xfStat_.last > uint64_t(period_ * 1.5)) xfStat_.gaps++;
      if (!xfStat_.first) xfStat_.first = V;
      xfStat_.last = V;
      xfStat_.steps++;
    }
    xfShown_ = xfWant;
    xfShownA_ = xfA;
  }
  if (xf_.fb && !xfOn) {   // растаяла (или под обоями) — освободить, когда сойдёт со слоя
    if (xfStat_.steps)
      fprintf(stderr, "kms: прежняя картинка перетекла в новую за %.0f мс — %u обновлений, пропусков %u\n",
              (V - xfStat_.first) / 1e6, xfStat_.steps, xfStat_.gaps);
    xfDrop_.push_back(std::move(xf_));
    xf_ = Frame{};
  }
  // замер: каждое ли обновление растворения получило свой шаг
  if (coverAnim_.dur && coverAnim_.start && !fade_.logged) {
    if (coverCh || prim) {
      if (fade_.last && V - fade_.last > uint64_t(period_ * 1.5)) fade_.gaps++;
      if (!fade_.first) fade_.first = V;
      fade_.last = V;
      fade_.steps++;
    }
    if (coverAnim_.done(V)) {
      fade_.logged = true;
      fprintf(stderr, "kms: %s за %.0f мс — %u обновлений, пропусков %u%s\n", coverAnim_.to > 0.5 ? "растворение в обои" : "обои растворились в картинке",
              (fade_.last - fade_.first) / 1e6, fade_.steps, fade_.gaps,
              coverAnim_.to < 0.5 && faceAnim_.start && fade_.first > faceAnim_.start
                ? (" (начали через " + std::to_string((fade_.first - faceAnim_.start) / 1000000) + " мс после часов)").c_str() : "");
    }
  }
  if (faceCh) {
    // замер (по отданным обновлениям): часы начали проявляться через сколько после начала растворения, вышли за
    // сколько; обновлений, пропусков (обновление монитора без шага), шагов по высоте и самый большой
    if (!faceLogged_ && faceAnim_.to > 0.5 && coverAnim_.start) {
      if (!faceShown_ && faceWant) { faceFirst_ = V; faceStat_ = {}; }
      if (faceFirst_) {
        if (faceStat_.last && V - faceStat_.last > uint64_t(period_ * 1.5)) {
          faceStat_.gaps++;
          fprintf(stderr, "kms: часы — пропуск обновления через %.0f мс от начала (%.1f обновления), отдача заняла %.2f мс\n",
                  (double(V) - double(faceFirst_)) / 1e6, double(V - faceStat_.last) / period_,
                  std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - latchT0).count());
        }
        if (faceStat_.last && (faceY != faceShownY_ || faceWant != faceShown_)) { faceStat_.moves++; faceStat_.maxDy = std::max(faceStat_.maxDy, std::abs(faceY - faceShownY_)); }
        faceStat_.last = V;
        faceStat_.steps++;
      }
      if (faceWant && faceA == 0xFFFF && faceFirst_) {
        faceLogged_ = true;
        fprintf(stderr, "kms: часы с датой проявились через %.0f мс после начала растворения, за %.0f мс — %u обновлений, "
                        "пропусков %u, сдвигов по высоте %u (слоя — до %d пикс., весь путь %d пикс., сдвиг картинки до %.1f мс)\n",
                (double(faceFirst_) - double(coverAnim_.start)) / 1e6, (double(V) - double(faceFirst_)) / 1e6,
                faceStat_.steps, faceStat_.gaps, faceStat_.moves, faceStat_.maxDy, int(std::lround(0.04 * clockH_)), faceStat_.shiftMs);
      }
    }
    faceShown_ = faceWant; faceShownA_ = faceA; faceShownY_ = faceY;
  }
  if (shadeCh) { shadeShown_ = shadeWant; shadeShownA_ = shadeA; }
  shadeNow_ = sv;
  if (cursorAlpha) cursorShownA_ = cursorA;
  coverNow_ = cv;
  faceNow_ = fv;
  cursorInFlight_ = cursor;
  if (cursor) { shown_ = sent; cursorSeqInFlight_ = sent.seq; }
  if (banner) bannerShown_ = bannerWant_;
  return true;
}

void Kms::flipped(int, unsigned, unsigned sec, unsigned usec, unsigned, void* self) {
  Kms* k = static_cast<Kms*>(self);
  uint64_t t = uint64_t(sec) * 1000000000ull + uint64_t(usec) * 1000ull;
  k->lastVblank_ = t;
  k->inFlight_ = false;
  for (Frame& f : k->xfDrop_) k->release(f);   // прежняя картинка сошла со своего слоя
  k->xfDrop_.clear();
  if (k->dropOnscreenOnFlip_ && !k->pending_.fb) { k->release(k->onscreen_); k->dropOnscreenOnFlip_ = false; }
  if (k->pending_.fb) {
    Frame shown = std::move(k->pending_);
    k->pending_ = Frame{};
    k->release(k->onscreen_);   // прежний кадр сошёл с экрана — его буфер свободен
    uint32_t id = shown.id;
    k->onscreen_ = std::move(shown);
    if (k->onShown) k->onShown(id, t);
  }
  if (k->cursorInFlight_ && k->onCursorShown) k->onCursorShown(k->cursorSeqInFlight_, k->latchNs_, t);
  k->cursorInFlight_ = false;
}

void Kms::vblanked(int, unsigned, unsigned sec, unsigned usec, void* self) {
  Kms* k = static_cast<Kms*>(self);
  k->lastVblank_ = uint64_t(sec) * 1000000000ull + uint64_t(usec) * 1000ull;
  k->vblankAsked_ = false;
}

void Kms::keepGrid(uint64_t now) {
  if (vblankAsked_ || !lastVblank_ || now - lastVblank_ < 1000000000ull) return;
  drmVBlank vb{};
  uint32_t sel = crtcIndex_ > 1 ? ((uint32_t(crtcIndex_) << DRM_VBLANK_HIGH_CRTC_SHIFT) & DRM_VBLANK_HIGH_CRTC_MASK)
                                : crtcIndex_ == 1 ? DRM_VBLANK_SECONDARY : 0;
  vb.request.type = drmVBlankSeqType(DRM_VBLANK_RELATIVE | DRM_VBLANK_EVENT | sel);
  vb.request.sequence = 1;
  vb.request.signal = reinterpret_cast<unsigned long>(this);
  if (!drmWaitVBlank(fd_, &vb)) vblankAsked_ = true;
}

void Kms::handleEvents() {
  drmEventContext ev{};
  ev.version = 3;
  ev.page_flip_handler2 = flipped;
  ev.vblank_handler = vblanked;
  drmHandleEvent(fd_, &ev);
}
