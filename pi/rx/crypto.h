// Шифрование PopkaDisplay на Pi (docs/PROTOCOL.md, «Шифрование»): ключ Pi, список сопряжённых Mac, X25519,
// HKDF-SHA-256 (RFC 5869, поверх системного HMAC), AES-256-GCM для каждого пакета, защита от повторов.
#pragma once
#include <array>
#include <cstdint>
#include <string>
#include <vector>

struct evp_cipher_ctx_st;

namespace crypto {

using Key = std::array<uint8_t, 32>;

void random(uint8_t* p, size_t n);
Key sha256(const std::vector<uint8_t>& d);
Key hmac(const uint8_t* key, size_t klen, const uint8_t* d, size_t n);
std::vector<uint8_t> hkdf(const std::vector<uint8_t>& ikm, const Key& salt, const std::string& info, size_t len);
bool equal(const uint8_t* a, const uint8_t* b, size_t n);   // за постоянное время
std::string hex(const uint8_t* p, size_t n);

// Пара ключей X25519.
struct KeyPair {
  Key priv{}, pub{};
  static KeyPair generate();
  static KeyPair fromPrivate(const Key& priv);
  Key dh(const Key& peerPub) const;   // общий секрет; нули — ключ собеседника негодный
};

// Ключ Pi — один на всю жизнь: /var/lib/popka-rx/identity (создаётся при первом запуске, только root).
KeyPair identity(const std::string& dir);

// Сопряжённые Mac: /var/lib/popka-rx/paired, строки «ключ-hex имя».
struct Paired {
  std::string path;
  std::vector<std::pair<Key, std::string>> list;
  void load(const std::string& dir);
  bool has(const Key& k) const;
  void add(const Key& k, const std::string& name);
};

// AES-256-GCM в одну сторону: nonce = направление (u32) + номер пакета (u64). Расшифровка — с окном от повторов.
class Aead {
 public:
  ~Aead();
  void init(const uint8_t* key, uint32_t dir);
  bool ready() const { return ctx_ != nullptr; }
  // out = ct || tag (n + 16 байт); aad — заголовок пакета вместе с номером
  void seal(uint64_t counter, const uint8_t* aad, size_t aadLen, const uint8_t* in, size_t n, uint8_t* out);
  // false — подделка, чужой ключ или повтор
  bool open(uint64_t counter, const uint8_t* aad, size_t aadLen, const uint8_t* in, size_t n, uint8_t* out);

 private:
  bool fresh(uint64_t counter);
  evp_cipher_ctx_st* ctx_ = nullptr;
  uint8_t key_[32]{};
  uint32_t dir_ = 0;
  uint64_t top_ = 0;                 // наибольший принятый номер
  uint64_t window_[16] = {};         // последние 1024 номера: принят ли
};

}  // namespace crypto
