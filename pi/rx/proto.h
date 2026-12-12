// Протокол PopkaDisplay: Mac ↔ Pi по UDP, порт 47200. Описание — docs/PROTOCOL.md; на Mac — mac/popkad/Protocol.swift.
// Числа — little-endian; время — нс, у каждой стороны свои часы (Mac — mach_absolute_time, Pi — CLOCK_MONOTONIC).
#pragma once
#include <cstdint>

namespace proto {

constexpr uint32_t MAGIC = 0x53444B50;  // "PKDS"
constexpr uint16_t PORT = 47200;
constexpr int PAYLOAD = 1200;           // байт кадра в пакете: пакет 1228 + 24 шифра + 28 IP/UDP — без дробления
constexpr uint32_t VERSION = 2;          // 2 — с шифрованием и сопряжением
constexpr size_t SEAL = 8 + 16;          // зашифрованное: + номер пакета (u64) + метка AES-GCM

enum Type : uint8_t { VIDEO = 1, HELLO = 2, MODE = 3, PING = 4, PONG = 5, RECOVER = 6, REPORT = 7, BYE = 8, NACK = 9,
                     CURSOR = 10, SHAPE = 11, SHAPE_NEED = 12, CURSOR_SHOWN = 13,
                     PAIR_START = 14, PAIR_COMMIT = 15, PAIR_KEY = 16, PAIR_REVEAL = 17, PAIR_CONFIRM = 18, PAIR_DONE = 19,
                     PAIR_ABORT = 20, BRIGHTNESS = 21, MOUSE = 22, KEYS = 23, INPUT_DEVS = 24, WALL = 25, WALL_ACK = 26,
                     IDLE = 27, AUDIO = 30, AUDIO_NACK = 31, AUDIO_STAT = 32, VIEW = 33,
                     MOVIE_OPEN = 34, MOVIE_TIME = 35, MOVIE_STOP = 36, MOVIE_STATE = 37,
                     SWITCH_KEYS = 41, MAC_WANT = 42, POWER_OFF = 44 };
// Открытые (до ключей сеанса): HELLO, MODE, PAIR_*. Остальные — зашифрованы: заголовок | u64 номер | тело | метка.
inline bool clearType(uint8_t t) { return t == HELLO || t == MODE || (t >= PAIR_START && t <= PAIR_ABORT); }
enum ModeStatus : uint8_t { PAIRED = 0, NEED_PAIRING = 1, BUSY = 2 };
// KEY — опорный; REFRESH — распаковывается и после потери (опорный или от подтверждённого LTR); RETX — дослан по NACK
enum VideoFlags : uint8_t { KEY = 1, REFRESH = 2, RETX = 4 };
enum Status : uint8_t { SHOWN = 1, REPLACED = 2, LOST = 3, WAIT_RECOVER = 4, DECODE_ERROR = 5, COMMIT_FAIL = 6 };

#pragma pack(push, 1)
struct Head { uint32_t magic; uint8_t type, flags; uint16_t session; };
// Mac → Pi: кусок кадра. frame — номер по порядку отправки (без дыр), capture — когда macOS показала бы кадр.
struct Video { Head h; uint32_t frame; uint16_t idx, cnt; uint32_t size; uint64_t capture; };
// Mac → Pi: «я здесь», раз в секунду; новый session — новый сеанс. Ключи Mac: постоянный и разовый сеанса; имя Mac.
struct Hello { Head h; uint32_t version; uint8_t macStatic[32], macEph[32]; uint8_t nameLen; char name[32]; };
// Pi → Mac, ответ на Hello: монитор Pi — режим, точная частота (мкГц), физический размер, имя из EDID; сопряжён ли
// этот Mac; ключи Pi: постоянный и разовый сеанса.
struct Mode {
  Head h;
  uint16_t width, height;
  uint32_t refresh_uhz;
  uint16_t mm_w, mm_h;
  char name[14];
  uint8_t status;
  uint8_t piStatic[32], piEph[32];
};
// Сопряжение: PAIR_COMMIT (Pi: отпечаток своего разового ключа), PAIR_KEY (Mac: разовый ключ), PAIR_REVEAL (Pi: сам
// ключ), PAIR_CONFIRM (Mac: HMAC — код совпал) — 32 байта; PAIR_DONE — итог и HMAC Pi.
struct Pair32 { Head h; uint8_t v[32]; };
struct PairDone { Head h; uint8_t ok; uint8_t v[32]; };
struct Ping { Head h; uint64_t t1; };                  // Mac → Pi
struct Pong { Head h; uint64_t t1, t2, t3; };          // Pi → Mac: t2 — пришёл, t3 — ушёл (часы Pi)
struct Recover { Head h; uint32_t frame; };             // Pi → Mac: кадр потерян — нужен кадр восстановления (REFRESH)
// Pi → Mac: недостающие пакеты кадра — n отрезков (первый, сколько); сколько = 0 — кадр не пришёл вовсе, весь.
struct NackRange { uint16_t first, count; };
struct Nack { Head h; uint32_t frame; uint16_t n, pad; NackRange r[64]; };
// Pi → Mac: судьба кадра (часы Pi): первый пакет, собран, распакован, отдан экрану, показан (обновление монитора).
struct Report { Head h; uint32_t frame; uint8_t status, pad[3]; uint64_t first, complete, decoded, commit, shown; };
// Mac → Pi: курсор. seq растёт; x, y — горячая точка в пикселях монитора; shape — номер формы; flags: CURSOR_PI —
// курсор на мониторе Pi и его ведёт мышь Pi (Pi рисует своё место, начиная с x, y — места после пакета мыши mouseSeq,
// пакеты мыши новее Pi досчитывает сам; 0 — не досчитывать), иначе — ведёт Mac (рисовать x, y); CURSOR_ACCEL —
// ускорение мыши; t — когда снято (Mac); speed — множитель скорости мыши × 1000; scale — пикселей монитора в точке
// Mac × 1000 (docs/STREAM.md, «Курсор мыши Малинки»).
enum CursorFlags : uint8_t { CURSOR_PI = 1, CURSOR_ACCEL = 2 };
struct Cursor { Head h; uint32_t seq; int16_t x, y; uint32_t shape; uint8_t visible, flags, pad[2]; uint64_t t;
                uint16_t speed, scale; uint32_t mouseSeq; };
// Mac → Pi: форма курсора кусками: ARGB8888 (альфа умножена), w × h, горячая точка; кусок — до 1200 байт.
struct Shape { Head h; uint32_t shape; uint16_t w, hgt; int16_t hotX, hotY; uint16_t chunk, chunks; };
struct ShapeNeed { Head h; uint32_t shape; };          // Pi → Mac: этой формы нет — прислать
struct CursorShown { Head h; uint32_t seq; uint64_t latch, vblank; };   // Pi → Mac: положение seq показано (часы Pi)
// Яркость монитора, % (DDC/CI): Mac → Pi — поставить; Pi → Mac — нынешняя, ok = монитор отвечает (0 — не умеет).
struct Brightness { Head h; uint8_t percent, ok, pad[2]; };
// Pi → Mac: мышь, подключённая к Pi. seq растёт (повтор того же seq — дубликат, Mac его пропускает); сдвиг — в
// отсчётах мыши; колёса — в 1/120 щелчка; кнопки — нынешние (бит 0 — левая, 1 — правая, 2 — средняя, 3 — назад,
// 4 — вперёд); t — когда случилось (часы Pi). flags MOUSE_OWN — курсор ведёт Pi: x, y — его место (1/8 пикселя
// монитора, уже с ускорением и сглаживанием), ex, ey — сколько мышь упёрлась в край (пиксели; за краем может быть
// другой экран Mac). Мышь остановилась, а курсор доезжает (сглаживание) — такие же пакеты без сдвига.
// Pi → Mac: клавиша клавиатуры, подключённой к Pi. seq растёт (повтор того же seq — дубликат); code — код Linux
// (input-event-codes.h); value: 0 — отпущена, 1 — нажата, 2 — повтор зажатой; flags: 1 — клавиатура Apple (⌥ и ⌘
// на местах Mac); t — когда (часы Pi).
struct KeyMsg { Head h; uint32_t seq; uint16_t code; uint8_t value, flags; uint64_t t; };
// Pi → Mac: что подключено к Pi (мышь, клавиатуры) — в начале сеанса, при перемене и раз в 5 с. kind: 1 — мышь,
// 2 — клавиатура, 3 — мультимедийные клавиши; bus — шина ядра (3 — USB, 5 — Bluetooth); vendor — производитель
// (Apple: 0x05AC по USB, 0x004C по Bluetooth); name — имя устройства, UTF-8, обрезано.
struct InputDevEntry { uint8_t kind, bus; uint16_t vendor; char name[40]; };
static constexpr int MAX_INPUT_DEVS = 8;
struct InputDevs { Head h; uint8_t count, pad[3]; InputDevEntry dev[MAX_INPUT_DEVS]; };
enum MouseFlags : uint8_t {
  MOUSE_OWN = 1,
};
struct MouseMsg { Head h; uint32_t seq; int16_t dx, dy, wheel, hwheel; uint8_t buttons, flags, pad[2]; uint64_t t;
                  int16_t x, y, ex, ey; };
// Mac → Pi: обои экрана Малинки — опорный кадр HEVC кусками до 1200 байт (после заголовка); id — номер обоев.
struct WallChunk { Head h; uint32_t id; uint16_t idx, cnt; uint32_t size; };
// Pi → Mac: каких кусков обоев id нет (до 256); n = 0 — все пришли, обои записаны.
static constexpr int MAX_WALL_MISSING = 256;
struct WallAck { Head h; uint32_t id; uint16_t n; uint16_t idx[MAX_WALL_MISSING]; };
// Mac → Pi: монитор без трансляции — dim 1: приглушить до percent %, 0: выключить; через delay секунд после ухода
// картинки (-1 — никогда). Pi помнит (/var/lib/popka-rx/idle).
struct IdleMsg { Head h; uint8_t dim, percent, pad[2]; int32_t delay; };
// Звук монитора (docs/AUDIO.md). Mac → Pi: кусок PCM, 48 кГц стерео, 24 бита (3 байта на отсчёт, little-endian,
// левый, правый); seq растёт на 1 на кусок, frames — кадров в куске (до AUDIO_FRAMES). Дослан по дозапросу — flags 1.
static constexpr int AUDIO_FRAMES = 200;
struct AudioMsg { Head h; uint32_t seq; uint16_t frames; uint8_t format, flags; };   // дальше frames × 6 байт
// Pi → Mac: каких кусков нет — count подряд с first.
struct AudioNack { Head h; uint32_t first; uint16_t count, pad; };
// Pi → Mac, 4 раза в секунду, пока идёт звук: fill — запас (кадров в очереди до HDMI, среднее за отрезок),
// delay — кадров в буфере ALSA; played — кадров сыграно; gaps — кусков закрыто тишиной; late — пришло поздно;
// underruns — запас кончился (звук прерывался).
struct AudioStat { Head h; int32_t fill; uint32_t delay, played, gaps, late, underruns; };
// Mac → Pi: как повёрнут монитор, по часовой: 0, 90, 180, 270 (docs/ROTATION.md). Курсор и мышь — в положении «как
// видит человек», кадры уже повёрнуты Mac; Pi поворачивает свой курсор и свои экраны. Pi помнит (/var/lib/popka-rx/rotation).
// flags — для планшета (бит 0 — поворачиваться по датчику); Pi их не смотрит.
struct ViewMsg { Head h; uint16_t rotation, flags; uint32_t pad2; };
// Видео на экран (docs/VIDEO.md). Линия времени: в момент at (часы приёмника, нс — Mac пересчитал свои) слышен кадр
// media (мкс от начала фильма); rate — скорость в тысячных (1000 — обычная, 0 — пауза). sid — номер видео от страницы.
// MovieOpen — открыть по адресу (UTF-8, len байт после заголовка) и сразу линия времени; Mac повторяет, пока нет
// MovieState с этим sid. MovieTime — новая линия (повтор безвреден). MovieStop — убрать видео, вернуть обои и часы.
struct MovieTime { Head h; uint32_t sid; int32_t rate; int64_t media; uint64_t at; };
struct MovieOpen { Head h; uint32_t sid; int32_t rate; int64_t media; uint64_t at; uint16_t len, pad; uint32_t pad2; };
struct MovieStop { Head h; uint32_t sid, pad; };
// Приёмник → Mac: что с видео (Movie::State: 1 открываю, 2 готов кадр media, 3 первый кадр на экране, 4 не успеваю,
// 5 снова успеваю, 6 ошибка — текст после, 7 конец файла, 8 убрано); при перемене и раз в секунду.
struct MovieState { Head h; uint32_t sid; uint8_t state, len; uint16_t pad; int64_t media; };
// Mac → Pi: on 1 — F2 и замочек клавиатуры Pi переключают монитор (крышка MacBook закрыта, на мониторе не видео):
// F2 — стол Mac (MAC_WANT), замочек — заставка; 0 — обычные клавиши. В начале сеанса, при перемене и раз в секунду.
struct SwitchKeys { Head h; uint8_t on, pad[7]; };
// Pi → Mac: what MAC_DESK — нажали F2: «стол Mac — на монитор»; MAC_LOCK — замочек: «запри Mac, монитор — на
// заставку». seq растёт; трижды (сейчас, через 3 и 10 мс) тем же номером.
enum MacWantWhat : uint8_t { MAC_DESK = 0, MAC_LOCK = 1 };
struct MacWant { Head h; uint32_t seq; uint8_t what, pad[3]; };
// Mac → Pi: выключись (настройки Mac, «Выключить Малинку»): Pi завершает систему — потом её можно выдернуть из
// розетки. Mac шлёт трижды; повтор безвреден.
struct PowerOff { Head h; uint8_t pad[8]; };
#pragma pack(pop)

static_assert(sizeof(Video) == 28 && sizeof(Mode) == 99 && sizeof(Hello) == 109 && sizeof(Report) == 56 && sizeof(Cursor) == 40 &&
              sizeof(Shape) == 24 && sizeof(CursorShown) == 28 && sizeof(Brightness) == 12 &&
              sizeof(MouseMsg) == 40 && sizeof(KeyMsg) == 24 && sizeof(InputDevs) == 364 && sizeof(WallChunk) == 20 && sizeof(IdleMsg) == 16 &&
              sizeof(AudioMsg) == 16 && sizeof(AudioNack) == 16 && sizeof(AudioStat) == 32 && sizeof(ViewMsg) == 16 &&
              sizeof(MovieTime) == 32 && sizeof(MovieOpen) == 40 && sizeof(MovieStop) == 16 && sizeof(MovieState) == 24 &&
              sizeof(SwitchKeys) == 16 && sizeof(MacWant) == 16 && sizeof(PowerOff) == 16,
              "размеры протокола");

}  // namespace proto
