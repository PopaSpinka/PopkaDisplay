// Свои экраны монитора Pi, когда картинки Mac нет: часы с датой на обоях Mac (вместо консоли Linux), код сопряжения.
// Рисуются cairo и pango прямо в буфер ARGB слоя KMS (docs/PI.md, «Экраны»). Размеры — от высоты монитора.
#pragma once
#include <cstdint>
#include <string>

namespace ui {

struct Canvas { uint8_t* px; int w, h, stride; };

// Язык надписей на мониторе: английский, «ru» — русский (POPKA_LANG в /etc/default/popka-rx, docs/INSTALL-PI.md).
void setLang(const char* lang);
const char* tr(const char* en, const char* ru);

// Часы для экрана «Mac нет» (поверх обоев, свой слой): «15:42» и «TUESDAY · NOVEMBER 24» («ВТОРНИК · 24 НОЯБРЯ») с
// тенью, вид часов прошлого проекта.
// pt — пикселей монитора на точку стола шириной 1600 (монитор 2560 — 1,6). Рисует с левого верхнего угла c; верх-лево
// чернил цифр — на pad от угла. Возвращает размер нарисованного.
struct Size { int w, h, pad; };
Size lockClock(const Canvas& c, double pt);
// Код сопряжения: кто просит, шесть цифр, сколько ещё действует.
void pairing(const Canvas& c, const std::string& host, const std::string& macName, const std::string& code, int secondsLeft);
// Сопряжено — короткое «готово».
void paired(const Canvas& c, const std::string& macName);
// Плашка поверх застывшего кадра Mac: «Нет связи с Mac» (свой слой, полупрозрачная). k — масштаб от высоты монитора.
void banner(const Canvas& c, double k, const std::string& title, const std::string& sub);

}  // namespace ui
