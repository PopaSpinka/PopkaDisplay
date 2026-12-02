#include "mouse.h"

#include "inputdev.h"

#include <fcntl.h>
#include <linux/input.h>
#include <sys/ioctl.h>
#include <unistd.h>

#include <cerrno>
#include <cstdio>
#include <cstring>
#include <ctime>

static constexpr uint64_t MS = 1000000;

bool Mouse::open(const InputDev& d) {
  int fd = ::open(d.node.c_str(), O_RDONLY | O_NONBLOCK | O_CLOEXEC);
  if (fd < 0) return false;
  int clk = CLOCK_MONOTONIC;   // время событий — в тех же часах, что у Pi везде
  ioctl(fd, EVIOCSCLOCKID, &clk);
  if (ioctl(fd, EVIOCGRAB, 1) < 0) { closeLater(fd); return false; }
  name_ = d.name;
  bus_ = d.bus;
  vendor_ = d.vendor;
  changed_ = true;
  hiresV_ = InputDev::has(d.rel, REL_WHEEL_HI_RES);
  hiresH_ = InputDev::has(d.rel, REL_HWHEEL_HI_RES);
  fd_ = fd;
  acc_ = Report{};
  buttons_ = 0;
  fprintf(stderr, "мышь: %s (%s)%s\n", d.name.c_str(), d.node.c_str(), hiresV_ ? ", колесо точное" : "");
  return true;
}

void Mouse::tick(uint64_t now) {
  if (fd_ >= 0 || now - lastScan_ < 2000 * MS) return;
  lastScan_ = now;
  for (InputDev& d : listInputDevs()) {
    if (notMouse_.count(d.id)) continue;
    d.readCaps();
    if (!InputDev::has(d.ev, EV_REL) || !InputDev::has(d.rel, REL_X) || !InputDev::has(d.rel, REL_Y) ||
        !InputDev::has(d.key, BTN_LEFT)) { notMouse_.insert(d.id); continue; }
    if (open(d)) break;
  }
}

bool Mouse::read(Report& r) {
  if (!injected_.empty()) { r = injected_.front(); injected_.pop_front(); return true; }
  if (fd_ < 0) return false;
  input_event ev[64];
  for (;;) {
    ssize_t n = ::read(fd_, ev, sizeof ev);
    if (n < 0) {
      if (errno == EAGAIN) return false;
      fprintf(stderr, "мышь: отключена\n");
      closeLater(fd_);
      fd_ = -1;
      changed_ = true;
      return false;
    }
    for (ssize_t i = 0; i < n / ssize_t(sizeof(input_event)); i++) {
      const input_event& e = ev[i];
      if (e.type == EV_REL) {
        if (e.code == REL_X) acc_.dx += e.value;
        else if (e.code == REL_Y) acc_.dy += e.value;
        else if (e.code == REL_WHEEL_HI_RES) acc_.wheel += e.value;            // 120 — один щелчок колеса
        else if (e.code == REL_WHEEL && !hiresV_) acc_.wheel += e.value * 120;
        else if (e.code == REL_HWHEEL_HI_RES) acc_.hwheel += e.value;
        else if (e.code == REL_HWHEEL && !hiresH_) acc_.hwheel += e.value * 120;
      } else if (e.type == EV_KEY && e.code >= BTN_LEFT && e.code <= BTN_EXTRA) {
        uint8_t b = uint8_t(1u << (e.code - BTN_LEFT));   // левая, правая, средняя, назад, вперёд
        buttons_ = e.value ? uint8_t(buttons_ | b) : uint8_t(buttons_ & ~b);
        acc_.changed = true;
      } else if (e.type == EV_SYN && e.code == SYN_REPORT) {
        acc_.buttons = buttons_;
        acc_.t = uint64_t(e.input_event_sec) * 1000000000ull + uint64_t(e.input_event_usec) * 1000ull;
        r = acc_;
        acc_ = Report{};
        return true;   // по пачке за раз — каждая уходит Mac сразу
      }
    }
  }
}
