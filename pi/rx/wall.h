// Обои Mac для экрана «Mac нет» (docs/PI.md, «Обои и часы»): один опорный кадр HEVC, как его прислал Mac. Хранится на
// диске и распаковывается программно (libavcodec, без аппаратного распаковщика — тот занят сеансом): тот же стандарт,
// те же значения пикселей, что у кадров Mac, — растворение картинки в обои без шва.
#pragma once
#include <cstdint>
#include <string>
#include <vector>

namespace wall {

constexpr const char* PATH = "/var/lib/popka-rx/wall.hevc";

struct Image { int w = 0, h = 0; std::vector<uint8_t> nv12; };   // яркость w×h, под ней цвет (UV парами) w×h/2

// Распаковать (~0,1–0,3 с — своим потоком). err — почему нет.
bool decode(const std::vector<uint8_t>& hevc, Image& out, std::string& err);
bool load(std::vector<uint8_t>& out);
bool save(const std::vector<uint8_t>& data);   // через временный файл и rename: оборванная запись не портит прежние

}  // namespace wall
