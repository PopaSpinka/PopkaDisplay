# PopkaDisplay

**Turn a Raspberry Pi 5 (with any HDMI monitor) or an Android tablet into a real second display for your Mac — over Wi‑Fi or a USB cable.**

[English](#english) · [Русский](#русский) · [▶ Video review / Видеообзор](https://www.youtube.com/watch?v=uBcB8nKu2zg)

![PopkaDisplay menu-bar panel](docs/images/panel.png)

---

## English

### Video review

[▶ PopkaDisplay review on YouTube](https://www.youtube.com/watch?v=uBcB8nKu2zg)

### What it is

PopkaDisplay is a small menu-bar app for macOS plus a receiver for the Raspberry Pi 5 and an Android app for a tablet.

- The Mac app creates a **virtual display** — macOS treats it as a real monitor: arrange it left or right, drag windows onto it, move the mouse across.
- Its picture is compressed by the Mac's **hardware encoder** (HEVC) and sent over your home network (or a USB cable) to the receiver.
- The **Raspberry Pi 5** decodes it in hardware and shows it on the monitor over HDMI, at the monitor's own refresh rate. The **tablet** does the same on its own screen.

The goal is "like a cable": no freezes, no tearing, no broken frames. Everything is written from scratch for this purpose, using only system frameworks (ScreenCaptureKit, VideoToolbox, Network, CryptoKit on the Mac; KMS, V4L2, ffmpeg's hardware decoder layer on the Pi; MediaCodec on Android).

### Features

- **Monitor on a Raspberry Pi 5** — smooth picture paced to the monitor's refresh, the cursor drawn as a separate layer on the Pi (feels instant), packet loss recovery (picture stays intact at 5 % loss).
- **Encrypted**: picture and input are encrypted; the Mac and the Pi are paired once with a code shown on the monitor.
- **Mouse and keyboard plugged into the Pi control the Mac.** Monitor brightness is set from the Mac (DDC).
- **Lid closed** — the Pi monitor becomes the main display; screens fade out to a clock screensaver when turned off.
- **Android tablet as a second display** — its own virtual display, Wi‑Fi or USB cable, touches act as the Mac mouse, rotation by sensor.
- **Sound on the Pi monitor** — its own macOS audio device, played over HDMI in sync with the picture.
- **USB cable Mac ↔ Pi** — and the Mac's internet over the same cable.
- **Rotation** — a monitor hung vertically.
- **Mirroring** — show the MacBook screen on the monitor or tablet.
- **Video to screens** — films from the bundled local player **PopkaTV** and YouTube videos (Chrome extension) go to the Pi monitor or the tablet as the original video stream, no re-encoding of your desktop; the sound stays on the Mac.

### Screenshots

| Menu-bar panel | Settings |
|---|---|
| ![panel](docs/images/panel.png) | ![settings](docs/images/settings.png) |

| PopkaTV — local player | Tablet |
|---|---|
| ![player](docs/images/player.png) | ![tablet](docs/images/tablet.png) |

### What you need

- A Mac with Apple Silicon. Developed and tested on a MacBook Pro M3 Pro with **macOS 27**; other versions are not tested.
- For the monitor: a **Raspberry Pi 5**, its power supply, a microSD card, an HDMI monitor, a USB mouse/keyboard if you like. Wired Ethernet or 5 GHz Wi‑Fi for the Pi. Optional: a USB‑C ↔ USB‑A cable between the Mac and the Pi's blue USB 3 port.
- For the tablet: an Android tablet. Developed and tested on a Samsung Galaxy Tab S5e (Android 10) only.

### Install

Download the files from the [latest release](../../releases/latest).

**1. Mac app** — `PopkaDisplay-<version>-mac.zip`

1. Unzip and move `PopkaDisplay.app` to **Applications**.
2. The app is not notarized by Apple. On first launch macOS will refuse to open it: right‑click the app → **Open** → **Open**. If macOS still blocks it, run in Terminal:
   ```bash
   xattr -dr com.apple.quarantine /Applications/PopkaDisplay.app
   ```
3. Allow **Screen Recording** to capture the virtual display and **Local Network** to find the receiver. The app asks for **Accessibility** when you first try to control the Mac with the tablet's touchscreen or the Pi's mouse or keyboard.
4. The welcome window offers one Terminal command that lets the app switch AWDL off and on without a password (otherwise the Mac's Wi‑Fi leaves its channel twice a second and the picture stutters). You type your password yourself; you can skip this step.

**2. Sound on the Pi monitor (optional)** — `PopkaAudio-<version>-driver.zip`

```bash
sudo cp -R PopkaAudio.driver /Library/Audio/Plug-Ins/HAL/ && sudo killall coreaudiod
```

**3. Raspberry Pi 5** — `popkadisplay-pi-<version>.tar.gz`

Step-by-step: **[docs/INSTALL-PI.md](docs/INSTALL-PI.md)**. In short: flash Raspberry Pi OS (64-bit) with Raspberry Pi Imager, copy the archive to the Pi, unpack and run `./pi/install.sh`, reboot. The monitor shows a clock; in the Mac app press **Pair**, and type the code shown on the monitor.

**4. Tablet** — `PopkaDisplay-<version>-tablet.apk`

Install the APK on the tablet (allow installs from unknown sources, or `adb install PopkaDisplay-<version>-tablet.apk`). Open it; the tablet shows a pairing code — pair from the Mac panel. Details: [docs/TABLET.md](docs/TABLET.md) (in Russian).

**5. PopkaTV — local player (optional)** — `PopkaTV-<version>-mac.zip`

A simple player for your own files: it creates `~/Movies/PopkaTV` with `Movies/` and `Series/` folders — put your films and series there and watch on the Mac, or press **TV** / **Tablet** to send the picture to the Pi monitor or the tablet while the sound stays on the Mac. Plays what macOS plays (MP4, M4V, MOV; H.264/HEVC); MKV is not supported. See [player/README.md](player/README.md).

**6. YouTube to screens (optional)** — `PopkaDisplay-<version>-chrome-extension.zip`

Unzip, open `chrome://extensions`, turn on **Developer mode**, **Load unpacked** → the unzipped folder.

### Build from source

```bash
tools/app             # Mac app → /Applications/PopkaDisplay.app (swiftc from Command Line Tools, no Xcode project)
tools/audiodriver     # audio device → build/PopkaAudio.driver
player/build.sh       # PopkaTV player → build/player/PopkaTV.app
android/build.sh      # tablet APK (Android SDK command-line tools)
pi/install.sh         # on the Pi: dependencies, build, services
```

### Repository layout

| Folder | What |
|---|---|
| `mac/` | Mac: `engine/` — session (virtual display, capture, encoder, network, encryption, discovery), `app/` — the menu-bar app, `audio/` — the audio device, `popkad/` — the same from Terminal, `probes/` — measuring tools |
| `pi/` | Raspberry Pi: `rx/` — receiver `popka-rx`, `usbnet/` — USB cable networking, `install.sh` |
| `android/` | the tablet app |
| `player/` | PopkaTV — local player |
| `chrome/` | Chrome extension: YouTube video to the screens |
| `tools/` | build and developer tools |
| `docs/` | how it works, measurements (in Russian) |

### Status

This is a personal project published as is. It works every day on the author's hardware (MacBook Pro M3 Pro, Raspberry Pi 5, LG monitor, Galaxy Tab S5e). Other hardware is not tested. Detailed technical notes in `docs/` are in Russian.

### License

[MIT](LICENSE) — free to use, change and share.

---

## Русский

### Видеообзор

[▶ Обзор PopkaDisplay на YouTube](https://www.youtube.com/watch?v=uBcB8nKu2zg)

### Что это

PopkaDisplay — второй монитор для Mac: программа в строке меню macOS, приёмник для Raspberry Pi 5 и приложение для Android-планшета.

- Программа на Mac создаёт **виртуальный дисплей** — macOS считает его настоящим: ставишь слева или справа, тащишь окна, водишь мышь.
- Его картинку сжимает **аппаратный кодер** Mac (HEVC) и по домашней сети (или по проводу USB) отдаёт приёмнику.
- **Raspberry Pi 5** аппаратно распаковывает её и показывает на мониторе по HDMI в родной частоте монитора. **Планшет** — так же, на своём экране.

Цель — «как по кабелю»: без фризов, разрывов и рассыпаний кадра. Всё написано с нуля, только на системных средствах (ScreenCaptureKit, VideoToolbox, Network, CryptoKit на Mac; KMS, V4L2, прослойка ffmpeg к аппаратному декодеру на Pi; MediaCodec на Android).

### Что умеет

- **Монитор на Raspberry Pi 5** — картинка ровно, в такт монитору; курсор — отдельным слоем на Pi; дозапрос пакетов (при 5 % потерь картинка целая).
- **Шифрование**: картинка и мышь шифруются, Mac и Pi сопрягаются один раз кодом с монитора.
- **Мышь и клавиатура, подключённые к Pi, управляют Mac.** Яркость монитора — с Mac (DDC).
- **Крышка закрыта** — монитор Pi главный; выключили экраны — заставка с часами.
- **Android-планшет — второй экран**: свой виртуальный дисплей, Wi‑Fi или провод USB, касания — мышь Mac, поворот по датчику.
- **Звук на монитор Pi** — своё звуковое устройство macOS, по HDMI, в лад с картинкой.
- **Провод USB Mac ↔ Pi** — и интернет Mac по нему.
- **Поворот** — монитор, повешенный вертикально.
- **Видеоповтор** — экран MacBook на мониторе или планшете.
- **Видео на экраны** — фильмы из локального плеера **PopkaTV** и видео с YouTube (расширение Chrome) — на монитор Pi или планшет потоком как есть, звук остаётся на Mac.

### Что нужно

- Mac на Apple Silicon. Сделано и проверено на MacBook Pro M3 Pro с **macOS 27**; другие версии не проверялись.
- Для монитора: **Raspberry Pi 5**, блок питания, карта microSD, монитор с HDMI, по желанию мышь и клавиатура USB. Для Pi — кабель Ethernet или Wi‑Fi 5 ГГц. По желанию — кабель USB‑C ↔ USB‑A между Mac и синим портом USB 3 у Pi.
- Для планшета: Android-планшет. Проверено только на Samsung Galaxy Tab S5e (Android 10).

### Установка

Файлы — в [последнем релизе](../../releases/latest).

**1. Программа на Mac** — `PopkaDisplay-<версия>-mac.zip`

1. Распаковать и перенести `PopkaDisplay.app` в **Программы**.
2. Программа не заверена Apple. При первом запуске macOS не откроет её: правый щелчок → **Открыть** → **Открыть**. Если всё равно не открывает — в Терминале:
   ```bash
   xattr -dr com.apple.quarantine /Applications/PopkaDisplay.app
   ```
3. Разрешить **Запись экрана** и **Локальную сеть**. Для управления Mac касаниями на планшете или мышью и клавиатурой Pi нужен **Универсальный доступ**. Программа запрашивает его при первой попытке ввода.
4. Окно первого запуска даст одну команду для Терминала — разрешить программе выключать AWDL без пароля (иначе Wi‑Fi Mac дважды в секунду уходит с канала и картинка дёргается). Пароль вводите вы сами; шаг можно пропустить.

Язык программы — английский; русский — в **Settings → Language**.

**2. Звук на монитор Pi (по желанию)** — `PopkaAudio-<версия>-driver.zip`

```bash
sudo cp -R PopkaAudio.driver /Library/Audio/Plug-Ins/HAL/ && sudo killall coreaudiod
```

**3. Raspberry Pi 5** — `popkadisplay-pi-<версия>.tar.gz`

По шагам — **[docs/INSTALL-PI.md](docs/INSTALL-PI.md#русский)**. Коротко: записать Raspberry Pi OS (64-bit) программой Raspberry Pi Imager, скопировать архив на Pi, распаковать и запустить `./pi/install.sh`, перезагрузить. На мониторе — часы; в программе на Mac нажать **Pair** и ввести код с монитора.

**4. Планшет** — `PopkaDisplay-<версия>-tablet.apk`

Поставить APK на планшет (разрешить установку из неизвестных источников или `adb install …`). Открыть — планшет покажет код сопряжения, сопрячь из панели Mac. Подробно — [docs/TABLET.md](docs/TABLET.md).

**5. PopkaTV — локальный плеер (по желанию)** — `PopkaTV-<версия>-mac.zip`

Простой плеер своих файлов: создаёт папку `~/Movies/PopkaTV` с `Movies/` и `Series/` — кладёте туда фильмы и сериалы и смотрите на Mac, а кнопки **TV** / **Tablet** отдают картинку на монитор Pi или планшет, звук остаётся на Mac. Играет то, что играет macOS (MP4, M4V, MOV; H.264/HEVC); MKV — нет. Подробнее — [player/README.md](player/README.md).

**6. YouTube на экраны (по желанию)** — `PopkaDisplay-<версия>-chrome-extension.zip`

Распаковать, открыть `chrome://extensions`, включить **Режим разработчика**, **Загрузить распакованное** → распакованная папка.

### Сборка из исходников

```bash
tools/app             # программа → /Applications/PopkaDisplay.app (swiftc из Command Line Tools)
tools/audiodriver     # звуковое устройство → build/PopkaAudio.driver
player/build.sh       # плеер PopkaTV → build/player/PopkaTV.app
android/build.sh      # APK планшета (Android SDK command-line tools)
pi/install.sh         # на Pi: зависимости, сборка, службы
```

### Состояние

Личный проект, выложен как есть. Каждый день работает на железе автора (MacBook Pro M3 Pro, Raspberry Pi 5, монитор LG, Galaxy Tab S5e). Другое железо не проверялось. Подробные заметки и замеры — в `docs/`, на русском.

### Лицензия

[MIT](LICENSE) — бесплатно: пользуйтесь, меняйте, делитесь.
