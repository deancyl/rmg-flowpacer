#!/system/bin/sh
# RMG FlowPacer uninstall.sh (rmg_qspeed)
unset ASH_STANDALONE
if [ -z "${_QSP_MKSH:-}" ] && [ -x /system/bin/sh ]; then
  export _QSP_MKSH=1
  exec /system/bin/sh "$0" "$@"
fi

MODDIR="${0%/*}"
[ "$MODDIR" = "$0" ] && MODDIR="/data/adb/modules/rmg_qspeed"

if [ -f "$MODDIR/scripts/qspeed.sh" ]; then
  /system/bin/sh "$MODDIR/scripts/qspeed.sh" restore >/dev/null 2>&1
fi

if [ -x /data/adb/ksud ]; then
  KSU_MODULE=rmg_qspeed /data/adb/ksud module config set --temp override.description "" >/dev/null 2>&1 || true
fi

rm -rf "$MODDIR/run" 2>/dev/null
exit 0
