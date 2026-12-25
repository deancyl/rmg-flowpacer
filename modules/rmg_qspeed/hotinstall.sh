#!/system/bin/sh
# RMG FlowPacer - KernelSU 原生热安装钩子
unset ASH_STANDALONE
MODDIR="${0%/*}"
[ "$MODDIR" = "$0" ] && MODDIR="/data/adb/modules/rmg_qspeed"

if [ ! -f "$MODDIR/disable" ] && [ ! -f "$MODDIR/remove" ] && [ -f "$MODDIR/service.sh" ]; then
  exec /system/bin/sh "$MODDIR/service.sh" >/dev/null 2>&1
fi

exit 0
