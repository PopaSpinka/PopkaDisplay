#include "inputdev.h"

#include <dirent.h>
#include <unistd.h>

#include <climits>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <sstream>
#include <thread>

static std::string readLine(const std::string& path) {
  std::ifstream f(path);
  std::string s;
  std::getline(f, s);
  return s;
}

// «1000000000007 ff9f207ac14057ff 0»: слова по long, старшее — первым.
static std::vector<unsigned long> readBits(const std::string& path) {
  std::istringstream in(readLine(path));
  std::vector<unsigned long> words;
  std::string w;
  while (in >> w) words.insert(words.begin(), strtoul(w.c_str(), nullptr, 16));
  return words;
}

bool InputDev::has(const std::vector<unsigned long>& bits, int n) {
  size_t i = size_t(n) / (8 * sizeof(long));
  return i < bits.size() && ((bits[i] >> (size_t(n) % (8 * sizeof(long)))) & 1);
}

void InputDev::readCaps() {
  std::string base = "/sys/class/input/" + node.substr(node.rfind('/') + 1) + "/device/";
  name = readLine(base + "name");
  bus = uint16_t(strtoul(readLine(base + "id/bustype").c_str(), nullptr, 16));
  vendor = uint16_t(strtoul(readLine(base + "id/vendor").c_str(), nullptr, 16));
  ev = readBits(base + "capabilities/ev");
  key = readBits(base + "capabilities/key");
  rel = readBits(base + "capabilities/rel");
}

std::vector<InputDev> listInputDevs() {
  std::vector<InputDev> out;
  DIR* d = opendir("/sys/class/input");
  if (!d) return out;
  while (dirent* e = readdir(d)) {
    if (strncmp(e->d_name, "event", 5)) continue;
    char link[PATH_MAX];
    ssize_t n = readlink((std::string("/sys/class/input/") + e->d_name).c_str(), link, sizeof link - 1);
    if (n <= 0) continue;
    link[n] = 0;
    InputDev dev;
    dev.node = std::string("/dev/input/") + e->d_name;
    dev.id = link;
    out.push_back(dev);
  }
  closedir(d);
  return out;
}

void closeLater(int fd) {
  std::thread([fd] { close(fd); }).detach();
}
