#!/system/bin/sh
# RMG QSpeed v0.2.0 — 加固版被动自适应实验控制器 (默认关闭)
# 修复审计全部 P0/P1 缺陷：
#   1. 共用 qspeed_lib.sh 的 LOCKD 原子锁 + apply_htb_fq/restore_iface（零重复、零竞态）；
#   2. 严格门控：仅在【亮屏 或 热点 swlan0 在线】时采样；息屏无热点自动释放未锁定 HTB 并休眠 30s（零 ping、零 tc fork）；
#   3. 严格保护 is_pinned：固定档案/档位下绝不改写速率；
#   4. 使用单调时钟 /proc/uptime（免疫 NTP 校时与休眠墙钟跳变）；
#   5. 3 样本中位数 RTT + 慢上浮 base_rtt（基站切换不死锁）+ 止损回退（压速 2 次无改善 -> 立即撤回原生并冷却 300s）；
#   6. 支持 IPv4 -> IPv6 (2400:3200::1) 探测回退。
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

# 单例自检
if [ -r "$RUN/adaptive.pid" ]; then
  read -r _old < "$RUN/adaptive.pid" 2>/dev/null
  case "$_old" in ''|*[!0-9]*) ;; *)
    if [ "$_old" != "$$" ] && [ -r "/proc/$_old/cmdline" ] && grep -q "adaptive.sh" "/proc/$_old/cmdline" 2>/dev/null; then
      exit 0
    fi
    ;;
  esac
fi
echo "$$" > "$RUN/adaptive.pid"

cleanup() {
  release_lock
  rm -f "$RUN/adaptive.pid" 2>/dev/null
  exit 0
}
trap cleanup INT TERM EXIT

screen_on() {
  local b=""
  [ -r /sys/class/backlight/panel/brightness ] && read -r b < /sys/class/backlight/panel/brightness 2>/dev/null
  [ -z "$b" ] && [ -r /sys/class/backlight/panel0-backlight/brightness ] && read -r b < /sys/class/backlight/panel0-backlight/brightness 2>/dev/null
  case "$b" in ''|0) return 1 ;; *) return 0 ;; esac
}

hotspot_up() {
  local st=""
  [ -r /sys/class/net/swlan0/operstate ] || return 1
  read -r st < /sys/class/net/swlan0/operstate 2>/dev/null
  [ "$st" = "up" ]
}

# 单次读 /proc/net/dev 取 tx_bytes（避免频繁 cat 多文件）
read_tx() {
  awk -v d="$1:" '$1==d{print $10; exit}' /proc/net/dev 2>/dev/null || echo 0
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

# 3 样本中位数 RTT（保留小数四舍五入，IPv4 失败回退 IPv6）
probe_median_rtt() {
  local dev="$1" target="$2" out="" med=""
  if [ "$dev" = "wlan0" ]; then
    out="$($PING_BIN -c 3 -i 0.1 -W 1 "$target" 2>/dev/null)"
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
  if apply_htb_fq "$dev" "$cap"; then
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
prev_tx=0
prev_ts=0
base_rtt=-1
low_idle_s=0
high_hit=0
last_change=0
tighten_tries=0
rtt_before_tighten=-1
cooldown_until=0
state_note="idle"

while true; do
  [ -f "$MODDIR/disable" ] || [ -f "$MODDIR/remove" ] && cleanup
  [ "$(get_mode)" = "observe" ] && cleanup
  [ "$(get_adaptive)" != "on" ] && cleanup

  # 门控 1：息屏且无热点 -> 彻底零采样休眠（未锁定则先释放 HTB）
  if ! screen_on && ! hotspot_up; then
    if [ -n "$prev_dev" ] && htb_flag_get "$prev_dev" && ! is_pinned "$prev_dev"; then
      safe_restore_dev "$prev_dev" && log_ev "ADAPT $prev_dev 息屏无热点，已释放回原生"
    fi
    printf '%s 0 0 %s sleep\n' "${prev_dev:-none}" "$base_rtt" > "$RUN/adaptive_state" 2>/dev/null
    prev_dev=""
    base_rtt=-1
    low_idle_s=0
    tighten_tries=0
    sleep 30
    continue
  fi

  # 从缓存读取当前主接口（0 次 dumpsys）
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

  if [ -z "$dev" ]; then
    prev_dev=""
    sleep 15
    continue
  fi

  # 门控 2：锁定档案期间不采样、绝不改写
  if is_pinned "$dev"; then
    printf '%s 0 0 -1 pinned\n' "$dev" > "$RUN/adaptive_state" 2>/dev/null
    prev_dev="$dev"
    sleep 10
    continue
  fi

  now=$(uptime_s)
  tx=$(read_tx "$dev")

  if [ "$dev" != "$prev_dev" ]; then
    prev_dev="$dev"
    prev_tx="$tx"
    prev_ts="$now"
    base_rtt=-1
    low_idle_s=0
    high_hit=0
    tighten_tries=0
    rtt_before_tighten=-1
    cooldown_until=0
    state_note="init"
    sleep 4
    continue
  fi

  dt=$(( now - prev_ts ))
  [ "$dt" -le 0 ] && dt=1
  db=$(( tx - prev_tx ))
  [ "$db" -lt 0 ] && db=0
  mbps=$(( db * 8 / dt / 1000000 ))
  prev_tx="$tx"
  prev_ts="$now"

  # 冷却期内不发 ping、不介入
  if [ "$now" -lt "$cooldown_until" ]; then
    printf '%s %s 0 %s cooldown\n' "$dev" "$mbps" "$base_rtt" > "$RUN/adaptive_state" 2>/dev/null
    sleep 10
    continue
  fi

  # 空闲 (< 3 Mbps)：零 ping、零 tc class show 调用；连续空闲 >= 45s 释放 HTB
  if [ "$mbps" -lt 3 ]; then
    high_hit=0
    tighten_tries=0
    rtt_before_tighten=-1
    low_idle_s=$(( low_idle_s + dt ))
    if htb_flag_get "$dev" && [ "$low_idle_s" -ge 45 ]; then
      safe_restore_dev "$dev" && log_ev "ADAPT $dev 空闲 ${low_idle_s}s，自动释放回原生 mq 0:"
      base_rtt=-1
    fi
    # 空闲满 15s 后缓步放宽 base_rtt 避免基站切换后卡死
    [ "$low_idle_s" -ge 15 ] && base_rtt=-1
    state_note="idle"
    printf '%s %s 0 %s %s\n' "$dev" "$mbps" "$base_rtt" "$state_note" > "$RUN/adaptive_state" 2>/dev/null
    sleep 6
    continue
  fi

  # 真正上传 (>= 3 Mbps)：执行 3 样本中位数 RTT 采样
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

  # 恶劣空口保护（基线 > 120ms，如 2.4GHz 严重拥堵）
  if [ "$base_rtt" -gt 120 ]; then
    if htb_flag_get "$dev"; then
      safe_restore_dev "$dev"
    fi
    cooldown_until=$(( now + 300 ))
    state_note="noisy_backoff"
    log_ev "ADAPT $dev 基线延迟过高 (${base_rtt}ms)，回退原生并冷却 300s"
    printf '%s %s 0 %s %s\n' "$dev" "$mbps" "$base_rtt" "$state_note" > "$RUN/adaptive_state" 2>/dev/null
    sleep 10
    continue
  fi

  max_cap=150; min_cap=8
  [ "$dev" = "wlan0" ] && max_cap=500 && min_cap=5
  cd=$(( now - last_change ))

  # 拥塞判定：median RTT > base + 22ms 且冷却 >= 10s
  if [ "$rtt" -gt $(( base_rtt + 22 )) ] && [ "$cd" -ge 10 ]; then
    high_hit=0
    # 止损回退：已连续收紧 2 次，RTT 仍未改善 >= max(10ms, 20%) -> 非本机队列瓶颈，撤回并冷却 300s
    if [ "$tighten_tries" -ge 2 ] && [ "$rtt_before_tighten" -gt 0 ]; then
      improve=$(( rtt_before_tighten - rtt ))
      if [ "$improve" -lt 10 ]; then
        safe_restore_dev "$dev"
        cooldown_until=$(( now + 300 ))
        state_note="abort_backoff"
        log_ev "ADAPT $dev 止损回退：连续收紧 2 次 RTT 无明显改善 (${rtt_before_tighten}->${rtt}ms)，冷却 300s"
        tighten_tries=0
        rtt_before_tighten=-1
        printf '%s %s 0 %s %s\n' "$dev" "$mbps" "$base_rtt" "$state_note" > "$RUN/adaptive_state" 2>/dev/null
        sleep 10
        continue
      fi
    fi

    target_cap=$(( mbps * 85 / 100 ))
    [ "$target_cap" -lt "$min_cap" ] && target_cap="$min_cap"
    [ "$target_cap" -gt "$max_cap" ] && target_cap="$max_cap"
    need=0
    if [ -z "$cur_cap" ]; then
      need=1
    elif [ "$target_cap" -lt $(( cur_cap * 90 / 100 )) ] && [ $(( cur_cap - target_cap )) -ge 3 ]; then
      need=1
    fi
    if [ "$need" = "1" ]; then
      [ "$tighten_tries" -eq 0 ] && rtt_before_tighten="$rtt"
      if safe_set_htb "$dev" "$target_cap"; then
        last_change="$now"
        tighten_tries=$(( tighten_tries + 1 ))
        cur_cap="$target_cap"
        state_note="tighten"
        log_ev "ADAPT $dev 拥塞收紧 -> ${target_cap}M (tx=${mbps}M medRtt=${rtt}ms base=${base_rtt}ms try=${tighten_tries})"
      fi
    fi
  # 健康贴顶扩容：延迟健康 (rtt <= base + 12ms) 且吞吐 >= 86% cap 连续 2 次
  elif [ -n "$cur_cap" ] && [ "$rtt" -le $(( base_rtt + 12 )) ] && [ "$mbps" -ge $(( cur_cap * 86 / 100 )) ]; then
    tighten_tries=0
    rtt_before_tighten=-1
    high_hit=$(( high_hit + 1 ))
    if [ "$high_hit" -ge 2 ] && [ "$cd" -ge 10 ] && [ "$cur_cap" -lt "$max_cap" ]; then
      next_cap=$(( cur_cap * 115 / 100 ))
      [ $(( next_cap - cur_cap )) -lt 3 ] && next_cap=$(( cur_cap + 3 ))
      [ "$next_cap" -gt "$max_cap" ] && next_cap="$max_cap"
      if safe_set_htb "$dev" "$next_cap"; then
        last_change="$now"
        high_hit=0
        cur_cap="$next_cap"
        state_note="expand"
        log_ev "ADAPT $dev 健康扩容 -> ${next_cap}M (tx=${mbps}M medRtt=${rtt}ms base=${base_rtt}ms)"
      fi
    fi
  else
    high_hit=0
    state_note="active"
  fi

  printf '%s %s %s %s %s\n' "$dev" "$mbps" "${cur_cap:-0}" "$base_rtt" "$state_note" > "$RUN/adaptive_state" 2>/dev/null
  sleep 3
done
