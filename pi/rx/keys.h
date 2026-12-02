// Клавиатура, подключённая к Pi, — для Mac (docs/STREAM.md, «Клавиатура Малинки»). Устройства ядра (evdev): с
// буквенными клавишами (клавиатура) и с громкостью (мультимедийные клавиши — у беспроводных приёмников это отдельное
// устройство); берутся себе (EVIOCGRAB). Каждое нажатие, отпускание и повтор (ядро повторяет зажатую клавишу) —
// событием для Mac. Новые устройства ищутся раз в 2 с — по sysfs, не открывая чужие (inputdev.h).
#pragma once
#include <cstdint>
#include <set>
#include <string>
#include <vector>

class Keys {
 public:
  // value: 0 — отпущена, 1 — нажата, 2 — повтор; apple — клавиатура Apple (⌥ и ⌘ на местах Mac)
  struct Event { uint16_t code; uint8_t value; bool apple; uint64_t t; };
  struct Device { std::string node, name; uint16_t bus, vendor; bool media; };   // media — только мультимедийные
  void tick(uint64_t now);                       // поискать новые (не чаще раза в 2 с)
  const std::vector<int>& fds() const { return fds_; }
  const std::vector<Device>& devices() const { return devs_; }   // по порядку fds()
  void read(int fd, std::vector<Event>& out);    // всё, что пришло с этого устройства
  bool takeChanged() { bool c = changed_; changed_ = false; return c; }   // список устройств сменился
 private:
  std::vector<int> fds_;
  std::vector<Device> devs_;
  std::set<std::string> seen_;   // устройства (id из sysfs), которые уже смотрели
  uint64_t lastScan_ = 0;
  bool changed_ = false;
};
