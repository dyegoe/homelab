#!/bin/sh
case "$1" in
  onbatt-shutdown)
    logger -t upssched-cmd "On battery too long: would start FSD (log only)"
    # Enable once nut-client runs on all nodes:
    # /usr/sbin/upsmon -c fsd
    ;;
esac
