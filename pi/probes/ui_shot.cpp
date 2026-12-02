// Снимки своих экранов Pi в PNG (тем же кодом, что рисует на монитор): ui_shot папка (язык — POPKA_LANG, как у службы)
#include "../rx/gfx_min.h"
#include "../rx/ui.h"
#include <cstdlib>
#include <string>
#include <vector>
extern "C" int cairo_surface_write_to_png(cairo_surface_t*, const char*);
static void save(const ui::Canvas& c, const std::string& path) {
  cairo_surface_t* s = cairo_image_surface_create_for_data(c.px, CAIRO_FORMAT_ARGB32, c.w, c.h, c.stride);
  cairo_surface_write_to_png(s, path.c_str());
  cairo_surface_destroy(s);
}
int main(int argc, char** argv) {
  std::string dir = argc > 1 ? argv[1] : ".";
  ui::setLang(getenv("POPKA_LANG"));
  int w = 2560, h = 1440;
  std::vector<uint8_t> px(size_t(w) * h * 4);
  ui::Canvas c{px.data(), w, h, w * 4};
  {   // часы экрана «Mac нет» — на сером, чтобы видеть тень (на мониторе — поверх обоев)
    std::vector<uint8_t> cp(size_t(w / 2) * (h / 3) * 4);
    ui::Canvas cc{cp.data(), w / 2, h / 3, w / 2 * 4};
    ui::Size sz = ui::lockClock(cc, w / 1600.0);
    for (int y = 0; y < sz.h; y++)
      for (int x = 0; x < sz.w; x++) {
        uint8_t* q = &cp[(size_t(y) * (w / 2) + x) * 4];
        for (int k = 0; k < 3; k++) q[k] = uint8_t(q[k] + 0x70 * (255 - q[3]) / 255);
        q[3] = 255;
      }
    ui::Canvas out{cp.data(), sz.w, sz.h, w / 2 * 4};
    save(out, dir + "/clock.png");
  }
  ui::pairing(c, "raspberrypi", "MacBook Pro", "482917", 115); save(c, dir + "/pairing.png");
  ui::paired(c, "MacBook Pro");                      save(c, dir + "/paired.png");
  int bw = h * 760 / 1440, bh = h * 120 / 1440;
  std::vector<uint8_t> bp(size_t(bw) * bh * 4);
  ui::Canvas b{bp.data(), bw, bh, bw * 4};
  ui::banner(b, h / 1440.0, ui::tr("No connection to Mac", "Нет связи с Mac"),
             ui::tr("The picture comes back once the network does", "Картинка вернётся сама, как только Wi‑Fi оживёт"));
  save(b, dir + "/banner.png");
  return 0;
}
