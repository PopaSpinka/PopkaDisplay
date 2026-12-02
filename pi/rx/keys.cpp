#include "keys.h"

#include "inputdev.h"

#include <fcntl.h>
#include <linux/input.h>
#include <sys/ioctl.h>
#include <unistd.h>

#include <algorithm>
#include <cerrno>
#include <cstdio>
#include <cstring>
#include <ctime>

static constexpr uint64_t MS = 1000000;

void Keys::tick(uint64_t now) {
  if (now - lastScan_ < 2000 * MS) return;
  lastScan_ = now;
  for (InputDev& d : listInputDevs()) {
    if (seen_.count(d.id)) continue;   // уже смотрели: наша или не клавиатура
    d.readCaps();
    bool keyboard = InputDev::has(d.ev, EV_KEY) && InputDev::has(d.key, KEY_A) && InputDev::has(d.key, KEY_Z) &&
                    InputDev::has(d.key, KEY_SPACE);
    bool media = InputDev::has(d.ev, EV_KEY) && InputDev::has(d.key, KEY_VOLUMEUP) && !InputDev::has(d.rel, REL_X);
    bool hdmi = d.name.find("vc4-hdmi") != std::string::npos;   // HDMI-CEC пульт монитора — не наш
    if ((!keyboard && !media) || hdmi) { seen_.insert(d.id); continue; }
    int fd = open(d.node.c_str(), O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) continue;
    int clk = CLOCK_MONOTONIC;
    ioctl(fd, EVIOCSCLOCKID, &clk);
    if (ioctl(fd, EVIOCGRAB, 1) < 0) { closeLater(fd); continue; }   // занята — попробовать позже
    fprintf(stderr, "клавиатура: %s (%s)%s\n", d.name.c_str(), d.node.c_str(), keyboard ? "" : ", мультимедийные клавиши");
    seen_.insert(d.id);
    fds_.push_back(fd);
    devs_.push_back(Device{d.node, d.name, d.bus, d.vendor, !keyboard});
    changed_ = true;
  }
}

void Keys::read(int fd, std::vector<Event>& out) {
  input_event ev[64];
  for (;;) {
    ssize_t n = ::read(fd, ev, sizeof ev);
    if (n < 0) {
      if (errno == EAGAIN) return;
      auto it = std::find(fds_.begin(), fds_.end(), fd);
      if (it != fds_.end()) {
        size_t i = size_t(it - fds_.begin());
        fprintf(stderr, "клавиатура: %s (%s) отключена\n", devs_[i].name.c_str(), devs_[i].node.c_str());
        devs_.erase(devs_.begin() + long(i));
        fds_.erase(it);
        changed_ = true;
      }
      closeLater(fd);
      return;
    }
    auto it = std::find(fds_.begin(), fds_.end(), fd);
    bool apple = it != fds_.end() && (devs_[size_t(it - fds_.begin())].vendor == 0x05AC ||
                                      devs_[size_t(it - fds_.begin())].vendor == 0x004C);
    for (ssize_t i = 0; i < n / ssize_t(sizeof(input_event)); i++) {
      const input_event& e = ev[i];
      if (e.type != EV_KEY || e.value > 2) continue;
      out.push_back(Event{uint16_t(e.code), uint8_t(e.value), apple,
                          uint64_t(e.input_event_sec) * 1000000000ull + uint64_t(e.input_event_usec) * 1000ull});
    }
  }
}
