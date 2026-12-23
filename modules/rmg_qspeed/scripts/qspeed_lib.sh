# RMG QSpeed shared library (sourced by qspeed.sh & adaptive.sh)
# 纪律：不盲信 $0 解析 MODDIR；结尾用 return 保护，绝不裸 exit 误杀宿主 shell。

_qsp_detect_moddir() {
  local cand=""
  if [ -n "${MODDIR:-}" ] && [ -f "$MODDIR/module.prop" ] && [ -f "$MODDIR/scripts/qspeed_lib.sh" ]; then
    return 0
  fi
  case "$0" in
    */scripts/*)
      cand="${0%/*}/.."
      if [ -f "$cand/module.prop" ] && [ -f "$cand/scripts/qspeed_lib.sh" ]; then
        MODDIR="$cand"
        return 0
      fi
      ;;
  esac
  MODDIR="/data/adb/modules/rmg_qspeed"
}
_qsp_detect_moddir

RUN="$MODDIR/run"
LOGF="$RUN/events.log"
AUDITF="$RUN/audit.log"
AUDIT_STATS="$RUN/audit_stats"
PROFILES="$RUN/wifi_profiles.conf"
LOCKD="$RUN/lock.d"
TC_BIN="/system/bin/tc"; [ -x "$TC_BIN" ] || TC_BIN="tc"
IP_BIN="/system/bin/ip"; [ -x "$IP_BIN" ] || IP_BIN="ip"
KSUD_BIN="/data/adb/ksud"

umask 0022
mkdir -p "$RUN" 2>/dev/null

log_ev() {
  local ts
  ts=$(date '+%m-%d %H:%M:%S' 2>/dev/null)
  printf '[%s] %s\n' "$ts" "$*" >> "$LOGF" 2>/dev/null
  if [ "$(wc -l < "$LOGF" 2>/dev/null || echo 0)" -gt 240 ]; then
    tail -n 180 "$LOGF" > "$LOGF.tmp" 2>/dev/null && mv -f "$LOGF.tmp" "$LOGF" 2>/dev/null
  fi
}

# 零功耗事件驱动审计日志：仅在已有状态跃迁/会话结束/rtt对比点记录，绝不主动轮询
log_audit() {
  local ts
  ts=$(date '+%m-%d %H:%M:%S' 2>/dev/null)
  printf '[%s] %s\n' "$ts" "$*" >> "$AUDITF" 2>/dev/null
  if [ "$(wc -l < "$AUDITF" 2>/dev/null || echo 0)" -gt 180 ]; then
    tail -n 120 "$AUDITF" > "$AUDITF.tmp" 2>/dev/null && mv -f "$AUDITF.tmp" "$AUDITF" 2>/dev/null
  fi
}

# 单次读取 tc -s qdisc 顶层统计：输出 "bytes pkts dropped overlimits"
tc_qdisc_stats() {
  $TC_BIN -s qdisc show dev "$1" 2>/dev/null | awk '
    NR==2 {
      b=0; p=0; d=0; o=0;
      for (i=1; i<=NF; i++) {
        if ($i=="Sent" && i+1<=NF) b=$(i+1);
        else if ($i=="bytes" && i+1<=NF) p=$(i+1);
        else if ($i=="(dropped" && i+1<=NF) { d=$(i+1); sub(/,/,"",d); }
        else if ($i=="overlimits" && i+1<=NF) { o=$(i+1); sub(/[^0-9].*/,"",o); }
      }
      print b+0, p+0, d+0, o+0; found=1; exit
    }
    END { if (!found) print "0 0 0 0" }'
}

# 累计审计计数：ok flat revert expand sessions
audit_read_stats() {
  A_OK=0; A_FLAT=0; A_REV=0; A_EXP=0; A_SESS=0
  if [ -r "$AUDIT_STATS" ]; then
    read -r A_OK A_FLAT A_REV A_EXP A_SESS < "$AUDIT_STATS" 2>/dev/null
  fi
  case "$A_OK" in ''|*[!0-9]*) A_OK=0 ;; esac
  case "$A_FLAT" in ''|*[!0-9]*) A_FLAT=0 ;; esac
  case "$A_REV" in ''|*[!0-9]*) A_REV=0 ;; esac
  case "$A_EXP" in ''|*[!0-9]*) A_EXP=0 ;; esac
  case "$A_SESS" in ''|*[!0-9]*) A_SESS=0 ;; esac
}

audit_bump() {
  local k="$1"
  audit_read_stats
  case "$k" in
    ok) A_OK=$(( A_OK + 1 )) ;;
    flat) A_FLAT=$(( A_FLAT + 1 )) ;;
    revert) A_REV=$(( A_REV + 1 )) ;;
    expand) A_EXP=$(( A_EXP + 1 )) ;;
    sessions) A_SESS=$(( A_SESS + 1 )) ;;
  esac
  printf '%s %s %s %s %s\n' "$A_OK" "$A_FLAT" "$A_REV" "$A_EXP" "$A_SESS" > "$AUDIT_STATS" 2>/dev/null
}

# 单调时钟秒（源自 /proc/uptime，不受 NTP 校时或墙钟跳变影响）
uptime_cs() {
  awk '{printf "%d", $1 * 100}' /proc/uptime 2>/dev/null || echo 0
}

uptime_s() {
  awk '{printf "%d", $1}' /proc/uptime 2>/dev/null || echo 0
}

# 共享原子锁：qspeed.sh 与 adaptive.sh 共用，杜绝 tc 并发竞态
_LOCK_HELD=0
acquire_lock() {
  local max_tries="${1:-30}" tries=0 lp=""
  while ! mkdir "$LOCKD" 2>/dev/null; do
    if [ -r "$LOCKD/pid" ]; then
      read -r lp < "$LOCKD/pid" 2>/dev/null
      case "$lp" in ''|*[!0-9]*) rm -rf "$LOCKD" 2>/dev/null; continue ;; esac
      if [ ! -r "/proc/$lp/cmdline" ] || ! grep -qE "qspeed\.sh|adaptive\.sh" "/proc/$lp/cmdline" 2>/dev/null; then
        rm -rf "$LOCKD" 2>/dev/null
        continue
      fi
    fi
    tries=$(( tries + 1 ))
    [ "$tries" -ge "$max_tries" ] && return 1
    sleep 0.2 2>/dev/null || sleep 1
  done
  echo "$$" > "$LOCKD/pid" 2>/dev/null
  _LOCK_HELD=1
  return 0
}

release_lock() {
  if [ "$_LOCK_HELD" = "1" ]; then
    local lp=""
    [ -r "$LOCKD/pid" ] && read -r lp < "$LOCKD/pid" 2>/dev/null
    if [ -z "$lp" ] || [ "$lp" = "$$" ]; then
      rm -rf "$LOCKD" 2>/dev/null
    fi
    _LOCK_HELD=0
  fi
}

get_mode() {
  local m="auto"
  [ -r "$RUN/mode" ] && read -r m < "$RUN/mode" 2>/dev/null
  case "$m" in auto|observe) echo "$m" ;; *) echo "auto" ;; esac
}

# 路线 B 自适应默认关闭（实验开关），仅用户显式开启后运行
get_adaptive() {
  local a="off"
  [ -r "$RUN/adaptive" ] && read -r a < "$RUN/adaptive" 2>/dev/null
  case "$a" in on|off) echo "$a" ;; *) echo "off" ;; esac
}

get_cell_rate() {
  local r="off"
  [ -r "$RUN/cell_rate" ] && read -r r < "$RUN/cell_rate" 2>/dev/null
  case "$r" in
    off|'') echo "off" ;;
    *[!0-9]*) echo "off" ;;
    *) [ "$r" -lt 5 ] && r=5; [ "$r" -gt 300 ] && r=300; echo "$r" ;;
  esac
}

is_pinned() {
  local dev="$1" v=""
  if [ "$dev" = "wlan0" ]; then
    [ -r "$RUN/wlan_pinned" ] && read -r v < "$RUN/wlan_pinned" 2>/dev/null
  else
    [ -r "$RUN/cell_pinned" ] && read -r v < "$RUN/cell_pinned" 2>/dev/null
  fi
  [ "$v" = "1" ]
}

qdisc_root_line() {
  $TC_BIN qdisc show dev "$1" 2>/dev/null | head -n 1
}

cur_htb_rate() {
  $TC_BIN class show dev "$1" 2>/dev/null | sed -n 's/.*rate \([0-9]*\)Mbit.*/\1/p' | head -n 1
}

clsact_count() {
  $TC_BIN qdisc show dev "$1" 2>/dev/null | grep -c 'clsact'
}

# 统一 HTB+FQ 参数计算：按速率区间选择 r2q 与 burst，避免 quantum 越界
htb_params_for_rate() {
  local rate="$1"
  if [ "$rate" -le 30 ]; then
    HTB_R2Q=10
    HTB_BURST="16k"
  elif [ "$rate" -le 120 ]; then
    HTB_R2Q=30
    HTB_BURST="32k"
  else
    HTB_R2Q=100
    HTB_BURST="64k"
  fi
}

apply_htb_fq() {
  local d="$1" rate="$2" src="${3:-manual}" cur_r="" cls0=0 cls1=0 root0=""
  [ -d "/sys/class/net/$d/queues" ] || return 1
  case "$rate" in ''|*[!0-9]*) return 1 ;; esac
  [ "$rate" -lt 5 ] && rate=5
  [ "$rate" -gt 500 ] && rate=500
  htb_params_for_rate "$rate"

  root0="$(qdisc_root_line "$d")"
  case "$root0" in
    *"htb 1: root"*)
      cur_r="$(cur_htb_rate "$d")"
      [ "$cur_r" = "$rate" ] && return 0
      if $TC_BIN class change dev "$d" parent 1: classid 1:10 htb rate "${rate}mbit" ceil "${rate}mbit" burst "$HTB_BURST" cburst "$HTB_BURST" 2>/dev/null; then
        log_ev "已调整 $d HTB+FQ: ${cur_r:-?}M->${rate}M (${src})"
        return 0
      fi
      ;;
  esac

  cls0="$(clsact_count "$d")"
  $TC_BIN qdisc del dev "$d" root 2>/dev/null
  if $TC_BIN qdisc add dev "$d" root handle 1: htb default 10 r2q "$HTB_R2Q" 2>/dev/null \
    && $TC_BIN class add dev "$d" parent 1: classid 1:10 htb rate "${rate}mbit" ceil "${rate}mbit" burst "$HTB_BURST" cburst "$HTB_BURST" 2>/dev/null \
    && $TC_BIN qdisc add dev "$d" parent 1:10 fq 2>/dev/null; then
    cls1="$(clsact_count "$d")"
    printf '%s %s %s\n' "$(uptime_s)" "$rate" "$src" > "$RUN/htb_sess_${d}" 2>/dev/null
    [ "$cls0" != "$cls1" ] && log_ev "WARN $d clsact changed $cls0->$cls1"
    log_ev "已应用 $d HTB+FQ ${rate}Mbit (${src}, r2q=$HTB_R2Q burst=$HTB_BURST clsact $cls0->$cls1)"
    log_audit "SESS_START $d ${rate}M src=${src} clsact=${cls0}->${cls1}"
    return 0
  fi
  log_ev "ERROR $d HTB+FQ ${rate}Mbit 失败，已恢复原生"
  log_audit "SESS_FAIL $d ${rate}M src=${src}"
  $TC_BIN qdisc del dev "$d" root 2>/dev/null
  return 1
}

restore_iface() {
  local d="$1" cls0=0 cls1=0 root0="" st="" sb=0 sp=0 sd=0 so=0 sf="" ss0=0 sr0=0 ssrc="" dur=0 mb="0.0" verdict=""
  [ -d "/sys/class/net/$d/queues" ] || return 0
  root0="$(qdisc_root_line "$d")"
  [ -z "$root0" ] && return 0
  case "$root0" in *"mq 0: root"*|*"noqueue"*) return 0 ;; esac

  # 在删除 root qdisc 前抓取一次 HTB 周期累计统计，零额外功耗审计实际介入程度
  case "$root0" in
    *"htb 1: root"*)
      st="$(tc_qdisc_stats "$d")"
      read -r sb sp sd so <<EOF
$st
EOF
      sf="$RUN/htb_sess_${d}"
      if [ -r "$sf" ]; then
        read -r ss0 sr0 ssrc < "$sf" 2>/dev/null
        rm -f "$sf" 2>/dev/null
        case "$ss0" in ''|*[!0-9]*) ss0=0 ;; esac
        [ "$ss0" -gt 0 ] && dur=$(( $(uptime_s) - ss0 ))
        [ "$dur" -lt 0 ] && dur=0
      fi
      mb="$(awk -v b="${sb:-0}" 'BEGIN{printf "%.1f", b/1048576}')"
      if [ "${sd:-0}" -gt 0 ]; then
        verdict="有队列丢包(${sd})"
      elif [ "${so:-0}" -gt 0 ]; then
        verdict="已介入整形"
      else
        verdict="未触顶透明通过"
      fi
      audit_bump sessions
      log_audit "SESS_END $d dur=${dur}s rate=${sr0:-?}M src=${ssrc:-?} sent=${mb}MB pkt=${sp:-0} ov=${so:-0} drop=${sd:-0} => ${verdict}"
      ;;
  esac

  cls0="$(clsact_count "$d")"
  $TC_BIN qdisc del dev "$d" root 2>/dev/null
  cls1="$(clsact_count "$d")"
  [ "$cls0" != "$cls1" ] && log_ev "WARN $d clsact changed $cls0->$cls1"
  log_ev "已回滚 $d -> $(qdisc_root_line "$d"), clsact $cls0->$cls1"
}

(return 0 2>/dev/null) || true
