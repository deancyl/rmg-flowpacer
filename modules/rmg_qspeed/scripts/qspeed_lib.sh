# RMG FlowPacer shared library (sourced by qspeed.sh, adaptive.sh & watch_link.sh)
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

_qsp_read_ver() {
  local _line=""
  QSP_VER="v0.4.1"
  if [ -r "$MODDIR/module.prop" ]; then
    while IFS= read -r _line; do
      case "$_line" in
        version=*)
          QSP_VER="${_line#version=}"
          break
          ;;
      esac
    done < "$MODDIR/module.prop" 2>/dev/null
  fi
  [ -z "$QSP_VER" ] && QSP_VER="v0.4.1"
  export QSP_VER
}
_qsp_read_ver

RUN="$MODDIR/run"
LOGF="$RUN/events.log"
AUDITF="$RUN/audit.log"
AUDIT_STATS="$RUN/audit_stats"
AUDIT_SINCE="$RUN/audit_since"
ROAM_COUNT="$RUN/roam_count"
LAST_SESSION="$RUN/last_session"
AUDIT_LOCKD="$RUN/audit.lock.d"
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
    tail -n 180 "$LOGF" > "$LOGF.tmp.$$" 2>/dev/null \
      && mv -f "$LOGF.tmp.$$" "$LOGF" 2>/dev/null \
      || rm -f "$LOGF.tmp.$$" 2>/dev/null
  fi
}

# 零功耗事件驱动审计日志：仅在已有状态跃迁/会话结束/rtt对比点记录，绝不主动轮询
log_audit() {
  local ts
  ts=$(date '+%m-%d %H:%M:%S' 2>/dev/null)
  printf '[%s] %s\n' "$ts" "$*" >> "$AUDITF" 2>/dev/null
  if [ "$(wc -l < "$AUDITF" 2>/dev/null || echo 0)" -gt 180 ]; then
    tail -n 120 "$AUDITF" > "$AUDITF.tmp.$$" 2>/dev/null \
      && mv -f "$AUDITF.tmp.$$" "$AUDITF" 2>/dev/null \
      || rm -f "$AUDITF.tmp.$$" 2>/dev/null
  fi
}

# 单调时钟秒（源自 /proc/uptime，纯 mksh 内置零 fork，不受 NTP 校时或墙钟跳变影响）
uptime_s() {
  local _u="" _rest=""
  IFS=. read -r _u _rest < /proc/uptime 2>/dev/null
  case "$_u" in ''|*[!0-9]*) echo 0 ;; *) echo "$_u" ;; esac
}

uptime_cs() {
  awk '{printf "%d", $1 * 100}' /proc/uptime 2>/dev/null || echo 0
}

qsp_pid_starttime() {
  [ -r "/proc/$1/stat" ] && awk '{sub(/^[0-9]+ \(.*\) /,""); print $20}' "/proc/$1/stat" 2>/dev/null
}

qsp_write_pidfile() {
  local pf="$1" p="$2" st=""
  case "$p" in ''|*[!0-9]*) return 1 ;; esac
  st=$(qsp_pid_starttime "$p")
  if [ -n "$st" ]; then
    echo "${p}:${st}" > "$pf" 2>/dev/null
  else
    echo "$p" > "$pf" 2>/dev/null
  fi
}

qsp_alive_pidfile() {
  local pf="$1" pat="$2" raw="" p="" rec="" cur=""
  [ -r "$pf" ] || return 1
  IFS= read -r raw < "$pf" 2>/dev/null
  [ -n "$raw" ] || return 1
  p="${raw%%:*}"
  case "$p" in ''|*[!0-9]*) return 1 ;; esac
  [ -r "/proc/$p/cmdline" ] || return 1
  grep -q "$pat" "/proc/$p/cmdline" 2>/dev/null || return 1
  case "$raw" in
    *:*)
      rec="${raw#*:}"
      cur=$(qsp_pid_starttime "$p")
      [ -n "$rec" ] && [ "$cur" = "$rec" ] || return 1
      ;;
  esac
  echo "$p"
  return 0
}

qsp_matches_script() {
  local pid="$1" script="$2" raw="" a="" b="" n=0 tok=""
  [ -r "/proc/$pid/cmdline" ] || return 1
  # 严禁直接 tr < /proc/$pid/cmdline：Android toybox tr 遇将死进程 ESRCH(-3) 会死循环占满 99% CPU；
  # 经 cat 缓冲或读取失败立即返回，杜绝死锁与挂起。
  raw="$(cat "/proc/$pid/cmdline" 2>/dev/null | tr '\0' '\n')" || return 1
  [ -n "$raw" ] || return 1
  while IFS= read -r tok; do
    n=$(( n + 1 ))
    if [ "$n" -eq 1 ]; then a="$tok"
    elif [ "$n" -eq 2 ]; then b="$tok"; break
    fi
  done <<EOF
$raw
EOF
  case "$a" in
    sh|*/sh|mksh|*/mksh|bash|*/bash) ;;
    *) return 1 ;;
  esac
  case "$b" in
    "$MODDIR/scripts/$script"|*/rmg_qspeed/scripts/"$script") return 0 ;;
    *) return 1 ;;
  esac
}

_qsp_verify_proc() {
  local p="$1" pat="$2"
  [ -r "/proc/$p/cmdline" ] || return 1
  case "$pat" in
    *.sh)
      qsp_matches_script "$p" "$pat"
      return $?
      ;;
    *)
      grep -q "$pat" "/proc/$p/cmdline" 2>/dev/null
      return $?
      ;;
  esac
}

# 安全终止进程：*.sh 强制走 qsp_matches_script 精确校验 argv[0]/argv[1]，非脚本按 cmdline 校验
kill_verified() {
  local p="$1" pat="$2" w=0
  [ -n "$p" ] && [ -n "$pat" ] || return 0
  case "$p" in ''|*[!0-9]*) return 0 ;; esac
  kill -0 "$p" 2>/dev/null || return 0
  _qsp_verify_proc "$p" "$pat" || return 0
  kill "$p" 2>/dev/null
  while [ "$w" -lt 6 ]; do
    kill -0 "$p" 2>/dev/null || return 0
    [ ! -r "/proc/$p/cmdline" ] && return 0
    _qsp_verify_proc "$p" "$pat" || return 0
    sleep 0.1 2>/dev/null || sleep 1
    w=$(( w + 1 ))
  done
  kill -0 "$p" 2>/dev/null && _qsp_verify_proc "$p" "$pat" && kill -9 "$p" 2>/dev/null
  return 0
}

qsp_kill_verified_script() {
  local script="$1" cands="" p=""
  cands=$(ps -A -o PID,ARGS 2>/dev/null | awk -v pat="$script" 'index($0, pat) && $1 ~ /^[0-9]+$/ {print $1}')
  for p in $cands; do
    [ "$p" = "$$" ] || [ "$p" = "${PPID:-0}" ] && continue
    if qsp_matches_script "$p" "$script"; then
      kill_verified "$p" "$script"
    fi
  done
}

_qsp_lock_holder_alive() {
  local raw="$1" pat="$2" lp="" rec="" cur=""
  [ -n "$raw" ] || return 1
  lp="${raw%%:*}"
  case "$lp" in ''|*[!0-9]*) return 1 ;; esac
  [ -r "/proc/$lp/cmdline" ] || return 1
  grep -qE "$pat" "/proc/$lp/cmdline" 2>/dev/null || return 1
  case "$raw" in
    *:*)
      rec="${raw#*:}"
      cur="$(qsp_pid_starttime "$lp")"
      [ -n "$rec" ] && [ "$cur" = "$rec" ] || return 1
      ;;
  esac
  return 0
}

# 共享原子锁：qspeed.sh 与 adaptive.sh 共用，杜绝 tc 并发竞态（含 pid:starttime 与残缺空目录自愈）
_LOCK_HELD=0
acquire_lock() {
  local max_tries="${1:-30}" tries=0 empty_tries=0 raw="" st=""
  while ! mkdir "$LOCKD" 2>/dev/null; do
    if [ -r "$LOCKD/pid" ]; then
      empty_tries=0
      IFS= read -r raw < "$LOCKD/pid" 2>/dev/null
      if ! _qsp_lock_holder_alive "$raw" "qspeed\.sh|adaptive\.sh"; then
        rm -rf "$LOCKD" 2>/dev/null
        continue
      fi
      sleep 0.2 2>/dev/null || sleep 1
    else
      empty_tries=$(( empty_tries + 1 ))
      if [ "$empty_tries" -ge 3 ]; then
        rm -rf "$LOCKD" 2>/dev/null
        empty_tries=0
        continue
      fi
      sleep 0.5 2>/dev/null || sleep 1
    fi
    tries=$(( tries + 1 ))
    [ "$tries" -ge "$max_tries" ] && return 1
  done
  st="$(qsp_pid_starttime "$$")"
  if [ -n "$st" ]; then
    printf '%s:%s\n' "$$" "$st" > "$LOCKD/pid" 2>/dev/null
  else
    printf '%s\n' "$$" > "$LOCKD/pid" 2>/dev/null
  fi
  _LOCK_HELD=1
  return 0
}

release_lock() {
  if [ "$_LOCK_HELD" = "1" ]; then
    local raw="" lp=""
    [ -r "$LOCKD/pid" ] && IFS= read -r raw < "$LOCKD/pid" 2>/dev/null
    lp="${raw%%:*}"
    if [ -z "$lp" ] || [ "$lp" = "$$" ]; then
      rm -rf "$LOCKD" 2>/dev/null
    fi
    _LOCK_HELD=0
  fi
}

# 独立审计轻锁：保护 audit_stats / roam_count / audit_reset 并发原子性，不与 tc 锁耦合
_AUDIT_LOCK_HELD=0
_audit_lock() {
  local max_tries="${1:-20}" tries=0 empty_tries=0 raw="" st=""
  while ! mkdir "$AUDIT_LOCKD" 2>/dev/null; do
    if [ -r "$AUDIT_LOCKD/pid" ]; then
      empty_tries=0
      IFS= read -r raw < "$AUDIT_LOCKD/pid" 2>/dev/null
      if ! _qsp_lock_holder_alive "$raw" "qspeed\.sh|adaptive\.sh|watch_link\.sh|action\.sh"; then
        rm -rf "$AUDIT_LOCKD" 2>/dev/null
        continue
      fi
      sleep 0.1 2>/dev/null || sleep 1
    else
      empty_tries=$(( empty_tries + 1 ))
      if [ "$empty_tries" -ge 3 ]; then
        rm -rf "$AUDIT_LOCKD" 2>/dev/null
        empty_tries=0
        continue
      fi
      sleep 0.5 2>/dev/null || sleep 1
    fi
    tries=$(( tries + 1 ))
    [ "$tries" -ge "$max_tries" ] && return 1
  done
  st="$(qsp_pid_starttime "$$")"
  if [ -n "$st" ]; then
    printf '%s:%s\n' "$$" "$st" > "$AUDIT_LOCKD/pid" 2>/dev/null
  else
    printf '%s\n' "$$" > "$AUDIT_LOCKD/pid" 2>/dev/null
  fi
  _AUDIT_LOCK_HELD=1
  return 0
}

_audit_unlock() {
  if [ "$_AUDIT_LOCK_HELD" = "1" ]; then
    local raw="" lp=""
    [ -r "$AUDIT_LOCKD/pid" ] && IFS= read -r raw < "$AUDIT_LOCKD/pid" 2>/dev/null
    lp="${raw%%:*}"
    if [ -z "$lp" ] || [ "$lp" = "$$" ]; then
      rm -rf "$AUDIT_LOCKD" 2>/dev/null
    fi
    _AUDIT_LOCK_HELD=0
  fi
}

_audit_ensure_since() {
  if [ ! -s "$AUDIT_SINCE" ]; then
    local _now_s=""
    _now_s="$(date '+%m-%d %H:%M' 2>/dev/null)"
    printf '%s\n' "$_now_s" > "$AUDIT_SINCE.tmp.$$" 2>/dev/null \
      && mv -f "$AUDIT_SINCE.tmp.$$" "$AUDIT_SINCE" 2>/dev/null \
      || rm -f "$AUDIT_SINCE.tmp.$$" 2>/dev/null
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

# 解析叶子 fq qdisc (parent 1:10 / parent 1:20) 真实丢包：输出 "hi_fq_drop lo_fq_drop"
tc_fq_leaf_drops() {
  $TC_BIN -s qdisc show dev "$1" 2>/dev/null | awk '
    $1=="qdisc" {
      cur=""
      if ($2=="fq") {
        for (i=3; i<NF; i++) {
          if ($i=="parent" && $(i+1)=="1:10") { cur="hi"; break }
          if ($i=="parent" && $(i+1)=="1:20") { cur="lo"; break }
        }
      }
      next
    }
    cur!="" && $1=="Sent" {
      d=0
      for (i=1; i<=NF; i++) if ($i=="(dropped" && i+1<=NF) { d=$(i+1); sub(/,/,"",d); d=d+0; break }
      if (cur=="hi") hd=d
      else if (cur=="lo") ld=d
      cur=""
    }
    END { print hd+0, ld+0 }'
}

# 累计审计计数：ok flat revert expand sessions hi_total（向后兼容旧 5 列格式）
audit_read_stats() {
  A_OK=0; A_FLAT=0; A_REV=0; A_EXP=0; A_SESS=0; A_HI=0
  if [ -r "$AUDIT_STATS" ]; then
    read -r A_OK A_FLAT A_REV A_EXP A_SESS A_HI < "$AUDIT_STATS" 2>/dev/null
  fi
  case "$A_OK" in ''|*[!0-9]*) A_OK=0 ;; esac
  case "$A_FLAT" in ''|*[!0-9]*) A_FLAT=0 ;; esac
  case "$A_REV" in ''|*[!0-9]*) A_REV=0 ;; esac
  case "$A_EXP" in ''|*[!0-9]*) A_EXP=0 ;; esac
  case "$A_SESS" in ''|*[!0-9]*) A_SESS=0 ;; esac
  case "$A_HI" in ''|*[!0-9]*) A_HI=0 ;; esac
}

audit_bump() {
  local k="$1" add="${2:-1}"
  case "$add" in ''|*[!0-9]*) add=1 ;; esac
  _audit_lock 20 || return 1
  _audit_ensure_since
  audit_read_stats
  case "$k" in
    ok) A_OK=$(( A_OK + add )) ;;
    flat) A_FLAT=$(( A_FLAT + add )) ;;
    revert) A_REV=$(( A_REV + add )) ;;
    expand) A_EXP=$(( A_EXP + add )) ;;
    sessions) A_SESS=$(( A_SESS + add )) ;;
    hi) A_HI=$(( A_HI + add )) ;;
  esac
  printf '%s %s %s %s %s %s\n' "$A_OK" "$A_FLAT" "$A_REV" "$A_EXP" "$A_SESS" "$A_HI" > "$AUDIT_STATS.tmp.$$" 2>/dev/null \
    && mv -f "$AUDIT_STATS.tmp.$$" "$AUDIT_STATS" 2>/dev/null \
    || rm -f "$AUDIT_STATS.tmp.$$" 2>/dev/null
  _audit_unlock
  return 0
}

# 重置审计统计与日志（不动用户配置档案）
audit_reset() {
  local _now_s=""
  _audit_lock 20 || return 1
  printf '0 0 0 0 0 0\n' > "$AUDIT_STATS.tmp.$$" 2>/dev/null \
    && mv -f "$AUDIT_STATS.tmp.$$" "$AUDIT_STATS" 2>/dev/null \
    || rm -f "$AUDIT_STATS.tmp.$$" 2>/dev/null
  printf '0\n' > "$ROAM_COUNT.tmp.$$" 2>/dev/null \
    && mv -f "$ROAM_COUNT.tmp.$$" "$ROAM_COUNT" 2>/dev/null \
    || rm -f "$ROAM_COUNT.tmp.$$" 2>/dev/null
  : > "$AUDITF" 2>/dev/null
  _now_s="$(date '+%m-%d %H:%M' 2>/dev/null)"
  printf '%s\n' "$_now_s" > "$AUDIT_SINCE.tmp.$$" 2>/dev/null \
    && mv -f "$AUDIT_SINCE.tmp.$$" "$AUDIT_SINCE" 2>/dev/null \
    || rm -f "$AUDIT_SINCE.tmp.$$" 2>/dev/null
  log_audit "AUDIT_RESET stats=0 roam=0"
  _audit_unlock
  return 0
}

# 原子递增同 SSID 多 AP 漫游计数
roam_bump() {
  local add="${1:-1}" rc=0
  case "$add" in ''|*[!0-9]*) add=1 ;; esac
  _audit_lock 20 || return 1
  _audit_ensure_since
  if [ -r "$ROAM_COUNT" ]; then
    read -r rc < "$ROAM_COUNT" 2>/dev/null
  fi
  case "$rc" in ''|*[!0-9]*) rc=0 ;; esac
  rc=$(( rc + add ))
  printf '%s\n' "$rc" > "$ROAM_COUNT.tmp.$$" 2>/dev/null \
    && mv -f "$ROAM_COUNT.tmp.$$" "$ROAM_COUNT" 2>/dev/null \
    || rm -f "$ROAM_COUNT.tmp.$$" 2>/dev/null
  _audit_unlock
  return 0
}

# 单次读取双类 HTB 子桶统计：输出 "hi_bytes hi_pkt hi_drop lo_bytes lo_pkt lo_drop"
tc_htb_class_stats() {
  $TC_BIN -s class show dev "$1" 2>/dev/null | awk '
    $1=="class" && $2=="htb" {
      cur=$3; next
    }
    (cur=="1:10" || cur=="1:20") && $1=="Sent" {
      b=$2+0; p=$4+0; d=0;
      for (i=1; i<=NF; i++) if ($i=="(dropped" && i+1<=NF) { d=$(i+1); sub(/,/,"",d); d=d+0; break }
      if (cur=="1:10") { hb=b; hp=p; hd=d }
      else { lb=b; lp=p; ld=d }
      cur=""
    }
    END { print hb+0, hp+0, hd+0, lb+0, lp+0, ld+0 }'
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

# 精确匹配双类父桶 1:1 速率；仅在旧单类过渡态无 1:1 时回退 1:10
cur_htb_rate() {
  $TC_BIN class show dev "$1" 2>/dev/null | awk '
    $1=="class" && $2=="htb" && $3=="1:1" {
      for (i=1; i<=NF; i++) if ($i=="rate") { sub(/Mbit.*/,"",$(i+1)); print $(i+1)+0; found=1; exit }
    }
    $1=="class" && $2=="htb" && $3=="1:10" && !fb {
      for (i=1; i<=NF; i++) if ($i=="rate") { sub(/Mbit.*/,"",$(i+1)); fb=$(i+1)+0; break }
    }
    END { if (!found && fb>0) print fb }'
}

# 判定接口是否已挂载双类 HTB 父桶 1:1
has_dual_htb() {
  $TC_BIN class show dev "$1" 2>/dev/null | awk '$1=="class" && $2=="htb" && $3=="1:1" {ok=1; exit} END{exit (ok?0:1)}'
}

# 双类子桶保证带宽切分 + 显式量子（rate>=10 时高优约 30%，确保 hi+lo==rate 且 quantum 严控 1514..60000）
htb_split_rates() {
  local rate="$1"
  if [ "$rate" -ge 10 ]; then
    HTB_HI=$(( (rate * 30 + 50) / 100 ))
  else
    HTB_HI=$(( rate / 4 ))
  fi
  [ "$HTB_HI" -lt 2 ] && HTB_HI=2
  [ "$HTB_HI" -ge "$rate" ] && HTB_HI=$(( rate - 1 ))
  [ "$HTB_HI" -lt 1 ] && HTB_HI=1
  HTB_LO=$(( rate - HTB_HI ))
  if [ "$HTB_LO" -lt 1 ]; then
    HTB_LO=1
    [ "$rate" -gt 1 ] && HTB_HI=$(( rate - 1 ))
  fi

  HTB_Q_ROOT=$(( rate * 1000 ))
  [ "$HTB_Q_ROOT" -lt 1514 ] && HTB_Q_ROOT=1514
  [ "$HTB_Q_ROOT" -gt 60000 ] && HTB_Q_ROOT=60000

  HTB_Q_HI=$(( HTB_HI * 1000 ))
  [ "$HTB_Q_HI" -lt 1514 ] && HTB_Q_HI=1514
  [ "$HTB_Q_HI" -gt 16000 ] && HTB_Q_HI=16000

  HTB_Q_LO=$(( HTB_LO * 1000 ))
  [ "$HTB_Q_LO" -lt 1514 ] && HTB_Q_LO=1514
  [ "$HTB_Q_LO" -gt 32000 ] && HTB_Q_LO=32000
}

# 纯协议 u32 高优分类规则（零 iptables mangle / 零 App 白名单 / 严禁 UDP 443 进高优桶）
# IPv4 使用 prio 1/2，IPv6 使用 prio 3/4，杜绝不同协议族共用 prio 引发 RTNETLINK: Invalid argument
_apply_u32_filters() {
  local d="$1" fail=0
  $TC_BIN filter add dev "$d" parent 1: protocol ip prio 1 u32 match ip protocol 1 0xff flowid 1:10 2>/dev/null || fail=$(( fail + 1 ))
  $TC_BIN filter add dev "$d" parent 1: protocol ip prio 1 u32 match ip protocol 17 0xff match ip dport 53 0xffff flowid 1:10 2>/dev/null || fail=$(( fail + 1 ))
  $TC_BIN filter add dev "$d" parent 1: protocol ip prio 1 u32 match ip protocol 6 0xff match ip dport 53 0xffff flowid 1:10 2>/dev/null || fail=$(( fail + 1 ))
  $TC_BIN filter add dev "$d" parent 1: protocol ip prio 1 u32 match ip protocol 6 0xff match ip dport 853 0xffff flowid 1:10 2>/dev/null || fail=$(( fail + 1 ))
  $TC_BIN filter add dev "$d" parent 1: protocol ip prio 2 u32 match ip protocol 6 0xff match u8 0x05 0x0f at 0 match u16 0x0000 0xff80 at 2 flowid 1:10 2>/dev/null || fail=$(( fail + 1 ))
  $TC_BIN filter add dev "$d" parent 1: protocol ip prio 2 u32 match ip protocol 6 0xff match u8 0x05 0x0f at 0 match u8 0x02 0x02 at 33 flowid 1:10 2>/dev/null || fail=$(( fail + 1 ))
  $TC_BIN filter add dev "$d" parent 1: protocol ip prio 2 u32 match ip protocol 6 0xff match u8 0x05 0x0f at 0 match u8 0x01 0x01 at 33 flowid 1:10 2>/dev/null || fail=$(( fail + 1 ))
  $TC_BIN filter add dev "$d" parent 1: protocol ip prio 2 u32 match ip protocol 6 0xff match u8 0x05 0x0f at 0 match u8 0x04 0x04 at 33 flowid 1:10 2>/dev/null || fail=$(( fail + 1 ))
  $TC_BIN filter add dev "$d" parent 1: protocol ipv6 prio 3 u32 match ip6 protocol 58 0xff flowid 1:10 2>/dev/null || fail=$(( fail + 1 ))
  $TC_BIN filter add dev "$d" parent 1: protocol ipv6 prio 3 u32 match ip6 protocol 17 0xff match ip6 dport 53 0xffff flowid 1:10 2>/dev/null || fail=$(( fail + 1 ))
  $TC_BIN filter add dev "$d" parent 1: protocol ipv6 prio 3 u32 match ip6 protocol 6 0xff match ip6 dport 53 0xffff flowid 1:10 2>/dev/null || fail=$(( fail + 1 ))
  $TC_BIN filter add dev "$d" parent 1: protocol ipv6 prio 3 u32 match ip6 protocol 6 0xff match ip6 dport 853 0xffff flowid 1:10 2>/dev/null || fail=$(( fail + 1 ))
  $TC_BIN filter add dev "$d" parent 1: protocol ipv6 prio 4 u32 match ip6 protocol 6 0xff match u16 0x0000 0xffc0 at 4 flowid 1:10 2>/dev/null || fail=$(( fail + 1 ))
  U32_FAIL="$fail"
  [ "$fail" -gt 0 ] && log_audit "WARN u32_fail $d count=$fail"
  return 0
}

clsact_count() {
  $TC_BIN qdisc show dev "$1" 2>/dev/null | grep -c 'clsact'
}

# 统一 HTB+FQ 参数计算：按速率区间选择 r2q 与 burst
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
  local d="$1" rate="$2" src="${3:-manual}" cur_r="" cls0=0 cls1=0 root0="" ok_chg=0 ufail_tag=""
  [ -d "/sys/class/net/$d/queues" ] || return 1
  case "$rate" in ''|*[!0-9]*) return 1 ;; esac
  [ "$rate" -lt 5 ] && rate=5
  [ "$rate" -gt 500 ] && rate=500
  htb_params_for_rate "$rate"
  htb_split_rates "$rate"

  root0="$(qdisc_root_line "$d")"
  case "$root0" in
    *"htb 1: root"*)
      if has_dual_htb "$d" && $TC_BIN qdisc show dev "$d" 2>/dev/null | grep -q 'parent 1:10.*flow_limit 300p'; then
        cur_r="$(cur_htb_rate "$d")"
        [ "$cur_r" = "$rate" ] && return 0
        # 无断流动态调速：扩容先父后子，缩容先子后父，同步更新显式 quantum
        if [ "${cur_r:-0}" -lt "$rate" ]; then
          $TC_BIN class change dev "$d" parent 1: classid 1:1 htb rate "${rate}mbit" ceil "${rate}mbit" burst "$HTB_BURST" cburst "$HTB_BURST" quantum "$HTB_Q_ROOT" 2>/dev/null \
            && $TC_BIN class change dev "$d" parent 1:1 classid 1:10 htb rate "${HTB_HI}mbit" ceil "${rate}mbit" burst "$HTB_BURST" cburst "$HTB_BURST" quantum "$HTB_Q_HI" prio 1 2>/dev/null \
            && $TC_BIN class change dev "$d" parent 1:1 classid 1:20 htb rate "${HTB_LO}mbit" ceil "${rate}mbit" burst "$HTB_BURST" cburst "$HTB_BURST" quantum "$HTB_Q_LO" prio 2 2>/dev/null \
            && ok_chg=1
        else
          $TC_BIN class change dev "$d" parent 1:1 classid 1:10 htb rate "${HTB_HI}mbit" ceil "${rate}mbit" burst "$HTB_BURST" cburst "$HTB_BURST" quantum "$HTB_Q_HI" prio 1 2>/dev/null \
            && $TC_BIN class change dev "$d" parent 1:1 classid 1:20 htb rate "${HTB_LO}mbit" ceil "${rate}mbit" burst "$HTB_BURST" cburst "$HTB_BURST" quantum "$HTB_Q_LO" prio 2 2>/dev/null \
            && $TC_BIN class change dev "$d" parent 1: classid 1:1 htb rate "${rate}mbit" ceil "${rate}mbit" burst "$HTB_BURST" cburst "$HTB_BURST" quantum "$HTB_Q_ROOT" 2>/dev/null \
            && ok_chg=1
        fi
        if [ "$ok_chg" = "1" ]; then
          local _ss0="" _sr0="" _ssrc=""
          if [ -r "$RUN/htb_sess_${d}" ]; then
            read -r _ss0 _sr0 _ssrc < "$RUN/htb_sess_${d}" 2>/dev/null
          fi
          case "$_ss0" in ''|*[!0-9]*) _ss0="$(uptime_s)" ;; esac
          printf '%s %s %s\n' "$_ss0" "$rate" "${_ssrc:-$src}" > "$RUN/htb_sess_${d}" 2>/dev/null
          log_ev "已调整 $d 双类HTB+FQ: ${cur_r:-?}M->${rate}M (1:10=${HTB_HI}M 1:20=${HTB_LO}M q=${HTB_Q_HI}/${HTB_Q_LO} ${src})"
          return 0
        fi
      fi
      ;;
  esac

  cls0="$(clsact_count "$d")"
  $TC_BIN qdisc del dev "$d" root 2>/dev/null
  if $TC_BIN qdisc add dev "$d" root handle 1: htb default 20 r2q "$HTB_R2Q" 2>/dev/null \
    && $TC_BIN class add dev "$d" parent 1: classid 1:1 htb rate "${rate}mbit" ceil "${rate}mbit" burst "$HTB_BURST" cburst "$HTB_BURST" quantum "$HTB_Q_ROOT" 2>/dev/null \
    && $TC_BIN class add dev "$d" parent 1:1 classid 1:10 htb rate "${HTB_HI}mbit" ceil "${rate}mbit" burst "$HTB_BURST" cburst "$HTB_BURST" quantum "$HTB_Q_HI" prio 1 2>/dev/null \
    && $TC_BIN class add dev "$d" parent 1:1 classid 1:20 htb rate "${HTB_LO}mbit" ceil "${rate}mbit" burst "$HTB_BURST" cburst "$HTB_BURST" quantum "$HTB_Q_LO" prio 2 2>/dev/null \
    && ( $TC_BIN qdisc add dev "$d" parent 1:10 fq flow_limit 300 2>/dev/null || $TC_BIN qdisc add dev "$d" parent 1:10 fq 2>/dev/null ) \
    && $TC_BIN qdisc add dev "$d" parent 1:20 fq 2>/dev/null; then
    U32_FAIL=0
    _apply_u32_filters "$d"
    [ "$U32_FAIL" -gt 0 ] && ufail_tag=" u32_fail=$U32_FAIL"
    cls1="$(clsact_count "$d")"
    printf '%s %s %s\n' "$(uptime_s)" "$rate" "$src" > "$RUN/htb_sess_${d}" 2>/dev/null
    [ "$cls0" != "$cls1" ] && log_ev "WARN $d clsact changed $cls0->$cls1"
    log_ev "已应用 $d 双类HTB+u32+FQ ${rate}Mbit (hi=${HTB_HI}M lo=${HTB_LO}M q=${HTB_Q_HI}/${HTB_Q_LO} ${src}, r2q=$HTB_R2Q burst=$HTB_BURST clsact $cls0->$cls1${ufail_tag})"
    log_audit "SESS_START $d ${rate}M mode=dual_u32 hi=${HTB_HI}M lo=${HTB_LO}M src=${src} clsact=${cls0}->${cls1}${ufail_tag}"
    return 0
  fi
  log_ev "ERROR $d 双类HTB+FQ ${rate}Mbit 失败，已恢复原生"
  log_audit "SESS_FAIL $d ${rate}M src=${src}"
  $TC_BIN qdisc del dev "$d" root 2>/dev/null
  return 1
}

restore_iface() {
  local d="$1" cls0=0 cls1=0 root0="" st="" sb=0 sp=0 sd=0 so=0 cst="" hb=0 hp=0 hd=0 lb=0 lp=0 ld=0 fqd="" fhd=0 fld=0 hd_all=0 ld_all=0 sf="" ss0=0 sr0=0 ssrc="" dur=0 mb="0.0" verdict="" sess_summary="" ts_now=""
  if [ ! -d "/sys/class/net/$d/queues" ]; then
    rm -f "$RUN/htb_sess_${d}" 2>/dev/null
    return 0
  fi
  root0="$(qdisc_root_line "$d")"
  if [ -z "$root0" ]; then
    rm -f "$RUN/htb_sess_${d}" 2>/dev/null
    return 0
  fi
  case "$root0" in *"mq 0: root"*|*"noqueue"*) rm -f "$RUN/htb_sess_${d}" 2>/dev/null; return 0 ;; esac

  # 在删除 root qdisc 前抓取一次顶层 + 双类子桶 + 叶子 fq 累计统计，零额外功耗审计实际介入程度
  case "$root0" in
    *"htb 1: root"*)
      st="$(tc_qdisc_stats "$d")"
      read -r sb sp sd so <<EOF
$st
EOF
      cst="$(tc_htb_class_stats "$d")"
      read -r hb hp hd lb lp ld <<EOF
$cst
EOF
      fqd="$(tc_fq_leaf_drops "$d")"
      read -r fhd fld <<EOF
$fqd
EOF
      # Linux 5.15 sch_htb 已将叶 fq 入队丢包同步累加进父类 dropped，取 max 消除 2x 虚报且保留异步丢包归因
      hd_all="${hd:-0}"
      [ "${fhd:-0}" -gt "$hd_all" ] && hd_all="${fhd:-0}"
      ld_all="${ld:-0}"
      [ "${fld:-0}" -gt "$ld_all" ] && ld_all="${fld:-0}"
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
      audit_bump sessions 1
      [ "${hp:-0}" -gt 0 ] && audit_bump hi "${hp:-0}"
      sess_summary="SESS_END $d dur=${dur}s rate=${sr0:-?}M src=${ssrc:-?} sent=${mb}MB pkt=${sp:-0} hi=${hp:-0}(${hd_all}d) lo=${lp:-0}(${ld_all}d) ov=${so:-0} drop=${sd:-0} => ${verdict}"
      log_audit "$sess_summary"
      ts_now="$(date '+%m-%d %H:%M:%S' 2>/dev/null)"
      printf '[%s] %s\n' "$ts_now" "$sess_summary" > "$LAST_SESSION.tmp.$$" 2>/dev/null \
        && mv -f "$LAST_SESSION.tmp.$$" "$LAST_SESSION" 2>/dev/null \
        || rm -f "$LAST_SESSION.tmp.$$" 2>/dev/null
      ;;
  esac

  cls0="$(clsact_count "$d")"
  $TC_BIN qdisc del dev "$d" root 2>/dev/null
  cls1="$(clsact_count "$d")"
  [ "$cls0" != "$cls1" ] && log_ev "WARN $d clsact changed $cls0->$cls1"
  log_ev "已回滚 $d -> $(qdisc_root_line "$d"), clsact $cls0->$cls1"
}

(return 0 2>/dev/null) || true
