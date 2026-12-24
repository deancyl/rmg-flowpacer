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
_VER="${_VER:-v0.3.1}"

echo "=========================================="
echo "  RMG QSpeed ${_VER} (HTB双类+u32+FQ) 体检"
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
echo "[审计日志 (最新 6 条)]:"
if [ -s "$RUN/audit.log" ]; then
  tail -n 6 "$RUN/audit.log" | sed 's/^/  /'
else
  echo "  (暂无审计记录 — HTB 激活/释放或自适应调速后自动生成)"
fi

echo ""
echo "[最近事件 (最新 6 条)]:"
if [ -s "$RUN/events.log" ]; then
  tail -n 6 "$RUN/events.log" | sed 's/^/  /'
else
  echo "  (暂无事件)"
fi

echo ""
echo "=========================================="
echo "如需测速校准、配置 SSID 档位或开关被动自适应，请点击【打开】进入 WebUI"
exit 0
