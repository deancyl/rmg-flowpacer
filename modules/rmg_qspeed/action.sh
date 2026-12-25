#!/system/bin/sh
# RMG FlowPacer - KernelSU Manager 【执行】按钮入口 (action.sh)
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
_VER="${_VER:-v0.4.0}"

echo "=========================================="
echo "  RMG FlowPacer ${_VER} (HTB双类+u32+FQ) 体检"
echo "=========================================="
echo ""

if [ -f "$MODDIR/disable" ]; then
  echo "[!] 模块开关状态: 已标记禁用 (disable)"
  echo "    以下为当前只读观测。"
  echo ""
else
  _start_err=""
  if ! _start_err="$(/system/bin/sh "$MODDIR/scripts/qspeed.sh" start 2>&1)"; then
    echo "[!] 告警: 启动/同步守护返回异常: ${_start_err:-exit non-zero}"
    echo ""
  fi
fi

/system/bin/sh "$MODDIR/scripts/qspeed.sh" summary
echo ""
/system/bin/sh "$MODDIR/scripts/qspeed.sh" report

_roam=0
[ -r "$RUN/roam_count" ] && read -r _roam < "$RUN/roam_count" 2>/dev/null
case "$_roam" in ''|*[!0-9]*) _roam=0 ;; esac
_since=""
[ -r "$RUN/audit_since" ] && IFS= read -r _since < "$RUN/audit_since" 2>/dev/null

echo ""
echo "[有效审计记录 (最新 6 条 | 统计自 ${_since:-启动以来} | AP漫游 ${_roam} 次)]:"
if [ -s "$RUN/audit.log" ]; then
  _eff="$(grep -E 'SESS_END|AUDIT_|CAL_|WARN|ADAPT_EXIT' "$RUN/audit.log" 2>/dev/null | tail -n 6)"
  if [ -n "$_eff" ]; then
    printf '%s\n' "$_eff" | sed 's/^/  /'
  else
    echo "  (暂无有效审计事件 — HTB 会话结束或自适应调速后自动生成)"
  fi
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
echo "如需测速校准、管理 AP/SSID 档案、清空审计或复制诊断，请点击【打开】进入 WebUI"
exit 0
