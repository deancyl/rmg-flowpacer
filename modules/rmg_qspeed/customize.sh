# RMG FlowPacer customize.sh (由 KernelSU 安装器 source 执行)
# 纪律：绝不 exit / return，不强制覆写 webroot 的 SELinux 上下文，保障 WebUI 正常读取。

_VER=$(grep '^version=' "$MODPATH/module.prop" 2>/dev/null | head -n 1 | cut -d= -f2)
_VER="${_VER:-v0.4.0}"

ui_print "- RMG FlowPacer ${_VER} (rmg_qspeed)"
ui_print "- 实测总冠军 HTB+FQ 塑形内核 (无 CoDel 丢包 / 无 sysctl 改动)"
ui_print "- 混合策略: 按需点测档案 + 零偷跑流量被动自适应"
ui_print "- 保护热点 clsact BPF、tun0 与 IMS PDN，不触碰 mangle/nat/ip rule"
ui_print "- 设备: $(getprop ro.product.model) / Android $(getprop ro.build.version.release)"

if command -v set_perm_recursive >/dev/null 2>&1; then
  set_perm_recursive "$MODPATH/scripts" 0 0 0755 0755
  set_perm "$MODPATH/service.sh" 0 0 0755
  set_perm "$MODPATH/uninstall.sh" 0 0 0755
  set_perm "$MODPATH/action.sh" 0 0 0755
  set_perm "$MODPATH/hotinstall.sh" 0 0 0755
  set_perm "$MODPATH/customize.sh" 0 0 0755
  set_perm "$MODPATH/module.prop" 0 0 0644
else
  chmod 0755 "$MODPATH" "$MODPATH/scripts" 2>/dev/null
  chmod 0755 "$MODPATH"/*.sh "$MODPATH/scripts"/*.sh 2>/dev/null
  chmod 0644 "$MODPATH/module.prop" 2>/dev/null
fi

mkdir -p "$MODPATH/run" 2>/dev/null
chmod 0755 "$MODPATH/run" 2>/dev/null

# 升级迁移：保留用户配置与观测记录，不迁移旧 PID/FIFO/锁
_OLD_RUN="/data/adb/modules/rmg_qspeed/run"
_NEW_RUN="$MODPATH/run"
if [ -d "$_OLD_RUN" ]; then
  ui_print "- 升级迁移: 保留用户配置与日志"
  for _f in mode adaptive cell_rate wifi_profiles.conf audit.log audit_stats audit_since roam_count last_session last_net_sig events.log; do
    if [ -f "$_OLD_RUN/$_f" ]; then
      cp -a "$_OLD_RUN/$_f" "$_NEW_RUN/$_f" 2>/dev/null \
        && ui_print "  已迁移: $_f"
    fi
  done
fi

export MODULE_HOT_INSTALL_REQUEST=true
export MODULE_HOT_RUN_SCRIPT=hotinstall.sh

ui_print "- 安装就绪 (支持 KernelSU 原生热安装)"
ui_print "- 卡片【执行】按钮: 状态体检与同步 | 【打开】按钮: WebUI 控制台"
