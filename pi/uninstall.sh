#!/bin/sh
# PopkaDisplay — remove the receiver installed by install.sh (docs/INSTALL-PI.md).
#
#   ./uninstall.sh [--prefix DIR] [--purge]
#
#   --prefix DIR   the same as given to install.sh (default /usr/local)
#   --purge        also delete /var/lib/popka-rx: the Pi's key, paired Macs, wallpaper, settings
#
# Stops and removes the services popka-rx and popka-usbnet, the programs, /etc/default/popka-rx and the Bonjour
# announcement. Left as they are: apt packages, the boot target (back to the desktop on a Desktop image:
# sudo systemctl set-default graphical.target), the cable bridge if you made one (sudo popka-bridge remove — before
# this script), this folder with its builds.
set -eu
PREFIX=/usr/local
PURGE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --prefix) PREFIX=${2:-}; shift ;;
    --prefix=*) PREFIX=${1#--prefix=} ;;
    --purge) PURGE=1 ;;
    -h|--help) sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done
if [ "$(id -u)" -eq 0 ]; then SUDO=; else SUDO=sudo; fi
for s in popka-rx popka-usbnet; do
  if [ -f "/etc/systemd/system/$s.service" ]; then
    $SUDO systemctl disable -q --now "$s" 2>/dev/null || true
    $SUDO rm -f "/etc/systemd/system/$s.service"
    echo "removed service $s"
  fi
done
$SUDO systemctl daemon-reload
for f in "$PREFIX/bin/popka-rx" "$PREFIX/bin/popka-usbnet" "$PREFIX/sbin/popka-bridge" /etc/default/popka-rx \
         /etc/avahi/services/popkadisplay.service; do
  if [ -e "$f" ]; then $SUDO rm -f "$f"; echo "removed $f"; fi
done
if [ $PURGE = 1 ] && [ -d /var/lib/popka-rx ]; then
  $SUDO rm -rf /var/lib/popka-rx
  echo "removed /var/lib/popka-rx (key, pairings, wallpaper, settings)"
fi
echo "Done. The monitor shows the console again."
