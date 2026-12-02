// Яркость и питание монитора по DDC/CI (стандарт VESA: провод DDC в том же HDMI, монитор — адрес 0x37, яркость — код
// 0x10, питание — 0xD6: 1 — включён, 4 — дежурный, 5 — выключен кнопкой; монитор отвечает и выключенным).
// Каждая команда монитору — ~50 мс, поэтому своим потоком: показ кадров не ждёт. Ползунок шлёт много значений —
// яркость идёт к последнему ходом (запись раз в 20 мс, Ddc::follow). docs/PI.md, «Яркость».
#pragma once
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <mutex>
#include <string>
#include <thread>

class Ddc {
 public:
  bool open();                // шина DDC подключённого HDMI (нужен модуль i2c-dev); false — нет
  void close();
  void query();               // узнать нынешнюю яркость (приглушено нами — Mac узнает ту, к которой вернётся)
  void set(int percent);      // поставить (0…100): плавно, от нынешней — ход к новому значению с ползунка сразу
  void powerOn();             // монитор выключен (кнопкой) — включить; потом яркость читается после него
  // Без трансляции (docs/PI.md, «Без трансляции»): плавно к percent от наибольшей за 0,7 с — нынешняя запоминается
  // (и на диске: служба упала — следующий запуск вернёт); restore — плавно к ней за 0,7 с. Посреди перехода просят
  // обратное — разворот с того места.
  void dim(int percent);
  void restore();
  void hold();                // приглушение — стоп там, где есть (картинка пришла посреди ухода; restore — потом, с ней)
  bool dimFailed();           // монитор не ответил — приглушить не вышло (тогда лучше выключить)
  // Новое о яркости (после query/set): true — есть; ok — монитор отвечает, percent — нынешняя.
  bool take(int& percent, bool& ok);
  const std::string& bus() const { return bus_; }

 private:
  void loop();
  bool get(uint8_t code, int& cur, int& max);
  bool getRetry(int& cur, int& max);
  bool put(uint8_t code, int value);
  void dimNow(int percent);
  void restoreNow();
  int glide(int from, int to, int ms, bool toDim);   // шаги раз в 20 мс; вернёт, на чём остановились
  void follow(int target);    // ползунок: к target шагами раз в 20 мс, новое значение — сразу к нему
  void settle(int target);
  void saveDimmed();
  int fd_ = -1;
  std::string bus_;
  std::thread th_;
  std::mutex m_;
  std::condition_variable cv_;
  bool stop_ = false, wantQuery_ = false, wantPower_ = false, haveNews_ = false, ok_ = false;
  int want_ = -1, percent_ = 0, max_ = 100;
  int dimTo_ = -1;                       // просят приглушить (процент)
  bool restore_ = false, failed_ = false, hold_ = false;
  bool dimmed_ = false;                  // приглушено нами; prev_ — какая была (единицы монитора)
  int prev_ = 0, last_ = -1;             // last_ — последнее записанное
  int level_ = -1;                       // яркость сейчас (единицы монитора): записанная или прочитанная; −1 — не знаем
  std::chrono::steady_clock::time_point levelAt_{};   // когда прочитана у монитора
};
