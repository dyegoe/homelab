#!/bin/bash
IFACE="end0"

# WAN LED: network link + RX/TX activity
echo netdev > /sys/class/leds/green:wan/trigger
echo "$IFACE" > /sys/class/leds/green:wan/device_name
echo 1 > /sys/class/leds/green:wan/link
echo 1 > /sys/class/leds/green:wan/rx
echo 1 > /sys/class/leds/green:wan/tx

# LAN LED: allow nut user to control it
chgrp nut /sys/class/leds/green:lan/trigger /sys/class/leds/green:lan/brightness
chmod 664 /sys/class/leds/green:lan/trigger /sys/class/leds/green:lan/brightness

# Wait up to 30s for the USB driver and upsd to finish initializing
STATUS=""
for _ in $(seq 1 15); do
  STATUS=$(upsc eaton@localhost ups.status 2>/dev/null)
  if echo "$STATUS" | grep -qE '\b(OL|OB)\b'; then
    break
  fi
  sleep 2
done

if echo "$STATUS" | grep -qw "OL"; then
  echo default-on > /sys/class/leds/green:lan/trigger
elif echo "$STATUS" | grep -qw "OB"; then
  echo heartbeat > /sys/class/leds/green:lan/trigger
else
  echo none > /sys/class/leds/green:lan/trigger
  echo 0 > /sys/class/leds/green:lan/brightness
fi
