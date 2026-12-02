#include "ui.h"

#include "gfx_min.h"

#include <algorithm>
#include <cmath>
#include <ctime>
#include <vector>

namespace ui {

// Шрифт — Google Sans (лежит в системе с лицензией OFL; у Google Sans Flex кириллица неполная), нет его — DejaVu Sans.
static const char* FONT = "Google Sans, DejaVu Sans";

static bool ru = false;
void setLang(const char* lang) { ru = lang && (lang[0] == 'r' || lang[0] == 'R') && (lang[1] == 'u' || lang[1] == 'U'); }
const char* tr(const char* en, const char* r) { return ru ? r : en; }

namespace {
struct Ctx {
  cairo_surface_t* s;
  cairo_t* cr;
  double k;   // размер — от высоты монитора: макеты рассчитаны на 1440 строк
  Ctx(const Canvas& c, double scale = 0) {
    s = cairo_image_surface_create_for_data(c.px, CAIRO_FORMAT_ARGB32, c.w, c.h, c.stride);
    cr = cairo_create(s);
    k = scale > 0 ? scale : c.h / 1440.0;
  }
  ~Ctx() {
    cairo_surface_flush(s);
    cairo_destroy(cr);
    cairo_surface_destroy(s);
  }
  void fill(double r, double g, double b) {
    cairo_set_operator(cr, CAIRO_OPERATOR_SOURCE);
    cairo_set_source_rgba(cr, r, g, b, 1);
    cairo_paint(cr);
    cairo_set_operator(cr, CAIRO_OPERATOR_OVER);
  }
  // Текст: x, y — левый верх; align: 0 — от x, 1 — по центру x, 2 — до x. Возвращает высоту строки. maxW > 0 — не
  // шире (пикселей): иначе шрифт мельче (другой шрифт, не Google Sans, шире — DejaVu Sans, docs/INSTALL-PI.md).
  int text(const std::string& t, const char* weight, double px, double x, double y, uint32_t rgb, int align = 0, int maxW = 0) {
    char desc[128];
    snprintf(desc, sizeof desc, "%s %s %dpx", FONT, weight, int(px * k));
    PangoFontDescription* fd = pango_font_description_from_string(desc);
    PangoLayout* l = pango_cairo_create_layout(cr);
    pango_layout_set_font_description(l, fd);
    pango_layout_set_text(l, t.c_str(), -1);
    int w = 0, h = 0;
    pango_layout_get_pixel_size(l, &w, &h);
    if (maxW > 0 && w > maxW) {
      pango_font_description_set_absolute_size(fd, std::floor(px * k * maxW / w) * PANGO_SCALE);
      pango_layout_set_font_description(l, fd);
      pango_layout_get_pixel_size(l, &w, &h);
    }
    double ox = align == 1 ? x - w / 2.0 : align == 2 ? x - w : x;
    cairo_set_source_rgba(cr, ((rgb >> 16) & 255) / 255.0, ((rgb >> 8) & 255) / 255.0, (rgb & 255) / 255.0, 1);
    cairo_move_to(cr, ox, y);
    pango_cairo_show_layout(cr, l);
    g_object_unref(l);
    pango_font_description_free(fd);
    return h;
  }
};

}  // namespace

// Часы на обоях — вид и размеры часов прошлого проекта без дока (выбор пользователя): цифры Google Sans Flex 150 точек,
// тонкие (300), скруглённые (ROND 100), одной ширины; на 16 точек ниже — дата капсом Google Sans 19 точек (500),
// разрядка 0,1, прозрачность 85 %; тёплый белый; мягкая тень — размытая (7 точек) альфа надписей, чёрным, на 2 точки
// ниже, 42 %. Поля под тень — 28 точек.
Size lockClock(const Canvas& c, double pt) {
  static const char* DAY_RU[] = {"ВОСКРЕСЕНЬЕ", "ПОНЕДЕЛЬНИК", "ВТОРНИК", "СРЕДА", "ЧЕТВЕРГ", "ПЯТНИЦА", "СУББОТА"};
  static const char* MON_RU[] = {"ЯНВАРЯ", "ФЕВРАЛЯ", "МАРТА", "АПРЕЛЯ", "МАЯ", "ИЮНЯ",
                                 "ИЮЛЯ", "АВГУСТА", "СЕНТЯБРЯ", "ОКТЯБРЯ", "НОЯБРЯ", "ДЕКАБРЯ"};
  static const char* DAY_EN[] = {"SUNDAY", "MONDAY", "TUESDAY", "WEDNESDAY", "THURSDAY", "FRIDAY", "SATURDAY"};
  static const char* MON_EN[] = {"JANUARY", "FEBRUARY", "MARCH", "APRIL", "MAY", "JUNE",
                                 "JULY", "AUGUST", "SEPTEMBER", "OCTOBER", "NOVEMBER", "DECEMBER"};
  struct Line { const char* family; double size; int weight; double spacing, alpha; std::string text; };
  time_t now = time(nullptr);
  tm t{};
  localtime_r(&now, &t);
  char hm[16];
  snprintf(hm, sizeof hm, "%02d:%02d", t.tm_hour, t.tm_min);
  // дата: «ВТОРНИК · 24 НОЯБРЯ» или «TUESDAY · NOVEMBER 24»
  const std::string date = ru ? std::string(DAY_RU[t.tm_wday]) + " · " + std::to_string(t.tm_mday) + " " + MON_RU[t.tm_mon]
                              : std::string(DAY_EN[t.tm_wday]) + " · " + MON_EN[t.tm_mon] + " " + std::to_string(t.tm_mday);
  Line lines[2] = {{"Google Sans Flex", 150, 300, 0, 1, hm}, {"Google Sans", 19, 500, 0.1, 0.85, date}};
  const int pad = int(std::ceil(28 * pt));
  // разметка: шрифт с осями (вес, скругление, оптический размер), цифры одной ширины, разрядка — в 1/1024 пункта
  std::vector<uint32_t> fg(size_t(c.w) * c.h, 0);
  cairo_surface_t* s = cairo_image_surface_create_for_data(reinterpret_cast<unsigned char*>(fg.data()), CAIRO_FORMAT_ARGB32, c.w, c.h, c.w * 4);
  cairo_t* cr = cairo_create(s);
  double y = pad, right = 0;
  for (int i = 0; i < 2; i++) {
    const Line& l = lines[i];
    double px = l.size * pt;
    char head[256];
    snprintf(head, sizeof head, "<span font=\"%s %.1fpx @wght=%d,ROND=100,opsz=%d\" font_features=\"tnum=1\" letter_spacing=\"%d\">",
             l.family, px, l.weight, int(std::clamp(px, 6.0, 144.0)), int(l.spacing * px * 1024 * 0.75));
    std::string m = head + l.text + "</span>";
    PangoLayout* lay = pango_cairo_create_layout(cr);
    pango_layout_set_markup(lay, m.c_str(), -1);
    PangoRectangle ink{}, logical{};
    pango_layout_get_pixel_extents(lay, &ink, &logical);
    if (i == 1) y += 16 * pt;   // дата — на 16 точек ниже цифр
    cairo_set_source_rgba(cr, 0xEC / 255.0, 0xE9 / 255.0, 0xE3 / 255.0, l.alpha);   // тёплый белый оболочки прошлого проекта
    cairo_move_to(cr, pad - ink.x, y - ink.y);   // левый верх чернил — на поле от края
    pango_cairo_show_layout(cr, lay);
    g_object_unref(lay);
    y += ink.height;
    right = std::max(right, double(pad + ink.width));
  }
  cairo_surface_flush(s);
  cairo_destroy(cr);
  cairo_surface_destroy(s);
  const int w = std::min(c.w, int(std::ceil(right)) + pad), h = std::min(c.h, int(std::ceil(y)) + pad);
  // тень: альфа надписей, размытая трижды скользящим средним (почти гаусс), на 2 точки ниже
  std::vector<float> a(size_t(w) * h), tmp(a.size());
  for (int yy = 0; yy < h; yy++)
    for (int x = 0; x < w; x++) a[size_t(yy) * w + x] = float(fg[size_t(yy) * c.w + x] >> 24) / 255.0f;
  const int r = std::max(1, int(7 * pt / 3));
  for (int pass = 0; pass < 3; pass++) {
    for (int yy = 0; yy < h; yy++) {   // по строкам
      const float* in = &a[size_t(yy) * w];
      float* out = &tmp[size_t(yy) * w];
      float sum = 0;
      for (int x = -r; x <= r; x++) sum += in[std::clamp(x, 0, w - 1)];
      for (int x = 0; x < w; x++) {
        out[x] = sum / (2 * r + 1);
        sum += in[std::min(w - 1, x + r + 1)] - in[std::max(0, x - r)];
      }
    }
    for (int x = 0; x < w; x++) {   // по столбцам
      float sum = 0;
      for (int yy = -r; yy <= r; yy++) sum += tmp[size_t(std::clamp(yy, 0, h - 1)) * w + x];
      for (int yy = 0; yy < h; yy++) {
        a[size_t(yy) * w + x] = sum / (2 * r + 1);
        sum += tmp[size_t(std::min(h - 1, yy + r + 1)) * w + x] - tmp[size_t(std::max(0, yy - r)) * w + x];
      }
    }
  }
  const int dy = int(std::lround(2 * pt));
  for (int yy = 0; yy < h; yy++) {
    uint32_t* row = reinterpret_cast<uint32_t*>(c.px + size_t(yy) * c.stride);
    for (int x = 0; x < w; x++) {
      uint32_t f = fg[size_t(yy) * c.w + x];
      double fa = (f >> 24) / 255.0, sa = yy >= dy ? 0.42 * a[size_t(yy - dy) * w + x] : 0;
      // альфа умножена: цвет — надписи, тень чёрная — добавляет только непрозрачность
      row[x] = uint32_t(std::lround((fa + sa * (1 - fa)) * 255)) << 24 | (f & 0xFFFFFF);
    }
  }
  return Size{w, h, pad};
}

void pairing(const Canvas& c, const std::string& host, const std::string& macName, const std::string& code, int secondsLeft) {
  Ctx x(c);
  x.fill(0, 0, 0);
  double cx = c.w / 2.0, k = x.k;
  x.text("PopkaDisplay · " + host, "Regular", 44, cx, 300 * k, 0xAEAEB2, 1);
  x.text(ru ? "«" + macName + "» хочет стать вашим вторым экраном" : "“" + macName + "” wants to use this display", "Medium", 64, cx, 400 * k, 0xF5F5F7, 1);
  std::string spaced = code.size() == 6 ? code.substr(0, 3) + " " + code.substr(3) : code;
  x.text(spaced, "Bold", 300, cx, 540 * k, 0xFFFFFF, 1);
  char hint[128];
  snprintf(hint, sizeof hint, tr("Enter this code on your Mac · expires in %d s", "Введите этот код на Mac · действует ещё %d с"), secondsLeft);
  x.text(hint, "Regular", 44, cx, 960 * k, 0xAEAEB2, 1);
}

void paired(const Canvas& c, const std::string& macName) {
  Ctx x(c);
  x.fill(0, 0, 0);
  double cx = c.w / 2.0, k = x.k;
  cairo_set_source_rgba(x.cr, 0.19, 0.82, 0.35, 1);   // зелёный круг с галочкой
  cairo_new_sub_path(x.cr);
  cairo_arc(x.cr, cx, 560 * k, 110 * k, 0, 2 * M_PI);
  cairo_fill(x.cr);
  cairo_set_source_rgba(x.cr, 0.04, 0.12, 0.06, 1);
  cairo_set_line_width(x.cr, 22 * k);
  cairo_move_to(x.cr, cx - 52 * k, 562 * k);
  cairo_line_to(x.cr, cx - 14 * k, 600 * k);
  cairo_line_to(x.cr, cx + 54 * k, 520 * k);
  cairo_stroke(x.cr);
  x.text(ru ? "Сопряжено с «" + macName + "»" : "Paired with “" + macName + "”", "Medium", 64, cx, 740 * k, 0xF5F5F7, 1);
  x.text(tr("the Mac screen will appear in a moment", "сейчас появится экран Mac"), "Regular", 44, cx, 840 * k, 0xAEAEB2, 1);
}

void banner(const Canvas& c, double k, const std::string& title, const std::string& sub) {
  Ctx x(c, k);
  cairo_set_operator(x.cr, CAIRO_OPERATOR_SOURCE);
  cairo_set_source_rgba(x.cr, 0, 0, 0, 0);
  cairo_paint(x.cr);
  cairo_set_operator(x.cr, CAIRO_OPERATOR_OVER);
  double r = 26 * k, w = c.w, h = c.h;
  cairo_new_sub_path(x.cr);
  cairo_arc(x.cr, w - r, r, r, -M_PI / 2, 0);
  cairo_arc(x.cr, w - r, h - r, r, 0, M_PI / 2);
  cairo_arc(x.cr, r, h - r, r, M_PI / 2, M_PI);
  cairo_arc(x.cr, r, r, r, M_PI, 3 * M_PI / 2);
  cairo_close_path(x.cr);
  cairo_set_source_rgba(x.cr, 0.11, 0.11, 0.12, 0.9);
  cairo_fill(x.cr);
  cairo_arc(x.cr, 50 * k, h / 2, 11 * k, 0, 2 * M_PI);   // оранжевая точка — как в строке меню Mac
  cairo_set_source_rgba(x.cr, 1.0, 0.62, 0.04, 1);
  cairo_fill(x.cr);
  const int room = int(w - 82 * k - 26 * k);   // от текста до правого края — как от точки до левого
  x.text(title, "Medium", 38, 82 * k, 18 * k, 0xF5F5F7, 0, room);
  x.text(sub, "Regular", 27, 82 * k, 66 * k, 0xAEAEB2, 0, room);
}

}  // namespace ui
