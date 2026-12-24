#!/system/bin/sh
# RMG QSpeed v0.3.1 — 0 轮询 netlink 监听守护 (ip -o monitor link)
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

RUN="$MODDIR/run"
FIFO="$RUN/link.fifo"
IP_BIN="/system/bin/ip"; [ -x "$IP_BIN" ] || IP_BIN="ip"
umask 0022
mkdir -p "$RUN" 2>/dev/null

_wl_st() { [ -r "/proc/$1/stat" ] && awk '{sub(/^[0-9]+ \(.*\) /,""); print $20}' "/proc/$1/stat" 2>/dev/null; }
_wl_write_pid() {
  _wls=$(_wl_st "$2")
  if [ -n "$_wls" ]; then echo "${2}:${_wls}" > "$1"; else echo "$2" > "$1"; fi
}

if [ -r "$RUN/watch.pid" ]; then
  IFS= read -r _old_raw < "$RUN/watch.pid" 2>/dev/null
  _old="${_old_raw%%:*}"
  case "$_old" in ''|*[!0-9]*) ;; *)
    if [ "$_old" != "$$" ] && [ -r "/proc/$_old/cmdline" ] && grep -q "watch_link.sh" "/proc/$_old/cmdline" 2>/dev/null; then
      case "$_old_raw" in
        *:*) [ "$(_wl_st "$_old")" = "${_old_raw#*:}" ] && exit 0 ;;
        *) exit 0 ;;
      esac
    fi
    ;;
  esac
fi
_wl_write_pid "$RUN/watch.pid" "$$"

IPMON_PID=""
cleanup() {
  if [ -n "$IPMON_PID" ] && [ -r "/proc/$IPMON_PID/cmdline" ] && grep -q "monitor" "/proc/$IPMON_PID/cmdline" 2>/dev/null; then
    kill "$IPMON_PID" 2>/dev/null
  fi
  rm -f "$FIFO" "$RUN/ipmon.pid" "$RUN/watch.pid" 2>/dev/null
  exit 0
}
trap cleanup INT TERM EXIT

last_sync=0
retry=0
while [ "$retry" -lt 3 ]; do
  [ -f "$MODDIR/disable" ] || [ -f "$MODDIR/remove" ] && break
  rm -f "$FIFO" 2>/dev/null
  mkfifo "$FIFO" 2>/dev/null || break
  "$IP_BIN" -o monitor link > "$FIFO" 2>/dev/null &
  IPMON_PID=$!
  _wl_write_pid "$RUN/ipmon.pid" "$IPMON_PID"

  while IFS= read -r line; do
    [ -f "$MODDIR/disable" ] || [ -f "$MODDIR/remove" ] && cleanup
    case "$line" in
      *" wlan0:"*|*" rmnet_data"*)
        case "$line" in
          *"state UP"*|*"state DOWN"*|*"state UNKNOWN"*|*"NO-CARRIER"*|*"LOWER_UP"*|*"Deleted "*)
            now=$(date +%s 2>/dev/null || echo 0)
            if [ $(( now - last_sync )) -ge 5 ]; then
              sleep 2
              last_sync=$(date +%s 2>/dev/null || echo 0)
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
  retry=$(( retry + 1 ))
  sleep 3
done
cleanup
