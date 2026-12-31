#!/bin/sh
case "$1" in
  onbatt-shutdown)
    logger -t upssched-cmd "On battery too long: starting forced shutdown (FSD)"
    /usr/sbin/upsmon -c fsd
    ;;
esac
