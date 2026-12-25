#!/system/bin/sh
# RMG FlowPacer — 0 轮询 netlink 监听守护 (ip -o monitor link)
# 平时阻塞睡在 FIFO 上，CPU 占用接近 0，不定时唤醒手机。
unset ASH_STANDALONE
if [ -z "${_QSP_MKSH:-}" ] && [ -x /system/bin/sh ]; then
  export _QSP_MKSH=1
  exec /system/bin/sh "$0" "$@"
fi
case ":$PATH:" in
  *:/data/adb/ksu/bin:*) ;;
  *) [ -d /data/adb/ksu/bin ] && export PATH="$PATH:/data/adb/ksu/bin" ;;
esac

MODDIR="${0%/*}/.."
case "$MODDIR" in
  */scripts/..) MODDIR="${MODDIR%/scripts/..}" ;;
esac
[ -f "$MODDIR/module.prop" ] || MODDIR="/data/adb/modules/rmg_qspeed"
[ -f "$MODDIR/disable" ] || [ -f "$MODDIR/remove" ] && exit 0
. "$MODDIR/scripts/qspeed_lib.sh"

FIFO="$RUN/link.fifo"

if qsp_alive_pidfile "$RUN/watch.pid" "watch_link.sh" >/dev/null; then
  exit 0
fi
umask 0022
qsp_write_pidfile "$RUN/watch.pid" "$$"

IPMON_PID=""
cleanup() {
  local _wp_raw="" _wp=""
  trap - INT TERM EXIT
  if [ -n "$IPMON_PID" ] && [ -r "/proc/$IPMON_PID/cmdline" ] && grep -q "monitor" "/proc/$IPMON_PID/cmdline" 2>/dev/null; then
    kill "$IPMON_PID" 2>/dev/null
  fi
  if [ -r "$RUN/watch.pid" ]; then
    IFS= read -r _wp_raw < "$RUN/watch.pid" 2>/dev/null
    _wp="${_wp_raw%%:*}"
  fi
  if [ "$_wp" = "$$" ]; then
    rm -f "$FIFO" "$RUN/ipmon.pid" "$RUN/watch.pid" 2>/dev/null
  fi
  exit 0
}
trap cleanup INT TERM EXIT

last_sync=0
retry=0
while [ "$retry" -lt 3 ]; do
  [ -f "$MODDIR/disable" ] || [ -f "$MODDIR/remove" ] && break
  rm -f "$FIFO" 2>/dev/null
  mkfifo "$FIFO" 2>/dev/null || break
  mon_start=$(uptime_s)
  "$IP_BIN" -o monitor link > "$FIFO" 2>/dev/null &
  IPMON_PID=$!
  qsp_write_pidfile "$RUN/ipmon.pid" "$IPMON_PID"

  while IFS= read -r line; do
    [ -f "$MODDIR/disable" ] || [ -f "$MODDIR/remove" ] && cleanup
    case "$line" in
      *" wlan0:"*|*" rmnet_data"*)
        case "$line" in
          *"state UP"*|*"state DOWN"*|*"state UNKNOWN"*|*"NO-CARRIER"*|*"LOWER_UP"*|*"Deleted "*)
            now=$(uptime_s)
            if [ $(( now - last_sync )) -ge 5 ]; then
              sleep 2
              last_sync=$(uptime_s)
              /system/bin/sh "$MODDIR/scripts/qspeed.sh" sync >/dev/null 2>&1
            fi
            ;;
        esac
        ;;
    esac
  done < "$FIFO"

  if [ -n "$IPMON_PID" ] && [ -r "/proc/$IPMON_PID/cmdline" ] && grep -q "monitor" "/proc/$IPMON_PID/cmdline" 2>/dev/null; then
    kill "$IPMON_PID" 2>/dev/null
  fi
  IPMON_PID=""
  mon_dur=$(( $(uptime_s) - mon_start ))
  if [ "$mon_dur" -lt 10 ]; then
    retry=$(( retry + 1 ))
  else
    retry=0
  fi
  sleep 3
done
cleanup
