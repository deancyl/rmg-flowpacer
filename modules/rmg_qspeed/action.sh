#!/system/bin/sh
# RMG QSpeed - KernelSU Manager 【执行】按钮入口 (action.sh)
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
RUN="$MODDIR/run"
mkdir -p "$RUN" 2>/dev/null

_VER=$(grep '^version=' "$MODDIR/module.prop" 2>/dev/null | head -n 1 | cut -d= -f2)
_VER="${_VER:-v0.1.0}"

echo "=========================================="
echo "  RMG QSpeed ${_VER} 状态体检与同步"
echo "=========================================="
echo ""

if [ -f "$MODDIR/disable" ]; then
  echo "[!] 模块开关状态: 已标记禁用 (disable)"
  echo "    以下为当前只读观测。"
  echo ""
else
  /system/bin/sh "$MODDIR/scripts/qspeed.sh" start >/dev/null 2>&1
fi

/system/bin/sh "$MODDIR/scripts/qspeed.sh" report

echo ""
echo "[最近事件 (最新 5 条)]:"
if [ -s "$RUN/events.log" ]; then
  tail -n 5 "$RUN/events.log" | sed 's/^/  /'
else
  echo "  (暂无事件)"
fi

echo ""
echo "=========================================="
echo "如需切换模式或配置 Wi-Fi HTB 限速，请点击【打开】进入 WebUI"
exit 0
