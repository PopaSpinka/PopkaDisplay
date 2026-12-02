// Своё описание того немногого из cairo, pango и gobject, чем рисуются экраны Pi (часы, код сопряжения).
// Библиотеки — системные (Raspberry Pi OS: libcairo2, libpango-1.0-0, libpangocairo-1.0-0), заголовков в системе
// нет и не нужно: только эти функции, по их документации.
#pragma once

extern "C" {
typedef struct _cairo cairo_t;
typedef struct _cairo_surface cairo_surface_t;
typedef enum { CAIRO_FORMAT_ARGB32 = 0 } cairo_format_t;   // в памяти — B, G, R, A, альфа умножена: как DRM ARGB8888
typedef enum { CAIRO_OPERATOR_CLEAR = 0, CAIRO_OPERATOR_SOURCE = 1, CAIRO_OPERATOR_OVER = 2 } cairo_operator_t;

cairo_surface_t* cairo_image_surface_create_for_data(unsigned char* data, cairo_format_t format, int width, int height, int stride);
void cairo_surface_flush(cairo_surface_t* surface);
void cairo_surface_destroy(cairo_surface_t* surface);
int cairo_surface_write_to_png(cairo_surface_t* surface, const char* filename);
cairo_t* cairo_create(cairo_surface_t* target);
void cairo_destroy(cairo_t* cr);
void cairo_set_operator(cairo_t* cr, cairo_operator_t op);
void cairo_set_source_rgba(cairo_t* cr, double red, double green, double blue, double alpha);
void cairo_paint(cairo_t* cr);
void cairo_move_to(cairo_t* cr, double x, double y);
void cairo_line_to(cairo_t* cr, double x, double y);
void cairo_new_sub_path(cairo_t* cr);
void cairo_arc(cairo_t* cr, double xc, double yc, double radius, double angle1, double angle2);
void cairo_arc_negative(cairo_t* cr, double xc, double yc, double radius, double angle1, double angle2);
void cairo_close_path(cairo_t* cr);
void cairo_fill(cairo_t* cr);
void cairo_set_line_width(cairo_t* cr, double width);
void cairo_stroke(cairo_t* cr);
void cairo_fill_preserve(cairo_t* cr);
void cairo_stroke_preserve(cairo_t* cr);
void cairo_new_path(cairo_t* cr);
void cairo_save(cairo_t* cr);
void cairo_restore(cairo_t* cr);
void cairo_translate(cairo_t* cr, double tx, double ty);
void cairo_scale(cairo_t* cr, double sx, double sy);
void cairo_rotate(cairo_t* cr, double angle);
void cairo_rectangle(cairo_t* cr, double x, double y, double width, double height);
typedef enum { CAIRO_LINE_CAP_BUTT = 0, CAIRO_LINE_CAP_ROUND = 1 } cairo_line_cap_t;
typedef enum { CAIRO_LINE_JOIN_MITER = 0, CAIRO_LINE_JOIN_ROUND = 1 } cairo_line_join_t;
void cairo_set_line_cap(cairo_t* cr, cairo_line_cap_t cap);
void cairo_set_line_join(cairo_t* cr, cairo_line_join_t join);

typedef struct _PangoLayout PangoLayout;
typedef struct _PangoFontDescription PangoFontDescription;
PangoLayout* pango_cairo_create_layout(cairo_t* cr);
void pango_cairo_show_layout(cairo_t* cr, PangoLayout* layout);
void pango_layout_set_text(PangoLayout* layout, const char* text, int length);
void pango_layout_set_font_description(PangoLayout* layout, const PangoFontDescription* desc);
void pango_layout_get_pixel_size(PangoLayout* layout, int* width, int* height);
typedef struct { int x, y, width, height; } PangoRectangle;
void pango_layout_set_markup(PangoLayout* layout, const char* markup, int length);   // шрифт с осями, разрядка, tnum
void pango_layout_get_pixel_extents(PangoLayout* layout, PangoRectangle* ink, PangoRectangle* logical);
PangoFontDescription* pango_font_description_from_string(const char* str);
void pango_font_description_free(PangoFontDescription* desc);
void pango_font_description_set_absolute_size(PangoFontDescription* desc, double size);   // в 1/PANGO_SCALE пикселя
constexpr int PANGO_SCALE = 1024;
void g_object_unref(void* object);
}
