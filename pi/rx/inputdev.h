// Устройства ввода ядра (evdev) — по sysfs, не открывая /dev/input/eventN: закрытие устройства evdev ядро ждёт
// 8–24 мс (docs/PI.md, «Поиск мыши и клавиатур»), а поиск идёт в главном цикле, который показывает кадры.
// Открываются только нужные (мышь, клавиатура); закрываются — в отдельном потоке (closeLater).
#pragma once
#include <cstdint>
#include <string>
#include <vector>

struct InputDev {
  std::string node;   // /dev/input/eventN
  std::string id;     // путь в sysfs (…/inputM/eventN): номер M ядро не повторяет — то же устройство или новое
  std::string name;
  uint16_t bus = 0, vendor = 0;              // шина (3 — USB, 5 — Bluetooth) и производитель
  std::vector<unsigned long> ev, key, rel;   // возможности: типы событий, клавиши, движения (биты, как в ядре)
  static bool has(const std::vector<unsigned long>& bits, int n);
  void readCaps();    // имя, шина, производитель и возможности — из sysfs
  bool apple() const { return vendor == 0x05AC || vendor == 0x004C; }   // USB / Bluetooth
};

std::vector<InputDev> listInputDevs();   // все /dev/input/event* — только node и id
void closeLater(int fd);                 // закрыть, не держа главный цикл
