#!/bin/sh
# Мост Pi к роутеру (docs/CABLE.md): eth0 и провод к Mac (popka-usb) — в одном мосту br0; Mac по проводу получает адрес
# и интернет от роутера. Адрес Pi — на мосту (MAC моста = MAC eth0: роутер выдаёт тот же адрес).
#   sudo bridge.sh try      — включить; не подтвердили за 90 с (sudo bridge.sh ok) — откатить само
#   sudo bridge.sh ok       — подтвердить (связь с Pi есть)
#   sudo bridge.sh remove   — убрать мост, вернуть «Wired connection 1»
set -u
WIRED="Wired connection 1"
MARK=/run/popka-bridge-ok
case "${1:-}" in
  try)
    rm -f "$MARK"
    MAC=$(cat /sys/class/net/eth0/address)
    nmcli con show popka-br >/dev/null 2>&1 || nmcli con add type bridge ifname br0 con-name popka-br \
      bridge.stp no bridge.forward-delay 0 ethernet.cloned-mac-address "$MAC" ipv4.method auto ipv6.method auto \
      connection.autoconnect yes connection.autoconnect-slaves yes >/dev/null
    nmcli con show popka-br-eth0 >/dev/null 2>&1 || nmcli con add type bridge-slave ifname eth0 master br0 \
      con-name popka-br-eth0 connection.autoconnect yes >/dev/null
    nmcli con mod "$WIRED" connection.autoconnect no
    # дальше — отдельно от ssh (сеть на миг пропадёт): включить, ждать подтверждения, иначе — назад
    systemd-run --unit popka-bridge-try --collect sh -c "
      nmcli con up popka-br; nmcli con up popka-br-eth0
      systemctl restart popka-usbnet 2>/dev/null
      sleep 90
      if [ ! -f $MARK ]; then
        logger -t popka-bridge 'мост не подтвердили за 90 с — откат'
        nmcli con down popka-br; nmcli con mod '$WIRED' connection.autoconnect yes; nmcli con up '$WIRED'
        nmcli con del popka-br-eth0 popka-br
        systemctl restart popka-usbnet 2>/dev/null
      fi" >/dev/null 2>&1
    echo "мост включается; подтвердить за 90 с: sudo $0 ok" ;;
  ok)
    touch "$MARK"; echo "мост подтверждён" ;;
  remove)
    nmcli con mod "$WIRED" connection.autoconnect yes
    nmcli con del popka-br-eth0 popka-br 2>/dev/null
    nmcli con up "$WIRED"
    systemctl restart popka-usbnet 2>/dev/null
    echo "мост убран" ;;
  *) sed -n '2,7p' "$0"; exit 2 ;;
esac
