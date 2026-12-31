#!/system/bin/sh
# RMG FlowPacer — 低功耗加固版被动自适应实验控制器 (默认关闭)
# 核心设计：
#   1. 共用 qspeed_lib.sh 的 LOCKD 原子锁 + apply_htb_fq/restore_iface（零重复、零竞态）；
#   2. 严格门控：pinned 锁定口跳过 dumpsys power（30s 静默）；未锁定口用 dumpsys power | head -n 60 权威判定，息屏 30s->60s->120s 退避、亮屏空闲 10s->15s->20s 退避；
#   3. 热循环零 subshell fork（纯 mksh 内联 read 读取 mode/adaptive/uptime/tx_bytes）；
#   4. 严格保护 is_pinned：固定档案/档位下绝不改写速率；
#   5. 3 样本中位数 RTT + 慢上浮 base_rtt + 漫游重置 + 2 次确认轻度拥塞/noisy_backoff + 30% 单步降幅封顶 + 千分位扩容加速；
#   6. 零额外 ping 审计：借用下一轮自然 RTT 采样验证 tighten 是否真降延迟（AUDIT_OK/FLAT/REVERT/EXPAND）。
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

PING_BIN="/system/bin/ping"; [ -x "$PING_BIN" ] || PING_BIN="ping"
PING6_BIN="/system/bin/ping6"; [ -x "$PING6_BIN" ] || PING6_BIN=""

# 单例自检（pid:starttime 防 PID 复用）
if qsp_alive_pidfile "$RUN/adaptive.pid" "adaptive.sh" >/dev/null; then
  exit 0
fi
umask 0022
qsp_write_pidfile "$RUN/adaptive.pid" "$$"
rm -f "$RUN/adap_dead_warned" 2>/dev/null

_EXIT_REASON="signal"
cleanup() {
  local r="${1:-$_EXIT_REASON}" _ap_raw="" _ap=""
  trap - INT TERM EXIT
  release_lock
  if [ -r "$RUN/adaptive.pid" ]; then
    IFS= read -r _ap_raw < "$RUN/adaptive.pid" 2>/dev/null
    _ap="${_ap_raw%%:*}"
  fi
  [ "$_ap" = "$$" ] && rm -f "$RUN/adaptive.pid" 2>/dev/null
  if [ "$r" = "signal" ]; then
    log_audit "ADAPT_EXIT reason=signal pid=$$"
  fi
  exit 0
}
trap 'cleanup signal' INT TERM EXIT

# S23U Android 16 实测：alpm 在亮屏/AOD 下恒为 2，panel/brightness 恒为 0；
# dumpsys power | head -n 60 仅 ~60-75ms（截断 99% 输出），零误判保留双字段权威判定。
screen_on() {
  local pwr=""
  pwr="$(dumpsys power 2>/dev/null | head -n 60)"
  [ -z "$pwr" ] && return 1
  case "$pwr" in
    *"mWakefulness=Awake"*"mHoldingDisplaySuspendBlocker=true"*|*"mHoldingDisplaySuspendBlocker=true"*"mWakefulness=Awake"*)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

hotspot_up() {
  local st=""
  [ -r /sys/class/net/swlan0/operstate ] || return 1
  read -r st < /sys/class/net/swlan0/operstate 2>/dev/null
  [ "$st" = "up" ]
}

# 纯 mksh 零 fork 读取单调秒，结果写入 NOW_S（消除热循环 $(uptime_s) subshell fork）
_read_uptime_s() {
  local _u="" _rest=""
  IFS=. read -r _u _rest < /proc/uptime 2>/dev/null
  case "$_u" in ''|*[!0-9]*) NOW_S=0 ;; *) NOW_S="$_u" ;; esac
}

# 纯 mksh 零 fork 读取 sysfs tx_bytes，结果写入 TX_BYTES（仅不可读时回退 /proc/net/dev）
_read_tx_bytes() {
  local _v=""
  if [ -r "/sys/class/net/$1/statistics/tx_bytes" ]; then
    read -r _v < "/sys/class/net/$1/statistics/tx_bytes" 2>/dev/null
    case "$_v" in
      ''|*[!0-9]*) ;;
      *) TX_BYTES="$_v"; return 0 ;;
    esac
  fi
  TX_BYTES="$(awk -v d="$1:" '$1==d{print $10; exit}' /proc/net/dev 2>/dev/null || echo 0)"
  case "$TX_BYTES" in ''|*[!0-9]*) TX_BYTES=0 ;; esac
}

htb_flag_get() {
  local dev="$1" v="0"
  if [ "$dev" = "wlan0" ]; then
    [ -r "$RUN/wlan_htb_active" ] && read -r v < "$RUN/wlan_htb_active" 2>/dev/null
  else
    [ -r "$RUN/cell_htb_active" ] && read -r v < "$RUN/cell_htb_active" 2>/dev/null
  fi
  [ "$v" = "1" ]
}

htb_flag_set() {
  local dev="$1" val="$2"
  if [ "$dev" = "wlan0" ]; then
    echo "$val" > "$RUN/wlan_htb_active" 2>/dev/null
  else
    echo "$val" > "$RUN/cell_htb_active" 2>/dev/null
  fi
}

# 原子写入 6 列 adaptive_state: <dev> <mbps> <cap> <base_rtt> <state_note> <cooldown_rem>
write_adapt_state() {
  printf '%s %s %s %s %s %s\n' "$1" "$2" "$3" "$4" "$5" "${6:-0}" > "$RUN/adaptive_state.tmp.$$" 2>/dev/null \
    && mv -f "$RUN/adaptive_state.tmp.$$" "$RUN/adaptive_state" 2>/dev/null \
    || rm -f "$RUN/adaptive_state.tmp.$$" 2>/dev/null
}

# 3 样本中位数 RTT（保留小数四舍五入，wlan0 与蜂窝均优先绑定出口并支持 IPv6 回退）
probe_median_rtt() {
  local dev="$1" target="$2" out="" med=""
  if [ "$dev" = "wlan0" ]; then
    out="$($PING_BIN -I wlan0 -c 3 -i 0.1 -W 1 "$target" 2>/dev/null)"
    if [ -z "$out" ] || ! printf '%s\n' "$out" | grep -q 'time='; then
      # 若目标为本地网关或未开启 tun0，允许无 -I 回退；开启 tun0 且目标为公网时绝不绕进代理测 RTT
      if [ "$target" != "223.5.5.5" ] || [ ! -d /sys/class/net/tun0 ]; then
        out="$($PING_BIN -c 3 -i 0.1 -W 1 "$target" 2>/dev/null)"
      fi
    fi
    if [ -z "$out" ] || ! printf '%s\n' "$out" | grep -q 'time='; then
      if [ -n "$PING6_BIN" ]; then
        out="$($PING6_BIN -I wlan0 -c 3 -i 0.1 -W 1 2400:3200::1 2>/dev/null)"
      else
        out="$($PING_BIN -6 -I wlan0 -c 3 -i 0.1 -W 1 2400:3200::1 2>/dev/null)"
      fi
    fi
  else
    out="$($PING_BIN -I "$dev" -c 3 -i 0.1 -W 1 "$target" 2>/dev/null)"
    if [ -z "$out" ] || ! printf '%s\n' "$out" | grep -q 'time='; then
      if [ -n "$PING6_BIN" ]; then
        out="$($PING6_BIN -I "$dev" -c 3 -i 0.1 -W 1 2400:3200::1 2>/dev/null)"
      else
        out="$($PING_BIN -6 -I "$dev" -c 3 -i 0.1 -W 1 2400:3200::1 2>/dev/null)"
      fi
    fi
  fi
  med="$(printf '%s\n' "$out" | sed -n 's/.*time=\([0-9.]*\).*/\1/p' | sort -n | awk '{a[NR]=$1} END{if(NR==0)print -1; else printf "%d", a[int((NR+1)/2)]+0.5}')"
  case "$med" in ''|*[!0-9-]*) echo -1 ;; *) echo "$med" ;; esac
}

safe_set_htb() {
  local dev="$1" cap="$2" rc=1
  if ! acquire_lock 5; then
    return 1
  fi
  if is_pinned "$dev"; then
    release_lock
    return 1
  fi
  if apply_htb_fq "$dev" "$cap" "adaptive"; then
    htb_flag_set "$dev" 1
    rc=0
  fi
  release_lock
  return $rc
}

safe_restore_dev() {
  local dev="$1"
  if ! acquire_lock 5; then
    return 1
  fi
  if is_pinned "$dev"; then
    release_lock
    return 1
  fi
  restore_iface "$dev"
  htb_flag_set "$dev" 0
  release_lock
  return 0
}

prev_dev=""
prev_wlan_bssid=""
prev_tx=0
prev_ts=0
cur_cap=""
base_rtt=-1
low_idle_s=0
high_hit=0
cong_hit=0
expand_streak=0
noisy_hit=0
flat_worsened=0
sleep_streak=0
last_change=0
tighten_tries=0
rtt_before_tighten=-1
verify_pending=0
verify_cap=0
verify_rtt_before=-1
verify_tx=0
verify_ov_before=0
cooldown_until=0
state_note="idle"

while true; do
  # 零 fork 内联读取模块开关，消除每轮 $(get_mode)/$(get_adaptive) subshell
  [ -f "$MODDIR/disable" ] || [ -f "$MODDIR/remove" ] && cleanup "disabled"
  _m="auto"
  [ -r "$RUN/mode" ] && read -r _m < "$RUN/mode" 2>/dev/null
  [ "$_m" = "observe" ] && cleanup "observe"
  _a="off"
  [ -r "$RUN/adaptive" ] && read -r _a < "$RUN/adaptive" 2>/dev/null
  [ "$_a" != "on" ] && cleanup "manual_off"

  # 前置读取当前主接口缓存（0 次 dumpsys / 0 fork）
  dev=""
  target="223.5.5.5"
  w_up=0; [ -r "$RUN/wlan_up" ] && read -r w_up < "$RUN/wlan_up" 2>/dev/null
  if [ "$w_up" = "1" ] && [ -d /sys/class/net/wlan0 ]; then
    dev="wlan0"
    gw=""; [ -r "$RUN/wlan_gw" ] && read -r gw < "$RUN/wlan_gw" 2>/dev/null
    [ -n "$gw" ] && target="$gw"
  elif [ -r "$RUN/active_cell" ]; then
    read -r dev < "$RUN/active_cell" 2>/dev/null
    [ -n "$dev" ] && [ ! -d "/sys/class/net/$dev" ] && dev=""
  fi

  # 若刚从旧的非 pinned 接口切换走且留有自适应 HTB，先安全释放不留悬挂态
  if [ -n "$prev_dev" ] && [ "$prev_dev" != "$dev" ] && ! is_pinned "$prev_dev" && htb_flag_get "$prev_dev"; then
    safe_restore_dev "$prev_dev" && log_ev "ADAPT $prev_dev 已切换离开，自动释放回原生"
    cur_cap=""
  fi

  # 门控 1：无可用主接口 -> 无需调用 dumpsys power，静默等待
  if [ -z "$dev" ]; then
    prev_dev=""
    prev_wlan_bssid=""
    cur_cap=""
    base_rtt=-1
    low_idle_s=0
    high_hit=0
    cong_hit=0
    expand_streak=0
    noisy_hit=0
    flat_worsened=0
    tighten_tries=0
    rtt_before_tighten=-1
    verify_pending=0
    sleep_streak=0
    write_adapt_state "none" 0 0 -1 idle 0
    sleep 15
    continue
  fi

  # 门控 2：活跃接口已锁定档案/档位 -> 直接跳过 screen_on()（0 次 dumpsys power）并休眠 30s
  if is_pinned "$dev"; then
    cur_cap=""
    prev_dev="$dev"
    prev_wlan_bssid=""
    base_rtt=-1
    low_idle_s=0
    high_hit=0
    cong_hit=0
    expand_streak=0
    noisy_hit=0
    flat_worsened=0
    tighten_tries=0
    rtt_before_tighten=-1
    verify_pending=0
    sleep_streak=0
    write_adapt_state "$dev" 0 0 -1 pinned 0
    sleep 30
    continue
  fi

  # 门控 3：未锁定接口检查亮屏/热点 -> 息屏无热点时释放非锁定 HTB 并 30s->60s->120s 退避
  if ! screen_on && ! hotspot_up; then
    if htb_flag_get "$dev" && ! is_pinned "$dev"; then
      safe_restore_dev "$dev" && log_ev "ADAPT $dev 息屏无热点，已释放回原生"
    fi
    write_adapt_state "$dev" 0 0 "$base_rtt" sleep 0
    prev_dev=""
    prev_wlan_bssid=""
    cur_cap=""
    base_rtt=-1
    low_idle_s=0
    high_hit=0
    cong_hit=0
    expand_streak=0
    noisy_hit=0
    flat_worsened=0
    tighten_tries=0
    rtt_before_tighten=-1
    verify_pending=0
    sleep_streak=$(( sleep_streak + 1 ))
    if [ "$sleep_streak" -eq 1 ]; then
      sleep 30
    elif [ "$sleep_streak" -eq 2 ]; then
      sleep 60
    else
      sleep 120
    fi
    continue
  fi
  sleep_streak=0

  # 监听 wlan_meta 变化：同 SSID BSSID 漫游时重置基线 RTT，避免 AP 切换污染基线
  if [ "$dev" = "wlan0" ] && [ -r "$RUN/wlan_meta" ]; then
    cur_meta=""
    IFS= read -r cur_meta < "$RUN/wlan_meta" 2>/dev/null
    cur_bssid="${cur_meta%%|*}"
    if [ -n "$cur_bssid" ]; then
      if [ -n "$prev_wlan_bssid" ] && [ "$cur_bssid" != "$prev_wlan_bssid" ]; then
        base_rtt=-1
        noisy_hit=0
        flat_worsened=0
        cong_hit=0
        expand_streak=0
        tighten_tries=0
        rtt_before_tighten=-1
        verify_pending=0
      fi
      prev_wlan_bssid="$cur_bssid"
    fi
  elif [ "$dev" != "wlan0" ]; then
    prev_wlan_bssid=""
  fi

  _read_uptime_s
  now="$NOW_S"
  _read_tx_bytes "$dev"
  tx="$TX_BYTES"

  if [ "$dev" != "$prev_dev" ]; then
    prev_dev="$dev"
    prev_tx="$tx"
    prev_ts="$now"
    cur_cap=""
    base_rtt=-1
    low_idle_s=0
    high_hit=0
    cong_hit=0
    expand_streak=0
    noisy_hit=0
    flat_worsened=0
    tighten_tries=0
    rtt_before_tighten=-1
    verify_pending=0
    cooldown_until=0
    state_note="init"
    write_adapt_state "$dev" 0 0 -1 init 0
    sleep 4
    continue
  fi

  dt=$(( now - prev_ts ))
  [ "$dt" -le 0 ] && dt=1
  db=$(( tx - prev_tx ))
  [ "$db" -lt 0 ] && db=0
  tx_kbps=$(( db * 8 / dt / 1000 ))
  mbps=$(( tx_kbps / 1000 ))
  prev_tx="$tx"
  prev_ts="$now"

  # 冷却期内不发 ping、不介入
  if [ "$now" -lt "$cooldown_until" ]; then
    cd_rem=$(( cooldown_until - now ))
    write_adapt_state "$dev" "$mbps" 0 "$base_rtt" cooldown "$cd_rem"
    sleep 10
    continue
  fi

  # 空闲 (< 3000 kbps)：零 ping、零 tc class show 调用；连续空闲满阈值释放 HTB；无 HTB 满 60s 渐进退避 10->15->20s
  if [ "$tx_kbps" -lt 3000 ]; then
    high_hit=0
    cong_hit=0
    low_idle_s=$(( low_idle_s + dt ))
    idle_rel=45
    [ "$flat_worsened" = "1" ] && idle_rel=20
    if htb_flag_get "$dev" && [ "$low_idle_s" -ge "$idle_rel" ]; then
      safe_restore_dev "$dev" && log_ev "ADAPT $dev 空闲 ${low_idle_s}s，自动释放回原生 mq 0:"
      cur_cap=""
      base_rtt=-1
      flat_worsened=0
      expand_streak=0
    fi
    # 仅在持续空闲 >= 15s 后才清空收紧状态与基线，保护短暂上传间隙的审计闭环
    if [ "$low_idle_s" -ge 15 ]; then
      tighten_tries=0
      rtt_before_tighten=-1
      verify_pending=0
      noisy_hit=0
      expand_streak=0
      base_rtt=-1
    fi
    state_note="idle"
    write_adapt_state "$dev" "$mbps" "${cur_cap:-0}" "$base_rtt" "$state_note" 0
    if [ -z "$cur_cap" ] && ! htb_flag_get "$dev"; then
      if [ "$low_idle_s" -ge 120 ]; then
        sleep 20
      elif [ "$low_idle_s" -ge 60 ]; then
        sleep 15
      else
        sleep 10
      fi
    else
      sleep 10
    fi
    continue
  fi

  # 真正上传 (>= 3000 kbps)：立即退出退避，执行 3 样本中位数 RTT 采样
  low_idle_s=0
  cur_cap=""
  htb_flag_get "$dev" && cur_cap="$(cur_htb_rate "$dev")"
  rtt="$(probe_median_rtt "$dev" "$target")"
  if [ "$rtt" -lt 0 ]; then
    sleep 3
    continue
  fi

  # 慢上浮 + 快下探基线（避免基站 15ms->35ms 切换死锁）
  if [ "$base_rtt" -lt 0 ] || [ "$rtt" -lt "$base_rtt" ]; then
    base_rtt="$rtt"
  elif [ "$rtt" -gt "$base_rtt" ] && [ -z "$cur_cap" ]; then
    # 未限速状态下若基线持续低于实时 RTT，缓慢上浮 1ms/轮，最多跟随路由自然变化
    base_rtt=$(( base_rtt + 1 ))
  fi

  # 零额外 ping 审计：借用上一轮 tighten 后的自然 RTT 采样验证是否真正降低延迟
  if [ "$verify_pending" = "1" ] && [ -n "$cur_cap" ]; then
    _st="$(tc_qdisc_stats "$dev")"
    read -r _vb _vp _vd _vo <<EOF
$_st
EOF
    _rd=$(( verify_rtt_before - rtt ))
    _od=$(( ${_vo:-0} - verify_ov_before ))
    [ "$_od" -lt 0 ] && _od=0
    if [ "$_rd" -ge 10 ] || [ "$rtt" -le $(( base_rtt + 12 )) ]; then
      flat_worsened=0
      audit_bump ok
      log_audit "AUDIT_OK $dev cap=${verify_cap}M RTT ${verify_rtt_before}->${rtt}ms (delta=${_rd}ms) tx=${verify_tx}->${mbps}M ov+${_od} drop=${_vd:-0}"
      log_ev "AUDIT_OK $dev ${verify_cap}M 生效: RTT ${verify_rtt_before}->${rtt}ms (ov+${_od} drop=${_vd:-0})"
    else
      [ "$_rd" -lt 0 ] && flat_worsened=1
      audit_bump flat
      log_audit "AUDIT_FLAT $dev cap=${verify_cap}M RTT ${verify_rtt_before}->${rtt}ms (delta=${_rd}ms) tx=${verify_tx}->${mbps}M ov+${_od} drop=${_vd:-0}"
    fi
    verify_pending=0
  fi

  # 恶劣空口保护（连续 2 次基线 > 120ms 才触发，防止首轮冷启动尖峰误退避）
  if [ "$base_rtt" -gt 120 ]; then
    noisy_hit=$(( noisy_hit + 1 ))
    if [ "$noisy_hit" -ge 2 ]; then
      if htb_flag_get "$dev"; then
        safe_restore_dev "$dev"
      fi
      cur_cap=""
      cooldown_until=$(( now + 300 ))
      state_note="noisy_backoff"
      noisy_hit=0
      cong_hit=0
      expand_streak=0
      flat_worsened=0
      verify_pending=0
      log_audit "AUDIT_NOISY $dev base_rtt=${base_rtt}ms 连续2次超限，回退原生并冷却 300s"
      log_ev "ADAPT $dev 基线延迟连续过高 (${base_rtt}ms)，回退原生并冷却 300s"
      write_adapt_state "$dev" "$mbps" 0 "$base_rtt" "$state_note" 300
      sleep 10
      continue
    fi
  else
    noisy_hit=0
  fi

  max_cap=150; min_cap=8
  [ "$dev" = "wlan0" ] && max_cap=500 && min_cap=5
  cd=$(( now - last_change ))

  # 拥塞判定：median RTT > base + 22ms（轻度 <=base+50 需连续 2 轮确认，重度 >base+50 1 轮速降）
  if [ "$rtt" -gt $(( base_rtt + 22 )) ]; then
    high_hit=0
    expand_streak=0
    cong_hit=$(( cong_hit + 1 ))
    cong_ready=0
    if [ "$rtt" -gt $(( base_rtt + 50 )) ] || [ "$cong_hit" -ge 2 ]; then
      cong_ready=1
    fi
    if [ "$cong_ready" = "1" ] && [ "$cd" -ge 10 ]; then
      # 止损回退：已连续收紧 2 次，RTT 仍未改善 >= max(10ms, 20%) -> 非本机队列瓶颈，撤回并冷却 300s
      if [ "$tighten_tries" -ge 2 ] && [ "$rtt_before_tighten" -gt 0 ]; then
        improve=$(( rtt_before_tighten - rtt ))
        min_imp=$(( rtt_before_tighten * 20 / 100 ))
        [ "$min_imp" -lt 10 ] && min_imp=10
        if [ "$improve" -lt "$min_imp" ]; then
          safe_restore_dev "$dev"
          cur_cap=""
          cooldown_until=$(( now + 300 ))
          state_note="abort_backoff"
          flat_worsened=0
          cong_hit=0
          expand_streak=0
          audit_bump revert
          log_audit "AUDIT_REVERT $dev 连续收紧2次无改善 RTT ${rtt_before_tighten}->${rtt}ms (imp=${improve}<${min_imp}ms) 已撤回原生并冷却 300s"
          log_ev "ADAPT $dev 止损回退：连续收紧 2 次 RTT 无明显改善 (${rtt_before_tighten}->${rtt}ms, 需>=${min_imp}ms)，冷却 300s"
          tighten_tries=0
          rtt_before_tighten=-1
          verify_pending=0
          write_adapt_state "$dev" "$mbps" 0 "$base_rtt" "$state_note" 300
          sleep 10
          continue
        fi
      fi

      target_cap=$(( mbps * 85 / 100 ))
      [ "$target_cap" -lt "$min_cap" ] && target_cap="$min_cap"
      [ "$target_cap" -gt "$max_cap" ] && target_cap="$max_cap"
      need=0
      if [ -z "$cur_cap" ]; then
        # 首次挂载 min_cap 防呆：若 target_cap >= mbps（被 min_cap 反向抬高）则跳过无效收紧
        [ "$target_cap" -lt "$mbps" ] && need=1
      else
        # 已限速态保护：未接近限速顶 (tx_kbps < cur_cap*600) 跳过盲压；单步降幅封顶 30%（不因 floor_cap 抬回而卡死），且满足 >=10% 与 >=3M 步长
        if [ "$tx_kbps" -ge $(( cur_cap * 600 )) ]; then
          floor_cap=$(( cur_cap * 70 / 100 ))
          [ "$floor_cap" -lt "$min_cap" ] && floor_cap="$min_cap"
          [ "$target_cap" -lt "$floor_cap" ] && target_cap="$floor_cap"
          if [ "$target_cap" -lt $(( cur_cap * 90 / 100 )) ] && [ $(( cur_cap - target_cap )) -ge 3 ]; then
            need=1
          fi
        fi
      fi
      if [ "$need" = "1" ]; then
        [ "$tighten_tries" -eq 0 ] && rtt_before_tighten="$rtt"
        if safe_set_htb "$dev" "$target_cap"; then
          _st0="$(tc_qdisc_stats "$dev")"
          read -r _b0 _p0 _d0 _o0 <<EOF
$_st0
EOF
          verify_pending=1
          verify_cap="$target_cap"
          verify_rtt_before="$rtt"
          verify_tx="$mbps"
          verify_ov_before="${_o0:-0}"
          last_change="$now"
          tighten_tries=$(( tighten_tries + 1 ))
          cong_hit=0
          expand_streak=0
          cur_cap="$target_cap"
          state_note="tighten"
          log_ev "ADAPT $dev 拥塞收紧 -> ${target_cap}M (tx=${mbps}M medRtt=${rtt}ms base=${base_rtt}ms try=${tighten_tries})"
        fi
      else
        state_note="active"
      fi
    else
      state_note="active"
    fi
  # 健康贴顶扩容：延迟健康 (rtt <= base + 12ms) 且千分位吞吐 >= 80% cap (tx_kbps >= cur_cap*800) 连续 2 次
  elif [ -n "$cur_cap" ] && [ "$rtt" -le $(( base_rtt + 12 )) ] && [ "$tx_kbps" -ge $(( cur_cap * 800 )) ]; then
    cong_hit=0
    tighten_tries=0
    rtt_before_tighten=-1
    flat_worsened=0
    high_hit=$(( high_hit + 1 ))
    if [ "$high_hit" -ge 2 ] && [ "$cd" -ge 10 ] && [ "$cur_cap" -lt "$max_cap" ]; then
      if [ "$expand_streak" -le 0 ]; then
        next_cap=$(( cur_cap * 115 / 100 ))
        min_step=3
      elif [ "$expand_streak" -eq 1 ]; then
        next_cap=$(( cur_cap * 125 / 100 ))
        min_step=5
      else
        next_cap=$(( cur_cap * 135 / 100 ))
        min_step=8
      fi
      [ $(( next_cap - cur_cap )) -lt "$min_step" ] && next_cap=$(( cur_cap + min_step ))
      [ "$next_cap" -gt "$max_cap" ] && next_cap="$max_cap"
      if safe_set_htb "$dev" "$next_cap"; then
        last_change="$now"
        high_hit=0
        expand_streak=$(( expand_streak + 1 ))
        cur_cap="$next_cap"
        state_note="expand"
        audit_bump expand
        log_audit "AUDIT_EXPAND $dev 扩容->${next_cap}M tx=${mbps}M medRtt=${rtt}ms base=${base_rtt}ms"
        log_ev "ADAPT $dev 健康扩容 -> ${next_cap}M (tx=${mbps}M medRtt=${rtt}ms base=${base_rtt}ms)"
      fi
    fi
  else
    high_hit=0
    cong_hit=0
    [ "$rtt" -gt $(( base_rtt + 12 )) ] && expand_streak=0
    state_note="active"
  fi

  write_adapt_state "$dev" "$mbps" "${cur_cap:-0}" "$base_rtt" "$state_note" 0
  sleep 3
done
