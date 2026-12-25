#!/system/bin/sh
# RMG FlowPacer service.sh (rmg_qspeed)
unset ASH_STANDALONE
if [ -z "${_QSP_MKSH:-}" ] && [ -x /system/bin/sh ]; then
  export _QSP_MKSH=1
  exec /system/bin/sh "$0" "$@"
fi
case ":$PATH:" in
  *:/data/adb/ksu/bin:*) ;;
  *) [ -d /data/adb/ksu/bin ] && export PATH="$PATH:/data/adb/ksu/bin" ;;
esac

MODDIR="${0%/*}"
[ "$MODDIR" = "$0" ] && MODDIR="/data/adb/modules/rmg_qspeed"
[ -f "$MODDIR/disable" ] || [ -f "$MODDIR/remove" ] && exit 0

RUN="$MODDIR/run"
mkdir -p "$RUN" 2>/dev/null

# 清理可能残留的旧守护进程（严格校验 cmdline）
/system/bin/sh "$MODDIR/scripts/qspeed.sh" stop_daemons >/dev/null 2>&1

# 立即同步一次并启动 0 轮询 netlink 监听
/system/bin/sh "$MODDIR/scripts/qspeed.sh" start >/dev/null 2>&1

# 异步补齐开机/冷启动窗口，完成后自动退出（0 常驻轮询）
(
  if [ "$(getprop sys.boot_completed 2>/dev/null)" = "1" ]; then
    sleep 3
    /system/bin/sh "$MODDIR/scripts/qspeed.sh" sync >/dev/null 2>&1
  else
    sleep 15
    /system/bin/sh "$MODDIR/scripts/qspeed.sh" sync >/dev/null 2>&1
    sleep 15
    /system/bin/sh "$MODDIR/scripts/qspeed.sh" sync >/dev/null 2>&1
  fi
) </dev/null >/dev/null 2>&1 &
exit 0
