// Мышь, подключённая к Pi, — для Mac (docs/PI.md, «Мышь»). Устройство ядра (evdev): ищется то, у которого есть
// движение X/Y и левая кнопка; берётся себе (EVIOCGRAB) — Linux её больше не видит. События собираются до конца
// пачки (SYN_REPORT) — одно сообщение Mac: сдвиг, колёса, кнопки, когда случилось (часы Pi). Мышь выдернули —
// раз в 2 с ищется снова — по sysfs, не открывая чужие устройства (inputdev.h). Проверочная мышь (tools/pi mouse) —
// пачки «понарошку» (inject): read отдаёт их прежде настоящих, тем же путём.
#pragma once
#include <cstdint>
#include <deque>
#include <set>
#include <string>

struct InputDev;

class Mouse {
 public:
  struct Report { int dx = 0, dy = 0, wheel = 0, hwheel = 0; uint8_t buttons = 0; uint64_t t = 0; bool changed = false; };
  void tick(uint64_t now);          // нет мыши — поискать (не чаще раза в 2 с)
  int fd() const { return fd_; }    // для poll; −1 — мыши нет
  // Прочитать всё, что пришло; true — готова пачка в r (буквы: сдвиг и колёса — накоплены, кнопки — нынешние).
  bool read(Report& r);
  void inject(const Report& r) { injected_.push_back(r); }   // проверочная мышь: пачка, будто от мыши
  const std::string& name() const { return name_; }
  uint16_t bus() const { return bus_; }
  uint16_t vendor() const { return vendor_; }
  bool takeChanged() { bool c = changed_; changed_ = false; return c; }   // мышь появилась или пропала

 private:
  bool open(const InputDev& d);
  std::set<std::string> notMouse_;   // устройства (id из sysfs), которые уже смотрели — не мыши
  int fd_ = -1;
  uint64_t lastScan_ = 0;
  std::string name_;
  Report acc_;
  uint8_t buttons_ = 0;
  bool hiresV_ = false, hiresH_ = false;
  uint16_t bus_ = 0, vendor_ = 0;
  bool changed_ = false;
  std::deque<Report> injected_;
};
