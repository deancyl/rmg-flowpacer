#!/system/bin/sh
# RMG QSpeed v0.1.1 — 0 轮询 mq+fq_codel / Wi-Fi 可选 HTB / 安全 TCP sysctl
# 不触碰 /system /vendor /product、clsact BPF、tun0、swlan0、IMS PDN、mangle/nat/ip rule。
unset ASH_STANDALONE
if [ -z "${_QSP_MKSH:-}" ] && [ -x /system/bin/sh ]; then
  export _QSP_MKSH=1
  exec /system/bin/sh "$0" "$@"
fi
case ":$PATH:" in
  *:/data/adb/ksu/bin:*) ;;
  *) [ -d /data/adb/ksu/bin ] && export PATH="$PATH:/data/adb/ksu/bin" ;;
esac

VER="v0.1.1"
MODDIR="${0%/*}/.."
case "$MODDIR" in
  */scripts/..) MODDIR="${MODDIR%/scripts/..}" ;;
esac
[ -f "$MODDIR/module.prop" ] || MODDIR="/data/adb/modules/rmg_qspeed"
RUN="$MODDIR/run"
LOGF="$RUN/events.log"
STATSF="$RUN/stats.log"
SYSCTL_BK="$RUN/sysctl.orig"
PROFILES="$RUN/wifi_profiles.conf"
LOCKD="$RUN/lock.d"
TC_BIN="/system/bin/tc"; [ -x "$TC_BIN" ] || TC_BIN="tc"
IP_BIN="/system/bin/ip"; [ -x "$IP_BIN" ] || IP_BIN="ip"
SYSCTL_BIN="/system/bin/sysctl"; [ -x "$SYSCTL_BIN" ] || SYSCTL_BIN="sysctl"
KSUD_BIN="/data/adb/ksud"

mkdir -p "$RUN" 2>/dev/null

log_ev() {
  local ts msg
  ts=$(date '+%m-%d %H:%M:%S' 2>/dev/null)
  msg="$*"
  printf '[%s] %s\n' "$ts" "$msg" >> "$LOGF" 2>/dev/null
  # 控制日志体积在 200 行内
  if [ "$(wc -l < "$LOGF" 2>/dev/null || echo 0)" -gt 240 ]; then
    tail -n 180 "$LOGF" > "$LOGF.tmp" 2>/dev/null && mv -f "$LOGF.tmp" "$LOGF" 2>/dev/null
  fi
}

log_stat() {
  local ts
  ts=$(date '+%m-%d %H:%M:%S' 2>/dev/null)
  printf '[%s] %s\n' "$ts" "$*" >> "$STATSF" 2>/dev/null
  if [ "$(wc -l < "$STATSF" 2>/dev/null || echo 0)" -gt 300 ]; then
    tail -n 220 "$STATSF" > "$STATSF.tmp" 2>/dev/null && mv -f "$STATSF.tmp" "$STATSF" 2>/dev/null
  fi
}

acquire_lock() {
  local tries=0 lp=""
  while ! mkdir "$LOCKD" 2>/dev/null; do
    if [ -r "$LOCKD/pid" ]; then
      read -r lp < "$LOCKD/pid" 2>/dev/null
      case "$lp" in ''|*[!0-9]*) rm -rf "$LOCKD" 2>/dev/null; continue ;; esac
      if [ ! -r "/proc/$lp/cmdline" ] || ! grep -q "qspeed.sh" "/proc/$lp/cmdline" 2>/dev/null; then
        rm -rf "$LOCKD" 2>/dev/null
        continue
      fi
    fi
    tries=$(( tries + 1 ))
    [ "$tries" -ge 30 ] && return 1
    sleep 0.2 2>/dev/null || sleep 1
  done
  echo "$$" > "$LOCKD/pid" 2>/dev/null
  trap 'rm -rf "$LOCKD" 2>/dev/null' EXIT INT TERM
  return 0
}

get_mode() {
  local m="auto"
  [ -r "$RUN/mode" ] && read -r m < "$RUN/mode" 2>/dev/null
  case "$m" in auto|observe) echo "$m" ;; *) echo "auto" ;; esac
}

get_wifi_mode() {
  local m="fqc"
  [ -r "$RUN/wifi_mode" ] && read -r m < "$RUN/wifi_mode" 2>/dev/null
  case "$m" in fqc|auto_htb|htb) echo "$m" ;; *) echo "fqc" ;; esac
}

get_wifi_rate() {
  local r="80"
  [ -r "$RUN/wifi_up_mbit" ] && read -r r < "$RUN/wifi_up_mbit" 2>/dev/null
  case "$r" in ''|*[!0-9]*) echo "80" ;; *) [ "$r" -lt 5 ] && r=5; [ "$r" -gt 1000 ] && r=1000; echo "$r" ;; esac
}

get_cur_ssid() {
  local s
  s="$(dumpsys wifi 2>/dev/null | sed -n 's/.*mWifiInfo SSID: "\([^"]*\)".*/\1/p' | head -n 1)"
  case "$s" in ''|'<unknown ssid>') ;; *) printf '%s\n' "$s" ;; esac
}

lookup_ssid_rate() {
  local ssid="$1" line r s
  [ -n "$ssid" ] && [ -r "$PROFILES" ] || return 1
  while IFS= read -r line; do
    r=${line%%	*}
    s=${line#*	}
    if [ "$s" = "$ssid" ]; then
      case "$r" in ''|*[!0-9]*) return 1 ;; esac
      [ "$r" -ge 5 ] && [ "$r" -le 1000 ] && { echo "$r"; return 0; }
    fi
  done < "$PROFILES"
  return 1
}

save_sysctl_orig() {
  [ -f "$SYSCTL_BK" ] && return 0
  {
    printf 'net.ipv4.tcp_slow_start_after_idle=%s\n' "$(cat /proc/sys/net/ipv4/tcp_slow_start_after_idle 2>/dev/null || echo 1)"
    printf 'net.ipv4.tcp_notsent_lowat=%s\n' "$(cat /proc/sys/net/ipv4/tcp_notsent_lowat 2>/dev/null || echo 4294967295)"
    printf 'net.ipv4.tcp_mtu_probing=%s\n' "$(cat /proc/sys/net/ipv4/tcp_mtu_probing 2>/dev/null || echo 0)"
  } > "$SYSCTL_BK" 2>/dev/null
  log_ev "已备份原始 TCP sysctl 至 run/sysctl.orig"
}

apply_sysctl() {
  save_sysctl_orig
  local changed=0 k v cur
  for kv in \
    "net.ipv4.tcp_slow_start_after_idle=0" \
    "net.ipv4.tcp_notsent_lowat=32768" \
    "net.ipv4.tcp_mtu_probing=1"
  do
    k="${kv%%=*}"; v="${kv#*=}"
    cur="$($SYSCTL_BIN -n "$k" 2>/dev/null)"
    if [ "$cur" != "$v" ]; then
      $SYSCTL_BIN -w "$k=$v" >/dev/null 2>&1 && changed=1
    fi
  done
  [ "$changed" = "1" ] && log_ev "已应用安全 TCP sysctl 三件套 (0 / 32768 / 1)"
}

restore_sysctl() {
  local line k v
  if [ -r "$SYSCTL_BK" ]; then
    while IFS= read -r line; do
      case "$line" in *=*)
        k="${line%%=*}"; v="${line#*=}"
        [ -n "$k" ] && [ -n "$v" ] && $SYSCTL_BIN -w "$k=$v" >/dev/null 2>&1
      ;; esac
    done < "$SYSCTL_BK"
    log_ev "已按备份还原原始 TCP sysctl"
  else
    $SYSCTL_BIN -w net.ipv4.tcp_slow_start_after_idle=1 >/dev/null 2>&1
    $SYSCTL_BIN -w net.ipv4.tcp_notsent_lowat=4294967295 >/dev/null 2>&1
    $SYSCTL_BIN -w net.ipv4.tcp_mtu_probing=0 >/dev/null 2>&1
    log_ev "无备份文件，已按默认值还原 TCP sysctl (1 / 4294967295 / 0)"
  fi
}

# 识别具备 INTERNET 能力且非 IMS 的蜂窝接口（不写死编号，避免重启后漂移）
detect_cell_ifaces() {
  dumpsys connectivity 2>/dev/null | awk '
    /NetworkAgentInfo\{/ {
      if (iface ~ /^rmnet_data[0-9]+$/ && is_cell && has_net && !has_ims) print iface
      iface=""; is_cell=0; has_net=0; has_ims=0
    }
    /InterfaceName: / {
      if (match($0, /InterfaceName: [a-zA-Z0-9_]+/)) iface=substr($0, RSTART+15, RLENGTH-15)
    }
    /Transports:/ && /CELLULAR/ { is_cell=1 }
    /Capabilities:/ && /INTERNET/ { has_net=1 }
    /Capabilities:/ && /IMS/ { has_ims=1 }
    END {
      if (iface ~ /^rmnet_data[0-9]+$/ && is_cell && has_net && !has_ims) print iface
    }
  ' | sort -u
}

iface_is_up() {
  local d="$1" st
  [ -d "/sys/class/net/$d/queues" ] || return 1
  st="$(cat "/sys/class/net/$d/operstate" 2>/dev/null)"
  case "$st" in down) return 1 ;; esac
  $IP_BIN -br link show "$d" 2>/dev/null | grep -qE 'UP|UNKNOWN'
}

qdisc_root_line() {
  $TC_BIN qdisc show dev "$1" 2>/dev/null | head -n 1
}

qdisc_drop_summary() {
  $TC_BIN -s qdisc show dev "$1" 2>/dev/null | awk '
    NR==1 { type=$2; next }
    NR==2 {
      bytes=""; pkt=""; drop="";
      for (i=1; i<=NF; i++) {
        if ($i=="Sent") { bytes=$(i+1); pkt=$(i+3) }
        if ($i=="(dropped") { drop=$(i+1); sub(/,/,"",drop) }
      }
      printf "type=%s sent=%s pkt=%s dropped=%s", type, bytes, pkt, drop
      exit
    }
  '
}

clsact_count() {
  $TC_BIN qdisc show dev "$1" 2>/dev/null | grep -c 'clsact'
}

apply_mq_fqc() {
  local d="$1" nq=0 i=1 ok=0 fqc_cnt=0 cls0=0 cls1=0 root0=""
  [ -d "/sys/class/net/$d/queues" ] || return 1
  nq=$(ls -d "/sys/class/net/$d/queues/tx-"* 2>/dev/null | wc -l)
  case "$nq" in ''|0|*[!0-9]*) return 1 ;; esac
  root0="$(qdisc_root_line "$d")"
  fqc_cnt=$($TC_BIN qdisc show dev "$d" 2>/dev/null | grep -c 'fq_codel')
  case "$root0" in
    *"mq 1: root"*)
      if [ "$fqc_cnt" -eq "$nq" ]; then
        return 0
      fi
      ;;
  esac
  cls0="$(clsact_count "$d")"
  log_stat "PRE $d $(qdisc_drop_summary "$d") clsact=$cls0"
  if ! $TC_BIN qdisc replace dev "$d" root handle 1: mq 2>/dev/null; then
    log_ev "ERROR $d root handle 1: mq 失败"
    return 1
  fi
  while [ "$i" -le "$nq" ]; do
    if $TC_BIN qdisc replace dev "$d" parent "1:$(printf '%x' "$i")" fq_codel target 5ms interval 100ms flows 1024 ecn 2>/dev/null; then
      ok=$(( ok + 1 ))
    fi
    i=$(( i + 1 ))
  done
  cls1="$(clsact_count "$d")"
  log_ev "已挂载 $d: mq 1: + fq_codel ($ok/$nq), clsact $cls0->$cls1"
  return 0
}

apply_wlan_htb() {
  local d="wlan0" rate="$1" cur_r="" root0=""
  root0="$(qdisc_root_line "$d")"
  case "$root0" in
    *"htb 1: root"*)
      cur_r="$($TC_BIN class show dev "$d" 2>/dev/null | sed -n 's/.*rate \([0-9]*\)Mbit.*/\1/p' | head -n 1)"
      [ "$cur_r" = "$rate" ] && return 0
      ;;
  esac
  log_stat "PRE $d $(qdisc_drop_summary "$d") mode=htb:${rate}mbit"
  $TC_BIN qdisc del dev "$d" root 2>/dev/null
  if $TC_BIN qdisc replace dev "$d" root handle 1: htb default 10 2>/dev/null \
    && $TC_BIN class add dev "$d" parent 1: classid 1:10 htb rate "${rate}mbit" ceil "${rate}mbit" 2>/dev/null \
    && $TC_BIN qdisc add dev "$d" parent 1:10 fq_codel target 5ms interval 100ms ecn 2>/dev/null; then
    log_ev "已应用 $d HTB 限速 ${rate}Mbit + fq_codel"
    return 0
  fi
  log_ev "ERROR $d HTB ${rate}Mbit 失败，回退 mq+fq_codel"
  $TC_BIN qdisc del dev "$d" root 2>/dev/null
  apply_mq_fqc "$d"
  return 1
}

restore_iface() {
  local d="$1" cls0=0 cls1=0 root0=""
  [ -d "/sys/class/net/$d/queues" ] || return 0
  root0="$(qdisc_root_line "$d")"
  [ -z "$root0" ] && return 0
  case "$root0" in *"mq 0: root"*|*"noqueue"*) return 0 ;; esac
  cls0="$(clsact_count "$d")"
  log_stat "RESTORE $d $(qdisc_drop_summary "$d") clsact=$cls0"
  $TC_BIN qdisc del dev "$d" root 2>/dev/null
  cls1="$(clsact_count "$d")"
  log_ev "已回滚 $d -> $(qdisc_root_line "$d"), clsact $cls0->$cls1"
}

restore_all_ifaces() {
  local d
  restore_iface "wlan0"
  for d in /sys/class/net/rmnet_data*; do
    [ -d "$d" ] || continue
    restore_iface "${d##*/}"
  done
}

update_desc() {
  [ -x "$KSUD_BIN" ] || return 0
  local m="$1" wdesc="$2" cdesc="$3" desc
  if [ "$m" = "observe" ]; then
    desc="RMG QSpeed ${VER} [只读观测]：已还原原生 pfifo_fast 与 sysctl，仅监听网络切换日志。"
  else
    desc="RMG QSpeed ${VER} [运行中]：Wi-Fi=${wdesc} | 蜂窝=${cdesc} | 0 轮询事件感知，保护 clsact 与 IMS。"
  fi
  KSU_MODULE=rmg_qspeed "$KSUD_BIN" module config set --temp override.description "$desc" >/dev/null 2>&1 || true
}

do_sync() {
  local m wm wr ssid sr cells d wdesc="idle" cdesc="none"
  [ -f "$MODDIR/disable" ] || [ -f "$MODDIR/remove" ] && return 0
  m="$(get_mode)"
  if [ "$m" = "observe" ]; then
    restore_all_ifaces
    restore_sysctl
    update_desc "observe" "" ""
    return 0
  fi

  apply_sysctl

  # Wi-Fi: 默认 mq+fq_codel；仅当用户选 htb 或命中 SSID 配置的 auto_htb 时才限速
  wm="$(get_wifi_mode)"
  wr="$(get_wifi_rate)"
  if [ -d /sys/class/net/wlan0 ]; then
    if iface_is_up wlan0; then
      ssid="$(get_cur_ssid)"
      sr=""
      [ -n "$ssid" ] && sr="$(lookup_ssid_rate "$ssid" 2>/dev/null || true)"
      if [ "$wm" = "htb" ]; then
        [ -n "$sr" ] && wr="$sr"
        apply_wlan_htb "$wr"
        wdesc="HTB-${wr}M"
      elif [ "$wm" = "auto_htb" ] && [ -n "$sr" ]; then
        apply_wlan_htb "$sr"
        wdesc="SSID-${sr}M"
      else
        apply_mq_fqc wlan0
        wdesc="fq_codel"
      fi
    else
      # wlan0 无连接时也保持原生或不动，避免无意义写操作
      wdesc="down"
    fi
  fi

  # 蜂窝: 仅处理 INTERNET 且非 IMS 的在线 rmnet_data*
  cells="$(detect_cell_ifaces)"
  if [ -n "$cells" ]; then
    cdesc=""
    for d in $cells; do
      if iface_is_up "$d"; then
        apply_mq_fqc "$d"
        [ -n "$cdesc" ] && cdesc="$cdesc,"
        cdesc="$cdesc$d"
      fi
    done
    [ -z "$cdesc" ] && cdesc="idle"
  fi
  update_desc "auto" "$wdesc" "$cdesc"
}

is_pid_match() {
  local pf="$1" pat="$2" p=""
  [ -r "$pf" ] || return 1
  read -r p < "$pf" 2>/dev/null
  case "$p" in ''|*[!0-9]*) return 1 ;; esac
  [ -r "/proc/$p/cmdline" ] || return 1
  grep -q "$pat" "/proc/$p/cmdline" 2>/dev/null || return 1
  echo "$p"
  return 0
}

stop_watcher() {
  local p
  for pair in "ipmon.pid:monitor" "watch.pid:watch_link.sh"; do
    p="$(is_pid_match "$RUN/${pair%%:*}" "${pair#*:}")"
    [ -n "$p" ] && kill "$p" 2>/dev/null
    rm -f "$RUN/${pair%%:*}" 2>/dev/null
  done
  # 兜底清场仅匹配本模块完整脚本路径
  pkill -f "rmg_qspeed/scripts/watch_link.sh" 2>/dev/null
  rm -f "$RUN/link.fifo" 2>/dev/null
}

start_watcher() {
  local p
  p="$(is_pid_match "$RUN/watch.pid" "watch_link.sh")"
  [ -n "$p" ] && return 0
  # 清理孤儿旧句柄后异步脱钩启动（不继承任何锁 fd）
  stop_watcher
  nohup /system/bin/sh "$MODDIR/scripts/watch_link.sh" </dev/null >/dev/null 2>&1 &
  sleep 0.3 2>/dev/null || sleep 1
  p="$(is_pid_match "$RUN/watch.pid" "watch_link.sh")"
  if [ -n "$p" ]; then
    log_ev "已启动 0 轮询网络感知监听 (watch PID $p)"
  fi
}

iface_json() {
  local d="$1" root fqc_cnt cls drop sum state qtype
  [ -d "/sys/class/net/$d" ] || return 0
  state="$(cat "/sys/class/net/$d/operstate" 2>/dev/null)"
  root="$(qdisc_root_line "$d")"
  qtype="$(echo "$root" | awk '{print $2":"$3}')"
  fqc_cnt="$($TC_BIN qdisc show dev "$d" 2>/dev/null | grep -c 'fq_codel')"
  cls="$(clsact_count "$d")"
  sum="$(qdisc_drop_summary "$d")"
  drop="$(echo "$sum" | sed -n 's/.*dropped=\([0-9]*\).*/\1/p')"
  [ -z "$drop" ] && drop=0
  printf '{"dev":"%s","state":"%s","qdisc":"%s","fqc":%s,"clsact":%s,"dropped":%s}' \
    "$d" "$state" "$qtype" "$fqc_cnt" "$cls" "$drop"
}

json_esc() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

do_status() {
  local m wm wr wp ipm ssid sr cells wj cj="" d first=1 s1 s2 s3 profs=""
  m="$(get_mode)"
  wm="$(get_wifi_mode)"
  wr="$(get_wifi_rate)"
  wp="$(is_pid_match "$RUN/watch.pid" "watch_link.sh")"; [ -z "$wp" ] && wp=0
  ipm="$(is_pid_match "$RUN/ipmon.pid" "monitor")"; [ -z "$ipm" ] && ipm=0
  ssid="$(get_cur_ssid)"
  sr=""; [ -n "$ssid" ] && sr="$(lookup_ssid_rate "$ssid" 2>/dev/null || true)"
  s1="$(cat /proc/sys/net/ipv4/tcp_slow_start_after_idle 2>/dev/null || echo -1)"
  s2="$(cat /proc/sys/net/ipv4/tcp_notsent_lowat 2>/dev/null || echo -1)"
  s3="$(cat /proc/sys/net/ipv4/tcp_mtu_probing 2>/dev/null || echo -1)"
  wj="$(iface_json wlan0)"
  [ -z "$wj" ] && wj="null"
  cells="$(detect_cell_ifaces)"
  for d in $cells; do
    [ "$first" = "0" ] && cj="$cj,"
    cj="$cj$(iface_json "$d")"
    first=0
  done
  if [ "$first" = "1" ] && [ -d /sys/class/net/rmnet_data0 ]; then
    cj="$(iface_json rmnet_data0)"
  fi
  if [ -r "$PROFILES" ]; then
    profs="$(awk -F'\t' 'NF>=2{gsub(/\\/,"\\\\",$2); gsub(/"/,"\\\"",$2); printf "%s{\"rate\":%s,\"ssid\":\"%s\"}",(n++?",":""),$1,$2}' "$PROFILES")"
  fi
  printf '{"ver":"%s","mode":"%s","wifi_mode":"%s","wifi_rate":%s,"watch_pid":%s,"ipmon_pid":%s,"ssid":"%s","ssid_rate":"%s","sysctl":{"ssai":%s,"lowat":%s,"mtup":%s},"wlan0":%s,"cell":[%s],"profiles":[%s]}\n' \
    "$VER" "$m" "$wm" "$wr" "$wp" "$ipm" "$(json_esc "$ssid")" "$sr" "$s1" "$s2" "$s3" "$wj" "$cj" "$profs"
}

do_report() {
  local m wm wr wp cells d ssid sr
  m="$(get_mode)"; wm="$(get_wifi_mode)"; wr="$(get_wifi_rate)"
  wp="$(is_pid_match "$RUN/watch.pid" "watch_link.sh")"
  ssid="$(get_cur_ssid)"; sr=""; [ -n "$ssid" ] && sr="$(lookup_ssid_rate "$ssid" 2>/dev/null || true)"
  echo "[1] 运行与监听:"
  echo "  * 版本: $VER | 模式: $m | Wi-Fi 策略: $wm (${wr}Mbps)"
  echo "  * 当前 SSID: ${ssid:-无}${sr:+ (已保存限速 ${sr}Mbps)}"
  echo "  * netlink 感知 (watch_link.sh): $([ -n "$wp" ] && echo "运行中 (PID $wp)" || echo '未运行')"
  echo ""
  echo "[2] 队列与保护状态:"
  [ -d /sys/class/net/wlan0 ] && echo "  * wlan0: $(qdisc_drop_summary wlan0) | fqc=$($TC_BIN qdisc show dev wlan0 2>/dev/null | grep -c fq_codel) | clsact=$(clsact_count wlan0)"
  cells="$(detect_cell_ifaces)"
  [ -z "$cells" ] && [ -d /sys/class/net/rmnet_data0 ] && cells="rmnet_data0(standby)"
  for d in $cells; do
    d="${d%(standby)}"
    echo "  * $d: $(qdisc_drop_summary "$d") | fqc=$($TC_BIN qdisc show dev "$d" 2>/dev/null | grep -c fq_codel) | clsact=$(clsact_count "$d")"
  done
  echo ""
  echo "[3] TCP sysctl 三件套:"
  echo "  * slow_start_after_idle=$(cat /proc/sys/net/ipv4/tcp_slow_start_after_idle 2>/dev/null) | notsent_lowat=$(cat /proc/sys/net/ipv4/tcp_notsent_lowat 2>/dev/null) | mtu_probing=$(cat /proc/sys/net/ipv4/tcp_mtu_probing 2>/dev/null)"
}

case "$1" in
  start)
    acquire_lock || exit 0
    do_sync
    rm -rf "$LOCKD" 2>/dev/null
    start_watcher
    ;;
  sync)
    acquire_lock || exit 0
    do_sync
    ;;
  stop|restore)
    stop_watcher
    acquire_lock || exit 0
    restore_all_ifaces
    restore_sysctl
    update_desc "observe" "" ""
    log_ev "已执行完整回滚 (原生 mq 0: / pfifo_fast + sysctl)"
    ;;
  stop_watcher)
    stop_watcher
    ;;
  restart)
    stop_watcher
    acquire_lock || exit 0
    do_sync
    rm -rf "$LOCKD" 2>/dev/null
    start_watcher
    ;;
  status)
    do_status
    ;;
  report)
    do_report
    ;;
  logs)
    echo "=== 事件日志 (最新 20 条) ==="
    [ -s "$LOGF" ] && tail -n 20 "$LOGF" || echo "(暂无)"
    echo ""
    echo "=== 丢包观测记录 (最新 15 条) ==="
    [ -s "$STATSF" ] && tail -n 15 "$STATSF" || echo "(暂无)"
    ;;
  set_mode)
    case "$2" in
      auto|observe)
        echo "$2" > "$RUN/mode"
        log_ev "模式切换 -> $2"
        acquire_lock || exit 0
        do_sync
        ;;
      *) echo "invalid mode"; exit 1 ;;
    esac
    ;;
  set_wifi_mode)
    case "$2" in
      fqc|auto_htb|htb)
        echo "$2" > "$RUN/wifi_mode"
        log_ev "Wi-Fi 策略切换 -> $2"
        acquire_lock || exit 0
        do_sync
        ;;
      *) echo "invalid wifi_mode"; exit 1 ;;
    esac
    ;;
  set_wifi_rate)
    case "$2" in ''|*[!0-9]*) echo "invalid rate"; exit 1 ;; esac
    r="$2"; [ "$r" -lt 5 ] && r=5; [ "$r" -gt 1000 ] && r=1000
    echo "$r" > "$RUN/wifi_up_mbit"
    log_ev "Wi-Fi 默认 HTB 限速 -> ${r}Mbit"
    acquire_lock || exit 0
    do_sync
    ;;
  save_ssid_profile)
    case "$2" in ''|*[!0-9]*) echo "invalid rate"; exit 1 ;; esac
    ssid="$(get_cur_ssid)"
    [ -z "$ssid" ] && { echo "no_ssid"; exit 1; }
    r="$2"; [ "$r" -lt 5 ] && r=5; [ "$r" -gt 1000 ] && r=1000
    touch "$PROFILES"
    SSID="$ssid" awk -F'\t' '$2 != ENVIRON["SSID"]' "$PROFILES" > "$PROFILES.tmp" 2>/dev/null
    printf '%s\t%s\n' "$r" "$ssid" >> "$PROFILES.tmp"
    mv -f "$PROFILES.tmp" "$PROFILES"
    log_ev "已保存 Wi-Fi 配置: $ssid -> ${r}Mbit"
    acquire_lock || exit 0
    do_sync
    ;;
  del_ssid_profile)
    ssid="$(get_cur_ssid)"
    [ -z "$ssid" ] && { echo "no_ssid"; exit 1; }
    if [ -r "$PROFILES" ]; then
      SSID="$ssid" awk -F'\t' '$2 != ENVIRON["SSID"]' "$PROFILES" > "$PROFILES.tmp" 2>/dev/null
      mv -f "$PROFILES.tmp" "$PROFILES"
    fi
    log_ev "已删除 Wi-Fi 配置: $ssid"
    acquire_lock || exit 0
    do_sync
    ;;
  *)
    echo "usage: qspeed.sh {start|stop|restore|restart|sync|status|report|logs|set_mode|set_wifi_mode|set_wifi_rate|save_ssid_profile|del_ssid_profile}"
    exit 1
    ;;
esac
exit 0
