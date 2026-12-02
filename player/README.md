# PopkaTV — a local film player for PopkaDisplay

*English below, then [по-русски](#по-русски).*

PopkaTV plays movies and series from a folder on your Mac — no online sources, no accounts. With
[PopkaDisplay](../README.md) running, two buttons in the player — **TV** (the Raspberry Pi's monitor) and **Tablet** —
send the picture to those screens while the sound stays on the Mac, in step with it. Version 1.0.0, macOS 26 or newer.

## The library

On first start PopkaTV creates `~/Movies/PopkaTV` with `Movies/`, `Series/` and a short `README.txt`
(another folder — Settings → Library folder). It rescans by itself when the folder changes.

```
Movies/Sample Movie.mp4                       a movie: a file…
Movies/Sample Movie/Sample Movie.mp4          …or a folder per movie (its largest video)
Movies/Sample Movie/poster.jpg                poster.jpg / poster.png (or Sample Movie.jpg next to a file)
Series/Sample Series/Season 1/Episode 1.mp4   a series: a folder, a folder per season
Series/Sample Series/poster.jpg
Series/Tiny Show S01E02.m4v                   or files named with S01E02 (also 1x02)
```

No poster — a frame of the video is used. PopkaTV remembers where each file was left, shows **Continue watching**,
and goes on to the next episode at the end of one.

**Formats:** what macOS plays itself — `.mp4`, `.m4v`, `.mov` with H.264 or HEVC. **MKV, AVI, WebM are not
supported** (PopkaTV has no decoders of its own): remux them to MP4 first. Skipped files are listed in Settings.

## Using it

| | |
|---|---|
| Play / pause | Space, the button in the middle, ⏯ on the keyboard or AirPods |
| 10 s back / forward | ← →, ⏪ ⏩ |
| Seek | click or drag on the timeline |
| Previous / next episode | ⏮ ⏭ in the player |
| Back, leave full screen | Esc |
| Full screen | F, ⌃⌘F or a double click |
| Language | Settings → Language: English or Русский |

## Casting to PopkaDisplay's screens

The TV and Tablet buttons appear when PopkaDisplay runs on the same Mac and the screen is free (desktop streaming
to it is off). PopkaDisplay's menu then shows a ▶ circle by each screen and a player row (⏯, ⏮ ⏭, the timeline);
with the MacBook's lid closed, the Pi's keyboard drives the player: Space, ← → (10 s), Esc (pause and take the film
off the TV).

How: the Mac plays the film with AVPlayer. PopkaTV reads the same file a quarter of a second ahead (AVAssetReader),
encodes it with the hardware H.264 encoder (VideoToolbox: real time, no B-frames, a key frame on request, at most
1920×1080) and sends each frame to PopkaDisplay's hub (`ws://127.0.0.1:47800`, the protocol of PopkaDisplay's
`docs/VIDEO.md`, «PopkaTV») 250 ms before its moment, stamped with the moment the Mac shows it — taken from
AVPlayer's own clock. The screen shows each frame at its stamp. So nothing on the Mac is delayed; instead, while the
film is on a screen, a pause waits for the frames already sent (~0.25 s) and a resume or a seek starts ~0.3 s later.
While paused, the frame on hold goes out again five times a second.

## Building

```sh
player/build.sh            # release, universal → build/player/PopkaTV.app
player/build.sh --debug    # this Mac only, with a log and test hooks
```

Needs Xcode 26 or newer (`swiftc`, `actool`). Signed with an "Apple Development" certificate if the keychain has one,
else ad hoc. Fonts: Noto Sans (Apache 2.0) and Liberation Sans (SIL OFL 1.1), licences in Settings.

**For developers** (debug builds): the log is `~/Library/Caches/com.popka.popkatv.local/player.log` (casting: frames
sent, how far ahead, encode time). `player/tools/poke` drives the app without the mouse (`play NAME`, `seek S`,
`playpause`, `cast monitor`, `lang ru`, …), `player/tools/shot FILE.png` takes its window,
`xcrun swiftc -O -o mk player/tools/make_samples.swift && ./mk FOLDER` writes a test library (H.264 and HEVC
films with a frame counter and a beep with a flash every second). Run on another folder:
`build/player/PopkaTV.app/Contents/MacOS/PopkaTV -libraryPath FOLDER`.

## Checked (2 December 2026, MacBook Pro M3 Pro, Pi 5 over Ethernet, Mac over Wi-Fi)

Test library from `make_samples`: 1080p24 H.264, 1080p30 HEVC, 720p25 H.264 series of two episodes, 720p30 HEVC
`S01E02` files, a dummy `.mkv`.

- Library: 6 movies and 2 series found, the `.mkv` listed as skipped; posters from files and from frames; a folder
  added and removed — rescanned within 1–1.5 s. First run on an empty folder: `Movies/`, `Series/`, `README.txt`
  created. Resume: films reopened at the saved place (104 s, 34 s); Continue watching lists them; at the end of
  episode 1 episode 2 started by itself; language switched both ways and kept (`defaults` key `language`).
- TV (Pi monitor): first frame on the monitor 225–327 ms after the `cast` (hub's log), 0.46–0.59 s after the button.
  Frames go out 245–250 ms ahead (minimum over 5-s windows ≥ 216 ms except the first frame of a stream), encoding
  6–7 ms on average. Every stream ended with **0 late frames** on the Pi: 1141 (1080p24 H.264, with pause, resume,
  seeks), 995, 894 (1080p30 HEVC source), 348, 153, 225, 119 (episodes).
- On a screen: the Mac pauses 254–286 ms after the press, resumes and seeks 303–308 ms after it.
- PopkaDisplay's menu (by its test hook `tools/screen`): the ▶ circle sends the film to the TV and takes it back;
  the player row's ⏯, seek, ⏮ ⏭ work; an episode switch gives the TV the new episode 313–327 ms after it starts.
- The Pi's keyboard with the lid «closed» (`tools/lid close`, keys by `pi/probes/keys_probe`): Space pauses and
  resumes, → +10 s, ← −10 s, Esc pauses and takes the film off the TV.

- Tablet (Galaxy Tab S5e, awake, PopkaDisplay's app in front): first frame 195 ms after the `cast`; 928 frames
  shown, 0 late (tablet's log), with a pause, a resume and a seek. Asleep (dozing, the app stopped) the tablet
  refuses at once with «No screen surface» — its app has no surface to play on; that is the tablet app's
  `MainActivity.movieOpen`, the same for any player.

**Not checked:** lip sync by eye or by measurement — the TV shows each frame at
the moment AVPlayer's clock gives for it and the Pi showed every frame on time, but the offset between the monitor's
picture and the Mac's sound (HDMI and monitor latency, Bluetooth headphones) was not measured; media keys and AirPods;
mouse clicks and the right-click menus (the checks above drove the app with `poke`); full screen; the folder picker;
real films (long, 4K, HDR, variable frame rate, rotated); the Intel half of the universal build.

Limits: no subtitles and no choice of audio track; HDR goes to the screens as 8-bit SDR; on the screens the picture
is H.264 at most 1080p (3–12 Mbit/s).

---

## По-русски

PopkaTV — свой плеер фильмов и сериалов из папки на Mac, без онлайн-источников. Когда запущена PopkaDisplay, кнопки
**ТВ** (монитор Малинки) и **Планшет** в плеере отдают картинку на эти экраны, а звук остаётся на Mac — вровень с ним.

**Библиотека:** при первом запуске — папка `~/Movies/PopkaTV` с `Movies/`, `Series/` и `README.txt` (другая — в
настройках). Фильм — файл или папка в `Movies/`; сериал — папка в `Series/`, в ней папки сезонов, или файлы с
`S01E02` в имени. Постер — `poster.jpg`/`poster.png` рядом, иначе кадр из видео. Место просмотра запоминается,
«Продолжить просмотр», следующая серия — сама. Форматы — `.mp4`, `.m4v`, `.mov` (H.264, HEVC); **MKV не
поддерживается** — перепаковать в MP4.

**Экраны:** Mac играет фильм сам (AVPlayer); PopkaTV читает тот же файл на четверть секунды вперёд, сжимает
аппаратным кодером H.264 и отдаёт хабу PopkaDisplay каждый кадр за 250 мс до его мига — с мигом, когда его
показывает Mac (по часам AVPlayer). Экран показывает кадр в этот миг. Mac ничего не задерживает; зато, пока фильм на
экране, пауза ждёт уже отданные кадры (~0,25 с), а пуск и перемотка — ~0,3 с. Панель PopkaDisplay (круг ▶, строка
плеера) и клавиши Малинки при закрытой крышке (пробел, ← →, Esc) — как у прежнего приёмника PopkaTV.

**Сборка:** `player/build.sh` (выпуск, arm64 + x86_64) или `player/build.sh --debug` (журнал и `player/tools/poke`).

**Проверено** (2.12.2026): библиотека, постеры, пересканирование, продолжение, следующая серия, язык; ТВ — первый
кадр через 225–327 мс после `cast`, кадры отдаются за 245–250 мс, на Малинке опоздавших 0 во всех потоках (1141,
995, 894 — из HEVC, 348, 153, 225, 119); пауза на экране — через 254–286 мс, пуск и перемотка — 303–308 мс; круг ▶ и
строка плеера (`tools/screen`), клавиши Малинки (`tools/lid close`, `keys_probe`). Планшет (не спит, PopkaDisplay на экране) — первый кадр через 195 мс после `cast`, показано 928, опоздало 0;
спящий планшет отвечает «No screen surface» (у приложения планшета нет поверхности). **Не проверено:** губы и звук на глаз и замером, медиаклавиши и AirPods, щелчки мышью, весь экран, настоящие
фильмы, Intel.
