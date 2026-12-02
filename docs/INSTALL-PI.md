# Installing the receiver on a Raspberry Pi 5

[Русский — ниже](#русский)

The Pi shows the Mac's second screen on its HDMI monitor. You need:

- **Raspberry Pi 5** (any RAM size; the hardware HEVC decoder is what matters — older Pis will not work), its power
  supply, a microSD card (16 GB or more).
- **A monitor** on the HDMI port next to the USB-C power port (HDMI 0).
- **A network** shared with the Mac: Ethernet to your router (best) or Wi-Fi.
- Optional: **a USB cable** from the Mac (USB-C) to a blue USB 3 port of the Pi — a faster, steadier link than Wi-Fi
  ([CABLE.md](CABLE.md)).
- Optional: a mouse and a keyboard plugged into the Pi — they control the Mac.

## 1. Flash Raspberry Pi OS

In **Raspberry Pi Imager** choose: device *Raspberry Pi 5*; OS *Raspberry Pi OS (64-bit)* — **Lite** is enough
(the receiver draws on the screen itself; Desktop works too, see step 3). In the OS settings set:

- hostname (for example `popkapi`) — the Mac lists the Pi by this name;
- a user name and password;
- Wi-Fi network and country, unless you use Ethernet;
- time zone (the Pi shows a clock while the Mac is away);
- *Services → Enable SSH* (password or your public key).

Write the card, put it in the Pi, connect the monitor and network, power on. Wait a minute, then from the Mac:

```sh
ssh USER@popkapi.local
```

## 2. Copy the receiver

From the Mac, copy the release archive and unpack it on the Pi:

```sh
scp popkadisplay-pi-VERSION.tar.gz USER@popkapi.local:
ssh USER@popkapi.local
tar xzf popkadisplay-pi-VERSION.tar.gz      # makes the folder pi/
```

## 3. Install

```sh
cd pi
./install.sh                # Russian text on the monitor: ./install.sh --lang ru
```

The script asks for your password (sudo) and takes a few minutes the first time. It:

1. installs the packages it needs with apt (list below);
2. builds `popka-rx` (the receiver) and `popka-usbnet` (the USB cable) on the Pi;
3. installs them to `/usr/local/bin` and the cable bridge helper as `/usr/local/sbin/popka-bridge`;
4. adds and starts the systemd services `popka-rx` and `popka-usbnet` (both run as root: the receiver owns the HDMI
   screen and the input devices) and enables `avahi-daemon`, so the Mac finds the Pi by itself;
5. writes `/etc/default/popka-rx` with the language of the monitor text (`POPKA_LANG=en` or `ru`);
6. on the Desktop image: switches the boot to console (`multi-user.target`), because the desktop would hold the
   screen — undo with `sudo systemctl set-default graphical.target`; `--keep-desktop` skips this.

At the end it says whether a reboot is needed (only after switching off the desktop). Running it again is safe: it
only changes what differs. The pi/ folder is not needed afterwards, but keep it for updates.

Packages: `cmake g++ make pkg-config libavcodec-dev libavformat-dev libavutil-dev libdrm-dev libcairo2
libpango-1.0-0 libpangocairo-1.0-0 libglib2.0-0t64 libssl3t64 libasound2t64 fonts-dejavu-core avahi-daemon kmod`.

When it works, the monitor shows a clock (the Mac's wallpaper appears after the first connection).

## 4. Pair with the Mac

On the Mac, open PopkaDisplay in the menu bar — it finds the Pi on the network by itself. The first time, the monitor shows a **six-digit
code** — type it on the Mac. Pairing keys stay on the Pi in `/var/lib/popka-rx` (reinstalling keeps them).

## Afterwards

| What | How |
|---|---|
| update | unpack the new archive, `cd pi && ./install.sh` |
| monitor text language | `./install.sh --lang ru` (or `en`), or edit `/etc/default/popka-rx` and `sudo systemctl restart popka-rx` |
| receiver log | `journalctl -u popka-rx -f` |
| forget all paired Macs | `sudo rm /var/lib/popka-rx/paired && sudo systemctl restart popka-rx` |
| USB cable: Mac gets internet through the Pi's Ethernet | `sudo popka-bridge try`, then within 90 s `sudo popka-bridge ok` (otherwise it rolls back) — [CABLE.md](CABLE.md) |
| remove | `./uninstall.sh` (`--purge` also deletes the keys and settings in `/var/lib/popka-rx`) |

Font: the receiver uses Google Sans if it is installed on the Pi, otherwise DejaVu Sans (installed by the script).

## What is verified

Verified on our Pi 5 (Raspberry Pi OS Lite 64-bit, trixie, image 2026-10-06, kernel 6.18) on 2 Dec 2026: build and
install from a clean copy, with and without the phone feature (public copy); uninstall and install again — pairing
keys kept, the Mac reconnected without pairing; reboot — the receiver and the cable service came up by themselves,
the Mac reconnected (encrypted session; the Mac's screen was switched off during the test, so its picture after
the reinstall was not looked at); monitor text in English and Russian.

**Not verified:** a freshly flashed card (the packages a bare Lite image lacks are installed by the same apt line, but
that line has not been run on an empty image); the Desktop image (switching the boot to console); Raspberry Pi OS 12
(bookworm); the bridge helper on a Pi whose Ethernet connection is not named "Wired connection 1".

---

# Русский

Pi показывает второй экран Mac на своём мониторе по HDMI. Нужно:

- **Raspberry Pi 5** (память — любая; главное — аппаратный распаковщик HEVC, у прежних Pi его нет), её блок питания,
  карта microSD от 16 ГБ.
- **Монитор** — в порт HDMI рядом с USB-C питания (HDMI 0).
- **Сеть**, общая с Mac: Ethernet в роутер (лучше всего) или Wi-Fi.
- По желанию: **кабель USB** от Mac (USB-C) в синий порт USB 3 Pi — быстрее и ровнее Wi-Fi ([CABLE.md](CABLE.md)).
- По желанию: мышь и клавиатура в Pi — они управляют Mac.

## 1. Записать Raspberry Pi OS

В **Raspberry Pi Imager**: устройство *Raspberry Pi 5*; система *Raspberry Pi OS (64-bit)* — хватит **Lite**
(приёмник рисует на экране сам; Desktop тоже можно, см. шаг 3). В настройках системы:

- имя (hostname, например `popkapi`) — под ним Pi видна на Mac;
- имя пользователя и пароль;
- сеть Wi-Fi и страна, если не Ethernet;
- часовой пояс (без Mac Pi показывает часы);
- *Службы → Включить SSH* (пароль или свой открытый ключ).

Записать карту, вставить в Pi, подключить монитор и сеть, включить. Через минуту с Mac:

```sh
ssh ПОЛЬЗОВАТЕЛЬ@popkapi.local
```

## 2. Скопировать приёмник

С Mac — архив выпуска на Pi и распаковать там:

```sh
scp popkadisplay-pi-ВЕРСИЯ.tar.gz ПОЛЬЗОВАТЕЛЬ@popkapi.local:
ssh ПОЛЬЗОВАТЕЛЬ@popkapi.local
tar xzf popkadisplay-pi-ВЕРСИЯ.tar.gz      # появится папка pi/
```

## 3. Поставить

```sh
cd pi
./install.sh --lang ru      # надписи на мониторе по-русски; без --lang — по-английски
```

Скрипт спросит пароль (sudo), в первый раз работает несколько минут. Он:

1. ставит нужные пакеты через apt (список — выше, в английской части);
2. собирает на Pi `popka-rx` (приёмник) и `popka-usbnet` (провод USB);
3. кладёт их в `/usr/local/bin`, помощник моста для провода — `/usr/local/sbin/popka-bridge`;
4. ставит и запускает службы systemd `popka-rx` и `popka-usbnet` (обе от root: приёмник — хозяин экрана HDMI и мыши
   с клавиатурой) и включает `avahi-daemon` — Mac находит Pi сам;
5. пишет `/etc/default/popka-rx` — язык надписей на мониторе (`POPKA_LANG=en` или `ru`);
6. на образе Desktop: загрузка — в консоль (`multi-user.target`), иначе экран держал бы рабочий стол; вернуть —
   `sudo systemctl set-default graphical.target`; `--keep-desktop` — не трогать.

В конце пишет, нужна ли перезагрузка (только после отключения рабочего стола). Запускать повторно можно: меняет
только то, что отличается. Папка pi/ потом не нужна, но для обновлений её удобно оставить.

Заработало — на мониторе часы (обои Mac появятся после первого подключения).

## 4. Сопрячь с Mac

На Mac — PopkaDisplay в строке меню: Pi в сети он находит сам. В первый раз на мониторе — **код из шести цифр**, его ввести на
Mac. Ключи сопряжения хранятся на Pi в `/var/lib/popka-rx` (переустановка их не трогает).

## Потом

| Что | Как |
|---|---|
| обновить | распаковать новый архив, `cd pi && ./install.sh` |
| язык надписей | `./install.sh --lang en` (или `ru`), или поправить `/etc/default/popka-rx` и `sudo systemctl restart popka-rx` |
| журнал приёмника | `journalctl -u popka-rx -f` |
| забыть все Mac | `sudo rm /var/lib/popka-rx/paired && sudo systemctl restart popka-rx` |
| провод USB: Mac получает интернет через Ethernet Pi | `sudo popka-bridge try`, за 90 с — `sudo popka-bridge ok` (иначе откатится) — [CABLE.md](CABLE.md) |
| убрать | `./uninstall.sh` (`--purge` — ещё и ключи с настройками в `/var/lib/popka-rx`) |

Шрифт: Google Sans, если он есть на Pi, иначе DejaVu Sans (его ставит скрипт).

## Что проверено

На нашей Pi 5 (Raspberry Pi OS Lite 64-bit, trixie, образ 2026-10-06, ядро 6.18), 2.12.2026: сборка и установка из
чистой копии — с телефоном и без него (открытая копия); удаление и установка заново — ключи сопряжения на месте, Mac
подключился без сопряжения; перезагрузка — приёмник и служба провода поднялись сами, Mac подключился (сеанс с шифрованием; экран Mac был
выключен — его картинку после переустановки не смотрели); надписи на
мониторе по-английски и по-русски.

**Не проверено:** только что записанная карта (пакеты, которых нет в голом Lite, ставит та же строка apt, но на
пустом образе она не запускалась); образ Desktop (переключение загрузки в консоль); Raspberry Pi OS 12 (bookworm);
помощник моста на Pi, где соединение Ethernet называется не «Wired connection 1».
