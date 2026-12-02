#include "pointer.h"

#include <algorithm>
#include <cmath>

static constexpr uint64_t MS = 1000000;

void Pointer::take(int x, int y, uint64_t now) {
  own_ = true;
  x_ = rawX_ = x; y_ = rawY_ = y;
  speed_ = 0;
  lastSample_ = now;
  edgeX_ = edgeY_ = 0;
  hist_.clear();
  hist_.push_back(Sample{now, x_, y_});
  lastT_ = 0;   // следующий отчёт — как после паузы
}

void Pointer::take(int x, int y, uint64_t now, uint32_t afterSeq, const std::deque<Sent>& sent, const Gain& g, int w,
                   int h, int shownX, int shownY) {
  take(std::clamp(x, 0, w - 1), std::clamp(y, 0, h - 1), now);
  if (afterSeq) {
    uint64_t prevT = 0;   // последний отчёт, учтённый Mac: шаг первого досчитанного — от него, как у Mac
    for (const Sent& s : sent) {
      if (int32_t(s.seq - afterSeq) <= 0) { prevT = s.t; continue; }
      if (!lastT_) lastT_ = prevT;
      int ex, ey;
      move(s.dx, s.dy, s.t, g, w, h, ex, ey);
    }
  }
  x_ = rawX_; y_ = rawY_;   // Mac вёл без сглаживания — место для Mac с точного, иначе откат на отставание сглаживания
  uint64_t back = uint64_t(1.25 * step_);
  hist_.clear();
  hist_.push_back(Sample{now > back ? now - back : 0, double(std::clamp(shownX, 0, w - 1)), double(std::clamp(shownY, 0, h - 1))});
  hist_.push_back(Sample{now, rawX_, rawY_});
  lastSample_ = now;
}

void Pointer::move(int dx, int dy, uint64_t t, const Gain& g, int w, int h, int& ex, int& ey) {
  ex = ey = 0;
  bool pause = !lastT_ || t <= lastT_ || double(t - lastT_) > 2.5 * step_;
  if (!pause && t - lastT_ < 50 * MS) step_ = step_ * 0.8 + double(t - lastT_) * 0.2;
  step_ = std::clamp(step_, 2e6, 25e6);
  // скорость — отсчётов в мс (как у Mac): медленно — 0,6 точки на отсчёт, быстро — до 3; без ускорения — 1
  double dtMs = pause ? 8.0 : std::clamp(double(t - lastT_) / 1e6, 0.5, 50.0);
  double v = std::hypot(double(dx), double(dy)) / dtMs;
  double k = (g.accel ? std::min(3.0, 0.6 + 0.12 * v) : 1.0) * g.speed * g.scale;
  if (pause) {   // трогается: прежнее место — за шаг до первого отчёта
    hist_.push_back(Sample{t > uint64_t(step_) ? t - uint64_t(step_) : 0, rawX_, rawY_});
    speed_ = 0;
  }
  double stepMs = pause ? step_ / 1e6 : double(t - lastT_) / 1e6;
  lastT_ = t;
  double nx = rawX_ + dx * k, ny = rawY_ + dy * k;
  double cx = std::clamp(nx, 0.0, double(w - 1)), cy = std::clamp(ny, 0.0, double(h - 1));
  // упор в край: копится, отдаётся целыми пикселями; отошли от края — забыть
  if (nx != cx) { edgeX_ += nx - cx; ex = int(edgeX_); edgeX_ -= ex; } else edgeX_ = 0;
  if (ny != cy) { edgeY_ += ny - cy; ey = int(edgeY_); edgeY_ -= ey; } else edgeY_ = 0;
  // сглаживание по скорости (pointer.h): медленно — до 40 мс, от 1 пикс/мс — никак
  speed_ = speed_ * 0.7 + std::hypot(cx - rawX_, cy - rawY_) / std::max(stepMs, 1.0) * 0.3;
  rawX_ = cx; rawY_ = cy;
  double tau = TAU_MS * std::max(0.0, 1 - speed_ / FAST);
  double a = stepMs / (tau + stepMs);
  x_ += a * (rawX_ - x_); y_ += a * (rawY_ - y_);
  lastSample_ = t;
  hist_.push_back(Sample{t, rawX_, rawY_});
  while (hist_.size() > 32 || (hist_.size() > 2 && t - hist_.front().t > 300 * MS)) hist_.pop_front();
}

bool Pointer::settle(uint64_t t) {
  if (!own_ || !lastT_ || double(t - lastT_) < 1.2 * step_ || double(t - lastSample_) < step_) return false;
  if (std::hypot(rawX_ - x_, rawY_ - y_) < 0.05) { x_ = rawX_; y_ = rawY_; return false; }
  double dt = double(t - lastSample_) / 1e6;
  speed_ *= 0.5;
  double tau = TAU_MS * std::max(0.0, 1 - speed_ / FAST);
  double a = dt / (tau + dt);
  x_ += a * (rawX_ - x_); y_ += a * (rawY_ - y_);
  if (std::hypot(rawX_ - x_, rawY_ - y_) < 0.05) { x_ = rawX_; y_ = rawY_; }
  lastSample_ = t;
  return true;
}

void Pointer::at(uint64_t T, int& x, int& y) const {
  x = this->x(); y = this->y();
  if (hist_.empty()) return;
  double back = 1.25 * step_;
  if (double(T) - back >= double(hist_.back().t)) return;   // мышь стоит — ровно последнее место
  uint64_t target = T > uint64_t(back) ? T - uint64_t(back) : 0;
  if (target <= hist_.front().t) { x = int(hist_.front().x + 0.5); y = int(hist_.front().y + 0.5); return; }
  for (size_t i = 1; i < hist_.size(); i++) {
    const Sample &a = hist_[i - 1], &b = hist_[i];
    if (target < b.t) {
      double f = b.t > a.t ? double(target - a.t) / double(b.t - a.t) : 1.0;
      x = int(a.x + (b.x - a.x) * f + 0.5);
      y = int(a.y + (b.y - a.y) * f + 0.5);
      return;
    }
  }
}
