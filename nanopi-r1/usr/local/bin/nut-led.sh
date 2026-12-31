#!/bin/bash
LED="/sys/class/leds/green:lan"

case "$NOTIFYTYPE" in
  ONLINE|COMMOK)
    echo default-on > "$LED/trigger"
    ;;
  ONBATT)
    echo heartbeat > "$LED/trigger"
    ;;
  LOWBATT|FSD)
    if grep -qw timer "$LED/trigger"; then
      echo timer > "$LED/trigger"
    else
      echo heartbeat > "$LED/trigger"
    fi
    ;;
  COMMBAD|NOCOMM)
    echo none > "$LED/trigger"
    echo 0 > "$LED/brightness"
    ;;
esac

exec /usr/sbin/upssched "$@"
