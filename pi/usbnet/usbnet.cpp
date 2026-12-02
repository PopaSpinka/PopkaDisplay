// popka-usbnet — провод USB Mac ↔ Pi (docs/CABLE.md). Mac, воткнутый кабелем в USB-порт Pi (синий, USB 3), сам
// выставляет сетевые функции USB NCM (стандарт USB-сети; на Mac — без драйверов), но драйвер ядра cdc_ncm их не берёт:
// у функции нет канала уведомлений (bind() failure). Здесь — свой хост NCM обычной программой: usbfs (/dev/bus/usb,
// интерфейс ядра к USB) и виртуальная сетевая карта TAP «popka-usb». Кадры Ethernet ↔ блоки NTB16 (NCM 1.0).
// Есть мост br0 (Pi — мост к роутеру, bridge.sh) — popka-usb входит в него: Mac получает адрес и интернет от роутера
// по проводу. Mac пропал — выход (systemd перезапустит, служба ждёт Mac снова).
#include <dirent.h>
#include <fcntl.h>
#include <linux/if.h>
#include <linux/sockios.h>
#include <linux/if_tun.h>
#include <linux/usbdevice_fs.h>
#include <poll.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <unistd.h>

#include <atomic>
#include <cerrno>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <string>
#include <thread>
#include <vector>

static constexpr const char* IFNAME = "popka-usb";
static constexpr uint32_t NTH16 = 0x484D434E, NDP16 = 0x304D434E, NDP16_CRC = 0x314D434E;   // NCMH NCM0 NCM1

static std::string readFile(const std::string& p) {
  std::ifstream f(p);
  std::string s;
  std::getline(f, s);
  return s;
}

struct Found { std::string path; int ctrl = -1, data = -1; };

// Mac на USB: производитель Apple (05ac), функция NCM (класс 2, подкласс 13) — первая (у Mac их две).
static Found findMac() {
  Found f;
  DIR* d = opendir("/sys/bus/usb/devices");
  if (!d) return f;
  while (dirent* e = readdir(d)) {
    std::string n = e->d_name, base = "/sys/bus/usb/devices/" + n;
    if (n.find(':') != std::string::npos || readFile(base + "/idVendor") != "05ac") continue;
    for (int i = 0; i < 8 && f.ctrl < 0; i++) {
      std::string in = base + "/" + n + ":1." + std::to_string(i);
      if (readFile(in + "/bInterfaceClass") == "02" && readFile(in + "/bInterfaceSubClass") == "0d") { f.ctrl = i; f.data = i + 1; }
    }
    if (f.ctrl >= 0) {
      char p[64];
      snprintf(p, sizeof p, "/dev/bus/usb/%03d/%03d", atoi(readFile(base + "/busnum").c_str()), atoi(readFile(base + "/devnum").c_str()));
      f.path = p;
      break;
    }
  }
  closedir(d);
  return f;
}

static int control(int fd, uint8_t type, uint8_t req, uint16_t value, uint16_t index, void* data, uint16_t len) {
  usbdevfs_ctrltransfer c{};
  c.bRequestType = type; c.bRequest = req; c.wValue = value; c.wIndex = index; c.wLength = len; c.timeout = 1000; c.data = data;
  return ioctl(fd, USBDEVFS_CONTROL, &c);
}

static int bulk(int fd, unsigned ep, void* data, unsigned len, unsigned timeoutMs) {
  usbdevfs_bulktransfer b{};
  b.ep = ep; b.len = len; b.timeout = timeoutMs; b.data = data;
  return ioctl(fd, USBDEVFS_BULK, &b);
}

struct Ntb { uint32_t inMax = 16384; uint16_t outDiv = 4, outRem = 0, outAlign = 4, outMaxDg = 0; uint32_t outMax = 16384; };

int main() {
  setvbuf(stderr, nullptr, _IOLBF, 0);
  Found f;
  for (int i = 0; (f = findMac()).ctrl < 0; i++) {   // ждать Mac (молча — пишем раз)
    if (i == 0) fprintf(stderr, "жду Mac на USB (кабель в синий порт Pi)\n");
    sleep(1);
  }
  int fd = open(f.path.c_str(), O_RDWR);
  if (fd < 0) { fprintf(stderr, "%s не открыть: %s\n", f.path.c_str(), strerror(errno)); return 1; }

  // описания устройства: MAC (строка iMACAddress функции Ethernet), концы bulk данных во втором варианте интерфейса
  std::vector<uint8_t> desc(4096);
  ssize_t dn = read(fd, desc.data(), desc.size());
  int macIdx = -1, epIn = -1, epOut = -1, curIf = -1, curAlt = -1;
  for (ssize_t o = 0; o + 2 <= dn && desc[o] >= 2; o += desc[o]) {
    uint8_t len = desc[o], type = desc[o + 1];
    if (type == 4 && len >= 9) { curIf = desc[o + 2]; curAlt = desc[o + 3]; }
    if (type == 0x24 && len >= 13 && desc[o + 2] == 0x0F && curIf == f.ctrl) macIdx = desc[o + 3];
    if (type == 5 && len >= 7 && curIf == f.data && curAlt == 1 && (desc[o + 3] & 3) == 2) {
      if (desc[o + 2] & 0x80) epIn = desc[o + 2]; else epOut = desc[o + 2];
    }
  }
  if (epIn < 0 || epOut < 0) { fprintf(stderr, "у функции NCM нет концов bulk\n"); return 1; }

  for (int ifno : {f.ctrl, f.data}) {   // драйвер ядра (если взялся) — отпустить, интерфейс — себе
    usbdevfs_ioctl dc{ifno, USBDEVFS_DISCONNECT, nullptr};
    ioctl(fd, USBDEVFS_IOCTL, &dc);
    unsigned n = unsigned(ifno);
    if (ioctl(fd, USBDEVFS_CLAIMINTERFACE, &n) != 0) { fprintf(stderr, "интерфейс %d не взять: %s\n", ifno, strerror(errno)); return 1; }
  }

  uint8_t mac[6] = {0x02, 0x50, 0x4b, 0x00, 0x00, 0x01};
  if (macIdx > 0) {   // строка — 12 шестнадцатеричных цифр UTF-16
    uint8_t s[64]{};
    int n = control(fd, 0x80, 6, uint16_t(0x0300 | macIdx), 0x0409, s, sizeof s);
    if (n >= 2 + 24)
      for (int i = 0; i < 6; i++) {
        auto hex = [](uint8_t c) { return c <= '9' ? c - '0' : (c | 0x20) - 'a' + 10; };
        mac[i] = uint8_t(hex(s[2 + i * 4]) << 4 | hex(s[2 + i * 4 + 2]));
      }
  }

  Ntb ntb;
  uint8_t p[28]{};
  if (control(fd, 0xA1, 0x80, 0, uint16_t(f.ctrl), p, sizeof p) >= 28) {   // GET_NTB_PARAMETERS
    auto u16 = [&](int o) { return uint16_t(p[o] | p[o + 1] << 8); };
    auto u32 = [&](int o) { return uint32_t(u16(o) | uint32_t(u16(o + 2)) << 16); };
    ntb.inMax = u32(4); ntb.outMax = u32(16); ntb.outDiv = u16(20); ntb.outRem = u16(22); ntb.outAlign = u16(24); ntb.outMaxDg = u16(26);
  }
  if (ntb.outMax > 65535) ntb.outMax = 65535;   // NTB16
  if (!ntb.outDiv) ntb.outDiv = 4;
  if (!ntb.outAlign) ntb.outAlign = 4;
  control(fd, 0x21, 0x43, 0x001F, uint16_t(f.ctrl), nullptr, 0);   // SET_ETHERNET_PACKET_FILTER: всё (для моста)
  usbdevfs_setinterface si{unsigned(f.data), 1};                    // вариант 1 — функция работает
  if (ioctl(fd, USBDEVFS_SETINTERFACE, &si) != 0) { fprintf(stderr, "вариант 1 не включить: %s\n", strerror(errno)); return 1; }

  int tap = open("/dev/net/tun", O_RDWR);
  ifreq ifr{};
  ifr.ifr_flags = IFF_TAP | IFF_NO_PI;
  strncpy(ifr.ifr_name, IFNAME, IFNAMSIZ - 1);
  if (tap < 0 || ioctl(tap, TUNSETIFF, &ifr) != 0) { fprintf(stderr, "TAP %s не создать: %s\n", IFNAME, strerror(errno)); return 1; }
  int s = socket(AF_INET, SOCK_DGRAM, 0);
  ifreq hw{};
  strncpy(hw.ifr_name, IFNAME, IFNAMSIZ - 1);
  hw.ifr_hwaddr.sa_family = 1;   // ARPHRD_ETHER
  memcpy(hw.ifr_hwaddr.sa_data, mac, 6);
  ioctl(s, SIOCSIFHWADDR, &hw);
  ifreq up{};
  strncpy(up.ifr_name, IFNAME, IFNAMSIZ - 1);
  ioctl(s, SIOCGIFFLAGS, &up);
  up.ifr_flags |= IFF_UP;
  ioctl(s, SIOCSIFFLAGS, &up);
  bool bridged = false;
  if (access("/sys/class/net/br0", F_OK) == 0) {   // мост к роутеру есть — провод в него
    ifreq br{};
    strncpy(br.ifr_name, "br0", IFNAMSIZ - 1);
    ifreq idx{};
    strncpy(idx.ifr_name, IFNAME, IFNAMSIZ - 1);
    if (ioctl(s, SIOCGIFINDEX, &idx) == 0) {
      br.ifr_ifindex = idx.ifr_ifindex;
      bridged = ioctl(s, SIOCBRADDIF, &br) == 0;
      if (!bridged) fprintf(stderr, "в мост br0 не войти: %s\n", strerror(errno));
    }
  }
  fprintf(stderr, "Mac на USB (%s, функция NCM %d/%d, концы %02x/%02x): %s %02x:%02x:%02x:%02x:%02x:%02x%s; блоки к Mac до %u байт, от Mac до %u\n",
          f.path.c_str(), f.ctrl, f.data, epIn, epOut, IFNAME, mac[0], mac[1], mac[2], mac[3], mac[4], mac[5],
          bridged ? " — в мосту br0 (Mac — в сети роутера)" : "", ntb.outMax, ntb.inMax);

  std::atomic<bool> dead{false};
  std::atomic<uint64_t> rxBytes{0}, txBytes{0}, rxFrames{0}, txFrames{0};

  // от Mac: блок NTB16 → кадры → TAP
  std::thread rx([&] {
    std::vector<uint8_t> b(ntb.inMax);
    while (!dead) {
      int n = bulk(fd, unsigned(epIn), b.data(), unsigned(b.size()), 0);
      if (n < 0) { if (errno == ETIMEDOUT || errno == EINTR) continue; fprintf(stderr, "от Mac: %s — Mac пропал\n", strerror(errno)); dead = true; break; }
      rxBytes += uint64_t(n);
      auto u16 = [&](int o) { return o + 1 < n ? int(b[o] | b[o + 1] << 8) : 0; };
      auto u32 = [&](int o) { return o + 3 < n ? uint32_t(u16(o) | uint32_t(u16(o + 2)) << 16) : 0u; };
      if (n < 12 || u32(0) != NTH16) continue;
      int ndp = u16(10);
      for (int guard = 0; ndp > 0 && ndp + 8 <= n && guard < 16; guard++) {
        uint32_t sig = u32(ndp);
        if (sig != NDP16 && sig != NDP16_CRC) break;
        int len = u16(ndp + 4), next = u16(ndp + 6);
        for (int e = ndp + 8; e + 4 <= ndp + len && e + 4 <= n; e += 4) {
          int idx = u16(e), dl = u16(e + 2);
          if (!idx || !dl) break;
          if (sig == NDP16_CRC) dl -= 4;
          if (idx + dl <= n && dl >= 14) { if (write(tap, &b[size_t(idx)], size_t(dl)) > 0) rxFrames++; }
        }
        ndp = next;
      }
    }
  });

  // к Mac: кадры из TAP (что накопилось) → блок NTB16
  std::thread tx([&] {
    std::vector<uint8_t> out(ntb.outMax + 8), frame(2048);
    uint16_t seq = 0;
    while (!dead) {
      pollfd pf{tap, POLLIN, 0};
      if (poll(&pf, 1, 500) <= 0) continue;
      size_t o = 12;
      std::vector<std::pair<uint16_t, uint16_t>> dg;
      while (true) {
        size_t start = o;   // начало кадра: start % делитель == остаток
        while (start % ntb.outDiv != ntb.outRem % ntb.outDiv) start++;
        if (start + 1514 + 8 + 4 * (dg.size() + 2) + ntb.outAlign > ntb.outMax) break;
        if (ntb.outMaxDg && dg.size() >= ntb.outMaxDg) break;
        ssize_t r = read(tap, &out[start], 2048 < ntb.outMax - start ? 2048 : ntb.outMax - start);
        if (r <= 0) break;
        dg.emplace_back(uint16_t(start), uint16_t(r));
        o = start + size_t(r);
        pollfd more{tap, POLLIN, 0};
        if (poll(&more, 1, 0) <= 0) break;
      }
      if (dg.empty()) continue;
      size_t ndp = (o + ntb.outAlign - 1) / ntb.outAlign * ntb.outAlign;
      auto p16 = [&](size_t at, unsigned v) { out[at] = uint8_t(v); out[at + 1] = uint8_t(v >> 8); };
      auto p32 = [&](size_t at, uint32_t v) { p16(at, v & 0xffff); p16(at + 2, v >> 16); };
      size_t ndpLen = 8 + 4 * (dg.size() + 1);
      p32(ndp, NDP16); p16(ndp + 4, unsigned(ndpLen)); p16(ndp + 6, 0);
      for (size_t i = 0; i < dg.size(); i++) { p16(ndp + 8 + 4 * i, dg[i].first); p16(ndp + 10 + 4 * i, dg[i].second); }
      p16(ndp + 8 + 4 * dg.size(), 0); p16(ndp + 10 + 4 * dg.size(), 0);
      size_t total = ndp + ndpLen;
      if (total % 512 == 0) { out[total] = 0; total++; }   // длина, кратная пакету USB, ждала бы следующего — дополнить
      p32(0, NTH16); p16(4, 12); p16(6, seq++); p16(8, unsigned(total)); p16(10, unsigned(ndp));
      int w = bulk(fd, unsigned(epOut), out.data(), unsigned(total), 2000);
      if (w < 0) { fprintf(stderr, "к Mac: %s — Mac пропал\n", strerror(errno)); dead = true; break; }
      txBytes += uint64_t(w); txFrames += dg.size();
    }
  });

  uint64_t lr = 0, lt = 0, lrf = 0, ltf = 0;
  for (int sec = 0; !dead; sec++) {
    sleep(1);
    uint64_t r = rxBytes, t = txBytes, rf = rxFrames, tf = txFrames;
    if ((r != lr || t != lt) && (sec < 10 || sec % 10 == 0))   // первые 10 с — каждую, потом раз в 10
      fprintf(stderr, "от Mac %.2f Мбит/с (%llu кадров), к Mac %.2f Мбит/с (%llu кадров)\n", (r - lr) * 8 / 1e6,
              (unsigned long long)(rf - lrf), (t - lt) * 8 / 1e6, (unsigned long long)(tf - ltf));
    lr = r; lt = t; lrf = rf; ltf = tf;
  }
  rx.detach(); tx.detach();
  return 2;
}
