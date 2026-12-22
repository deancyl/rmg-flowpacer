# RMG QSpeed customize.sh (由 KernelSU 安装器 source 执行)
# 纪律：绝不 exit / return，不强制覆写 webroot 的 SELinux 上下文，保障 WebUI 正常读取。

_VER=$(grep '^version=' "$MODPATH/module.prop" 2>/dev/null | head -n 1 | cut -d= -f2)
_VER="${_VER:-v0.1.0}"

ui_print "- RMG QSpeed ${_VER} (rmg_qspeed)"
ui_print "- 0 轮询 mq+fq_codel + 安全 TCP sysctl 三件套 + Wi-Fi 可选 HTB 塑形"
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

# 升级迁移：保留用户配置、备份与观测日志，不迁移 PID/FIFO/锁
_OLD_RUN="/data/adb/modules/rmg_qspeed/run"
_NEW_RUN="$MODPATH/run"
if [ -d "$_OLD_RUN" ]; then
  ui_print "- 升级迁移: 保留用户配置与观测记录"
  for _f in mode wifi_mode wifi_up_mbit wifi_profiles.conf sysctl.orig events.log baseline_stats.txt; do
    if [ -f "$_OLD_RUN/$_f" ]; then
      cp -a "$_OLD_RUN/$_f" "$_NEW_RUN/$_f" 2>/dev/null \
        && ui_print "  已迁移: $_f"
    fi
  done
fi

export MODULE_HOT_INSTALL_REQUEST=true
export MODULE_HOT_RUN_SCRIPT=hotinstall.sh

ui_print "- 安装就绪 (支持 KernelSU 原生热安装)"
ui_print "- 卡片【执行】按钮: 状态体检与立即同步 | 【打开】按钮: WebUI 控制台"
