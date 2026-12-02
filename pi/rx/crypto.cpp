#include "crypto.h"

#include "crypto_min.h"

#include <sys/random.h>
#include <sys/stat.h>

#include <cstdio>
#include <cstring>
#include <fstream>
#include <sstream>

namespace crypto {

void random(uint8_t* p, size_t n) {
  while (n) {
    ssize_t r = getrandom(p, n, 0);
    if (r > 0) { p += r; n -= size_t(r); }
  }
}

Key sha256(const std::vector<uint8_t>& d) {
  Key k{};
  SHA256(d.data(), d.size(), k.data());
  return k;
}

Key hmac(const uint8_t* key, size_t klen, const uint8_t* d, size_t n) {
  Key k{};
  unsigned int len = 32;
  HMAC(EVP_sha256(), key, int(klen), d, n, k.data(), &len);
  return k;
}

// RFC 5869: PRK = HMAC(salt, IKM); T(i) = HMAC(PRK, T(i-1) || info || i)
std::vector<uint8_t> hkdf(const std::vector<uint8_t>& ikm, const Key& salt, const std::string& info, size_t len) {
  Key prk = hmac(salt.data(), salt.size(), ikm.data(), ikm.size());
  std::vector<uint8_t> out, t;
  for (uint8_t i = 1; out.size() < len; i++) {
    std::vector<uint8_t> m(t);
    m.insert(m.end(), info.begin(), info.end());
    m.push_back(i);
    Key ti = hmac(prk.data(), prk.size(), m.data(), m.size());
    t.assign(ti.begin(), ti.end());
    out.insert(out.end(), t.begin(), t.end());
  }
  out.resize(len);
  return out;
}

bool equal(const uint8_t* a, const uint8_t* b, size_t n) { return CRYPTO_memcmp(a, b, n) == 0; }

std::string hex(const uint8_t* p, size_t n) {
  static const char* d = "0123456789abcdef";
  std::string s;
  for (size_t i = 0; i < n; i++) { s += d[p[i] >> 4]; s += d[p[i] & 15]; }
  return s;
}

static bool unhex(const std::string& s, Key& k) {
  if (s.size() != 64) return false;
  for (size_t i = 0; i < 32; i++) {
    unsigned v;
    if (sscanf(s.c_str() + 2 * i, "%2x", &v) != 1) return false;
    k[i] = uint8_t(v);
  }
  return true;
}

KeyPair KeyPair::fromPrivate(const Key& priv) {
  KeyPair kp;
  kp.priv = priv;
  EVP_PKEY* p = EVP_PKEY_new_raw_private_key(NID_X25519, nullptr, priv.data(), 32);
  size_t len = 32;
  EVP_PKEY_get_raw_public_key(p, kp.pub.data(), &len);
  EVP_PKEY_free(p);
  return kp;
}

KeyPair KeyPair::generate() {
  Key priv{};
  random(priv.data(), 32);
  return fromPrivate(priv);
}

Key KeyPair::dh(const Key& peerPub) const {
  Key out{};
  EVP_PKEY* me = EVP_PKEY_new_raw_private_key(NID_X25519, nullptr, priv.data(), 32);
  EVP_PKEY* peer = EVP_PKEY_new_raw_public_key(NID_X25519, nullptr, peerPub.data(), 32);
  EVP_PKEY_CTX* ctx = EVP_PKEY_CTX_new(me, nullptr);
  size_t len = 32;
  if (!ctx || EVP_PKEY_derive_init(ctx) <= 0 || EVP_PKEY_derive_set_peer(ctx, peer) <= 0 ||
      EVP_PKEY_derive(ctx, out.data(), &len) <= 0)
    out.fill(0);
  EVP_PKEY_CTX_free(ctx);
  EVP_PKEY_free(peer);
  EVP_PKEY_free(me);
  return out;
}

KeyPair identity(const std::string& dir) {
  mkdir(dir.c_str(), 0700);
  std::string path = dir + "/identity";
  Key priv{};
  std::ifstream in(path, std::ios::binary);
  if (in.read(reinterpret_cast<char*>(priv.data()), 32) && in.gcount() == 32) return KeyPair::fromPrivate(priv);
  KeyPair kp = KeyPair::generate();
  FILE* f = fopen(path.c_str(), "wb");
  if (f) {
    fchmod(fileno(f), 0600);
    fwrite(kp.priv.data(), 1, 32, f);
    fclose(f);
  }
  fprintf(stderr, "шифрование: новый ключ Pi (%s…)\n", hex(kp.pub.data(), 4).c_str());
  return kp;
}

void Paired::load(const std::string& dir) {
  path = dir + "/paired";
  list.clear();
  std::ifstream in(path);
  std::string line;
  while (std::getline(in, line)) {
    std::istringstream ss(line);
    std::string h, name;
    ss >> h;
    std::getline(ss, name);
    if (!name.empty() && name[0] == ' ') name.erase(0, 1);
    Key k{};
    if (unhex(h, k)) list.emplace_back(k, name);
  }
}

bool Paired::has(const Key& k) const {
  for (auto& [key, n] : list)
    if (equal(key.data(), k.data(), 32)) return true;
  return false;
}

void Paired::add(const Key& k, const std::string& name) {
  if (has(k)) return;
  list.emplace_back(k, name);
  FILE* f = fopen(path.c_str(), "a");
  if (!f) return;
  fchmod(fileno(f), 0600);
  std::string clean;
  for (char c : name) clean += (c == '\n' || c == '\r') ? ' ' : c;
  fprintf(f, "%s %s\n", hex(k.data(), 32).c_str(), clean.c_str());
  fclose(f);
}

Aead::~Aead() { if (ctx_) EVP_CIPHER_CTX_free(ctx_); }

void Aead::init(const uint8_t* key, uint32_t dir) {
  if (!ctx_) ctx_ = EVP_CIPHER_CTX_new();
  memcpy(key_, key, 32);
  dir_ = dir;
  top_ = 0;
  memset(window_, 0, sizeof window_);
}

static void nonce(uint8_t* n, uint32_t dir, uint64_t counter) {
  memcpy(n, &dir, 4);        // little-endian, как весь протокол
  memcpy(n + 4, &counter, 8);
}

void Aead::seal(uint64_t counter, const uint8_t* aad, size_t aadLen, const uint8_t* in, size_t n, uint8_t* out) {
  uint8_t iv[12];
  nonce(iv, dir_, counter);
  int l = 0;
  EVP_EncryptInit_ex(ctx_, EVP_aes_256_gcm(), nullptr, key_, iv);
  EVP_EncryptUpdate(ctx_, nullptr, &l, aad, int(aadLen));
  EVP_EncryptUpdate(ctx_, out, &l, in, int(n));
  EVP_EncryptFinal_ex(ctx_, out + l, &l);
  EVP_CIPHER_CTX_ctrl(ctx_, EVP_CTRL_GCM_GET_TAG, 16, out + n);
}

bool Aead::fresh(uint64_t c) {
  if (c == 0) return false;
  if (c > top_) return true;
  if (top_ - c >= 1024) return false;
  return !(window_[(c % 1024) / 64] & (1ull << (c % 64)));
}

bool Aead::open(uint64_t counter, const uint8_t* aad, size_t aadLen, const uint8_t* in, size_t n, uint8_t* out) {
  if (n < 16 || !fresh(counter)) return false;
  uint8_t iv[12];
  nonce(iv, dir_, counter);
  int l = 0;
  size_t ct = n - 16;
  EVP_DecryptInit_ex(ctx_, EVP_aes_256_gcm(), nullptr, key_, iv);
  EVP_DecryptUpdate(ctx_, nullptr, &l, aad, int(aadLen));
  EVP_DecryptUpdate(ctx_, out, &l, in, int(ct));
  EVP_CIPHER_CTX_ctrl(ctx_, EVP_CTRL_GCM_SET_TAG, 16, const_cast<uint8_t*>(in + ct));
  if (EVP_DecryptFinal_ex(ctx_, out + l, &l) <= 0) return false;
  // принят: отметить в окне
  if (counter > top_) {
    uint64_t shift = counter - top_;
    if (shift >= 1024) memset(window_, 0, sizeof window_);
    else for (uint64_t c = top_ + 1; c < counter; c++) window_[(c % 1024) / 64] &= ~(1ull << (c % 64));
    top_ = counter;
  }
  window_[(counter % 1024) / 64] |= 1ull << (counter % 64);
  return true;
}

}  // namespace crypto
