#!/bin/sh
# PopkaDisplay — install the receiver on a Raspberry Pi 5 (Raspberry Pi OS 64-bit, Lite or Desktop).
# Run from the unpacked pi/ folder as a normal user with sudo (docs/INSTALL-PI.md):
#
#   ./install.sh [--lang en|ru] [--prefix DIR] [--keep-desktop] [--restart]
#
#   --lang en|ru     language of the text on the monitor (default: en; kept on re-runs unless given)
#   --prefix DIR     where programs go: DIR/bin/popka-rx, DIR/bin/popka-usbnet, DIR/sbin/popka-bridge (default /usr/local)
#   --keep-desktop   Desktop image: do not switch the boot to console (the desktop then keeps the HDMI screen and the
#                    receiver cannot show anything until you stop it yourself)
#   --restart        restart the services even if nothing changed (developer workflow: tools/pi build)
#
# What it does (safe to run again — it only changes what differs):
#   1. apt-installs the build and runtime packages that are missing;
#   2. builds popka-rx (receiver) and popka-usbnet (USB cable to the Mac) here, in rx/build and usbnet/build;
#   3. installs them to PREFIX, plus the cable bridge helper as PREFIX/sbin/popka-bridge;
#   4. writes the systemd services popka-rx and popka-usbnet (run as root: the receiver owns the HDMI screen) and
#      /etc/default/popka-rx (POPKA_LANG), enables avahi-daemon (the Mac finds the Pi by Bonjour);
#   5. Desktop image: boot to console instead of the desktop (the receiver needs the screen to itself);
#   6. (re)starts what changed and says whether a reboot is needed.
# Pairing keys and settings in /var/lib/popka-rx are never touched.
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
PREFIX=/usr/local
LANG_SET=
KEEP_DESKTOP=0
RESTART=0
while [ $# -gt 0 ]; do
  case "$1" in
    --lang) LANG_SET=${2:-}; shift ;;
    --lang=*) LANG_SET=${1#--lang=} ;;
    --prefix) PREFIX=${2:-}; shift ;;
    --prefix=*) PREFIX=${1#--prefix=} ;;
    --keep-desktop) KEEP_DESKTOP=1 ;;
    --restart) RESTART=1 ;;
    -h|--help) sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $1 (see ./install.sh --help)" >&2; exit 2 ;;
  esac
  shift
done
case "$LANG_SET" in ""|en|ru) ;; *) echo "--lang: en or ru" >&2; exit 2 ;; esac
case "$PREFIX" in /*) ;; *) echo "--prefix: an absolute path" >&2; exit 2 ;; esac
BINDIR=$PREFIX/bin
SBINDIR=$PREFIX/sbin

say() { printf '%s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }
if [ "$(id -u)" -eq 0 ]; then SUDO=; else SUDO=sudo; fi
REBOOT=0
CHANGED_RX=0
CHANGED_USB=0

# ── 0. what we run on ──
step "System"
MODEL=$(tr -d '\0' < /proc/device-tree/model 2>/dev/null || echo unknown)
. /etc/os-release
say "$MODEL; $PRETTY_NAME; $(uname -m)"
[ "$(uname -m)" = aarch64 ] || { echo "needs 64-bit Raspberry Pi OS (aarch64)" >&2; exit 1; }
case "$MODEL" in *"Raspberry Pi 5"*) ;; *) say "warning: made for Raspberry Pi 5 (hardware HEVC decoder); this is not one" ;; esac
case "${VERSION_CODENAME:-}" in trixie) ;; *) say "warning: tested on Raspberry Pi OS trixie (Debian 13); this is ${VERSION_CODENAME:-unknown}" ;; esac
[ -d "$HERE/rx" ] && [ -d "$HERE/usbnet" ] || { echo "run from the pi/ folder (rx/ and usbnet/ next to install.sh)" >&2; exit 1; }
if [ -n "$SUDO" ]; then $SUDO true || { echo "needs sudo" >&2; exit 1; }; fi

# ── 1. packages ──
step "Packages"
# a package with another name on older releases (Debian 12: no «t64»): the first one apt knows
pick() {
  for p in "$@"; do
    if apt-cache show "$p" >/dev/null 2>&1; then echo "$p"; return; fi
  done
  echo "$1"
}
PKGS="cmake g++ make pkg-config libavcodec-dev libavformat-dev libavutil-dev libdrm-dev
  libcairo2 libpango-1.0-0 libpangocairo-1.0-0 $(pick libglib2.0-0t64 libglib2.0-0) $(pick libssl3t64 libssl3)
  $(pick libasound2t64 libasound2) fonts-dejavu-core avahi-daemon kmod"
MISSING=
for p in $PKGS; do
  dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q 'install ok installed' || MISSING="$MISSING $p"
done
if [ -n "$MISSING" ]; then
  say "installing:$MISSING"
  $SUDO apt-get update -qq
  $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends $MISSING
else
  say "all present"
fi

# ── 2. build ──
build() {   # build папка цель
  dir=$HERE/$1
  log=$dir/build/make.log
  mkdir -p "$dir/build"
  if ! { cmake -S "$dir" -B "$dir/build" -DCMAKE_BUILD_TYPE=Release && cmake --build "$dir/build" -j4; } >"$log" 2>&1; then
    grep -E 'error|Error' "$log" | head -20 >&2 || tail -20 "$log" >&2
    echo "build of $2 failed (full log: $log)" >&2
    exit 1
  fi
  grep -E 'warning' "$log" || true
  say "$2: built"
}
step "Build"
build rx popka-rx
build usbnet popka-usbnet

# ── 3. programs ──
step "Programs → $BINDIR"
put() {   # файл куда режим — только если другое; 0 — поставлен
  if $SUDO cmp -s "$1" "$2" 2>/dev/null; then return 1; fi
  $SUDO install -D -m "$3" "$1" "$2"
  say "installed $2"
}
put "$HERE/rx/build/popka-rx" "$BINDIR/popka-rx" 755 && CHANGED_RX=1 || true
put "$HERE/usbnet/build/popka-usbnet" "$BINDIR/popka-usbnet" 755 && CHANGED_USB=1 || true
put "$HERE/usbnet/bridge.sh" "$SBINDIR/popka-bridge" 755 || true
[ $CHANGED_RX = 1 ] || [ $CHANGED_USB = 1 ] || say "unchanged"

# ── 4. services and settings ──
step "Services"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
UNITS=0
unit() {   # шаблон имя; 0 — поставлена или изменилась
  sed "s|@BINDIR@|$BINDIR|g" "$1" > "$TMP/$2"
  if cmp -s "$TMP/$2" "/etc/systemd/system/$2"; then return 1; fi
  $SUDO install -m 644 "$TMP/$2" "/etc/systemd/system/$2"
  say "wrote /etc/systemd/system/$2"
  UNITS=1
}
unit "$HERE/rx/popka-rx.service.in" popka-rx.service && CHANGED_RX=1 || true
unit "$HERE/usbnet/popka-usbnet.service.in" popka-usbnet.service && CHANGED_USB=1 || true
[ $UNITS = 1 ] && $SUDO systemctl daemon-reload
for s in popka-rx popka-usbnet avahi-daemon; do
  systemctl is-enabled -q "$s" 2>/dev/null || { $SUDO systemctl enable -q "$s"; say "enabled $s"; }
done
systemctl is-active -q avahi-daemon || $SUDO systemctl start avahi-daemon

DEF=/etc/default/popka-rx
if [ ! -f "$DEF" ]; then
  printf '%s\n' "# PopkaDisplay receiver settings (popka-rx.service reads this; apply: sudo systemctl restart popka-rx)" \
    "# Language of the text on the monitor (clock, pairing code, notices): en or ru" \
    "POPKA_LANG=${LANG_SET:-en}" > "$TMP/default"
  $SUDO install -m 644 "$TMP/default" "$DEF"
  say "wrote $DEF (POPKA_LANG=${LANG_SET:-en})"
  CHANGED_RX=1
elif [ -n "$LANG_SET" ] && ! grep -qx "POPKA_LANG=$LANG_SET" "$DEF"; then
  { grep -v '^POPKA_LANG=' "$DEF"; echo "POPKA_LANG=$LANG_SET"; } > "$TMP/default"
  $SUDO install -m 644 "$TMP/default" "$DEF"
  say "$DEF: POPKA_LANG=$LANG_SET"
  CHANGED_RX=1
else
  say "$DEF: $(grep '^POPKA_LANG=' "$DEF" || echo 'POPKA_LANG not set (English)')"
fi

# ── 5. the HDMI screen belongs to the receiver ──
step "Screen"
if [ "$(systemctl get-default)" = graphical.target ]; then
  if [ $KEEP_DESKTOP = 1 ]; then
    say "desktop boot kept (--keep-desktop): the receiver shows nothing while the desktop runs"
  else
    $SUDO systemctl set-default -q multi-user.target
    say "boot switched from desktop to console (the receiver needs the HDMI screen); undo: sudo systemctl set-default graphical.target"
    REBOOT=1
  fi
else
  say "console boot — the receiver takes the screen over the console"
fi

# ── 6. start ──
step "Start"
start() {   # служба изменилась
  if [ $REBOOT = 1 ]; then return; fi
  if [ "$2" = 1 ] || [ $RESTART = 1 ] || ! systemctl is-active -q "$1"; then
    $SUDO systemctl restart "$1"
    sleep 1
  fi
  say "$1: $(systemctl is-active "$1" || true)"
}
start popka-rx $CHANGED_RX
start popka-usbnet $CHANGED_USB

echo
if [ $REBOOT = 1 ]; then
  say "Done. REBOOT NEEDED: sudo reboot"
else
  say "Done. No reboot needed."
fi
say "Next: on the Mac, open PopkaDisplay in the menu bar — it finds this Pi; the first time a pairing code appears on the monitor."
