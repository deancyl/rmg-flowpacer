#!/system/bin/sh
# RMG QSpeed v0.3.0 — 双类 HTB+u32+FQ 塑形底座（BSSID+频段档案 + 零功耗 hi_pkt 审计 + 双并发 Wi-Fi 校准）
# 零 fq_codel 丢包、零 sysctl 改动、不触碰 /system /vendor /product、clsact BPF、tun0、swlan0、IMS PDN。
unset ASH_STANDALONE
if [ -z "${_QSP_MKSH:-}" ] && [ -x /system/bin/sh ]; then
  export _QSP_MKSH=1
  exec /system/bin/sh "$0" "$@"
fi
case ":$PATH:" in
  *:/data/adb/ksu/bin:*) ;;
  *) [ -d /data/adb/ksu/bin ] && export PATH="$PATH:/data/adb/ksu/bin" ;;
esac

VER="v0.3.0"
umask 0022
MODDIR="${0%/*}/.."
case "$MODDIR" in
  */scripts/..) MODDIR="${MODDIR%/scripts/..}" ;;
esac
[ -f "$MODDIR/module.prop" ] || MODDIR="/data/adb/modules/rmg_qspeed"
. "$MODDIR/scripts/qspeed_lib.sh"

trap 'release_lock' EXIT INT TERM

CAL_SINK="http://upload.qiniup.com/"

# 读取当前 Wi-Fi：SSID / BSSID(小写) / band(2g|5g|6g|unk) / freq
get_cur_wifi_info() {
  local line=""
  CUR_SSID=""; CUR_BSSID=""; CUR_FREQ=0; CUR_BAND="unk"
  line="$(dumpsys wifi 2>/dev/null | grep -m1 'mWifiInfo SSID:')"
  [ -z "$line" ] && return 1
  CUR_SSID="$(printf '%s\n' "$line" | sed -n 's/.*mWifiInfo SSID: "\([^"]*\)".*/\1/p')"
  case "$CUR_SSID" in ''|'<unknown ssid>') CUR_SSID="" ;; esac
  CUR_BSSID="$(printf '%s\n' "$line" | sed -n 's/.*BSSID: \([0-9a-fA-F:]*\).*/\1/p' | tr 'A-F' 'a-f')"
  case "$CUR_BSSID" in ''|'02:00:00:00:00:00'|'00:00:00:00:00:00') CUR_BSSID="" ;; esac
  CUR_FREQ="$(printf '%s\n' "$line" | sed -n 's/.*Frequency: \([0-9]*\)MHz.*/\1/p')"
  case "$CUR_FREQ" in ''|*[!0-9]*) CUR_FREQ=0 ;; esac
  if [ "$CUR_FREQ" -ge 5925 ]; then
    CUR_BAND="6g"
  elif [ "$CUR_FREQ" -ge 4900 ]; then
    CUR_BAND="5g"
  elif [ "$CUR_FREQ" -ge 2400 ]; then
    CUR_BAND="2g"
  fi
  [ -n "$CUR_BSSID" ]
}

# 档案格式：rate\tbssid\tband\tssid (使用 awk ENVIRON，避免反斜杠/正则转义风险)
lookup_bssid_rate() {
  local bssid="$1" band="$2"
  [ -n "$bssid" ] && [ -r "$PROFILES" ] || return 1
  local r=""
  r="$(BSSID="$bssid" BAND="$band" awk -F'\t' 'NF>=3 && tolower($2)==tolower(ENVIRON["BSSID"]) && $3==ENVIRON["BAND"] {print $1; exit}' "$PROFILES" 2>/dev/null)"
  case "$r" in ''|*[!0-9]*) return 1 ;; esac
  [ "$r" -ge 5 ] && [ "$r" -le 500 ] && { echo "$r"; return 0; }
  return 1
}

save_bssid_profile() {
  local rate="$1" bssid="$2" band="$3" ssid="$4"
  [ -n "$bssid" ] || return 1
  touch "$PROFILES"
  BSSID="$bssid" BAND="$band" awk -F'\t' '!(NF>=3 && tolower($2)==tolower(ENVIRON["BSSID"]) && $3==ENVIRON["BAND"])' "$PROFILES" > "$PROFILES.tmp" 2>/dev/null
  printf '%s\t%s\t%s\t%s\n' "$rate" "$bssid" "$band" "$ssid" >> "$PROFILES.tmp"
  mv -f "$PROFILES.tmp" "$PROFILES"
}

del_bssid_profile() {
  local bssid="$1" band="$2"
  [ -r "$PROFILES" ] && [ -n "$bssid" ] || return 0
  BSSID="$bssid" BAND="$band" awk -F'\t' '!(NF>=3 && tolower($2)==tolower(ENVIRON["BSSID"]) && $3==ENVIRON["BAND"])' "$PROFILES" > "$PROFILES.tmp" 2>/dev/null
  mv -f "$PROFILES.tmp" "$PROFILES"
}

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
  local m="$1" wdesc="$2" cdesc="$3" adap="$4" desc
  if [ "$m" = "observe" ]; then
    desc="RMG QSpeed ${VER} [只读观测]：已还原原生 mq 0:，未开启塑形。"
  else
    desc="RMG QSpeed ${VER} [HTB双类+u32+FQ]：Wi-Fi=${wdesc} | 蜂窝=${cdesc} | 自适应=${adap} | 保护 clsact 与 IMS。"
  fi
  KSU_MODULE=rmg_qspeed "$KSUD_BIN" module config set --temp override.description "$desc" >/dev/null 2>&1 || true
}

do_sync() {
  local caller="${1:-sync}" m adap cr sr cells first_cell="" d gw wdesc="原生" cdesc="原生" _ssrc=""
  [ -f "$MODDIR/disable" ] || [ -f "$MODDIR/remove" ] && return 0
  m="$(get_mode)"
  adap="$(get_adaptive)"
  if [ "$m" = "observe" ]; then
    restore_all_ifaces
    echo "0" > "$RUN/wlan_pinned"
    echo "0" > "$RUN/cell_pinned"
    echo "0" > "$RUN/wlan_htb_active"
    echo "0" > "$RUN/cell_htb_active"
    update_desc "observe" "" "" "off"
    return 0
  fi

  # Wi-Fi: 按 BSSID|band 精确匹配，避免双频合一同名 SSID 互串
  if [ -d /sys/class/net/wlan0 ] && iface_is_up wlan0; then
    echo "1" > "$RUN/wlan_up"
    gw="$($IP_BIN route show table wlan0 2>/dev/null | awk '/^default/{print $3; exit}')"
    [ -z "$gw" ] && gw="$($IP_BIN route 2>/dev/null | awk '/^default.*wlan0/{print $3; exit}')"
    echo "$gw" > "$RUN/wlan_gw"
    CUR_SSID=""; CUR_BSSID=""; CUR_BAND="unk"; CUR_FREQ=0
    get_cur_wifi_info || true
    printf '%s|%s|%s\n' "$CUR_BSSID" "$CUR_BAND" "$CUR_SSID" > "$RUN/wlan_meta" 2>/dev/null
    sr=""; [ -n "$CUR_BSSID" ] && sr="$(lookup_bssid_rate "$CUR_BSSID" "$CUR_BAND" 2>/dev/null || true)"
    if [ -n "$sr" ]; then
      echo "1" > "$RUN/wlan_pinned"
      if apply_htb_fq wlan0 "$sr" "wifi_profile"; then
        echo "1" > "$RUN/wlan_htb_active"
        wdesc="${sr}M(${CUR_BAND})"
      else
        echo "0" > "$RUN/wlan_htb_active"
      fi
    else
      echo "0" > "$RUN/wlan_pinned"
      _ssrc=""
      [ -r "$RUN/htb_sess_wlan0" ] && read -r _ _ _ssrc < "$RUN/htb_sess_wlan0" 2>/dev/null
      if [ "$adap" = "off" ] || [ "$_ssrc" = "wifi_profile" ]; then
        restore_iface wlan0
        echo "0" > "$RUN/wlan_htb_active"
        wdesc="原生"
      elif [ -n "$(cur_htb_rate wlan0)" ]; then
        echo "1" > "$RUN/wlan_htb_active"
        wdesc="$(cur_htb_rate wlan0)M(自适)"
      else
        echo "0" > "$RUN/wlan_htb_active"
        wdesc="原生"
      fi
    fi
  else
    echo "0" > "$RUN/wlan_up"
    echo "" > "$RUN/wlan_gw"
    echo "0" > "$RUN/wlan_pinned"
    echo "0" > "$RUN/wlan_htb_active"
    wdesc="down"
  fi

  # 蜂窝: 仅处理 INTERNET 且非 IMS 的在线 rmnet_data*
  cells="$(detect_cell_ifaces)"
  cr="$(get_cell_rate)"
  for d in $cells; do
    if iface_is_up "$d"; then
      [ -z "$first_cell" ] && first_cell="$d"
      if [ "$cr" != "off" ]; then
        echo "1" > "$RUN/cell_pinned"
        if apply_htb_fq "$d" "$cr" "cell_preset"; then
          echo "1" > "$RUN/cell_htb_active"
          cdesc="${cr}M(锁定)"
        fi
      else
        echo "0" > "$RUN/cell_pinned"
        _ssrc=""
        [ -r "$RUN/htb_sess_${d}" ] && read -r _ _ _ssrc < "$RUN/htb_sess_${d}" 2>/dev/null
        if [ "$adap" = "off" ] || [ "$_ssrc" = "cell_preset" ]; then
          restore_iface "$d"
          echo "0" > "$RUN/cell_htb_active"
          cdesc="原生"
        elif [ -n "$(cur_htb_rate "$d")" ]; then
          echo "1" > "$RUN/cell_htb_active"
          cdesc="$(cur_htb_rate "$d")M(自适)"
        else
          echo "0" > "$RUN/cell_htb_active"
          cdesc="原生"
        fi
      fi
    fi
  done
  echo "$first_cell" > "$RUN/active_cell"
  [ -z "$first_cell" ] && cdesc="idle" && echo "0" > "$RUN/cell_htb_active"

  # 零轮询去重网络跃迁日志：仅在连接/断连/AP/蜂窝接口变化时记一行
  local _sig="" _old_sig="" _ap_dead=""
  if [ -n "$CUR_BSSID" ]; then
    _sig="w=up:${CUR_SSID:-?}[${CUR_BSSID}|${CUR_BAND}]:${wdesc};c=${first_cell:-none}:${cdesc}"
  else
    _sig="w=down;c=${first_cell:-none}:${cdesc}"
  fi
  [ -r "$RUN/last_net_sig" ] && read -r _old_sig < "$RUN/last_net_sig" 2>/dev/null
  if [ "$_sig" != "$_old_sig" ]; then
    echo "$_sig" > "$RUN/last_net_sig" 2>/dev/null
    log_ev "NET_CHG $_sig"
    log_audit "NET_CHG $_sig"
  fi

  # 被动检测 adaptive.sh 是否异常消失（仅 sync 事件检测，启动链传入 boot 时跳过避免误报）
  if [ "$adap" = "on" ] && [ "$caller" != "boot" ]; then
    _ap_dead="$(is_pid_match "$RUN/adaptive.pid" "adaptive.sh")"
    if [ -z "$_ap_dead" ] && [ ! -f "$RUN/adap_dead_warned" ]; then
      local _stale=""
      [ -r "$RUN/adaptive.pid" ] && read -r _stale < "$RUN/adaptive.pid" 2>/dev/null
      log_ev "WARN adaptive.sh 未运行（残留 PID ${_stale:-无}），请在 WebUI 或执行按钮重启"
      log_audit "WARN adaptive_missing stale_pid=${_stale:-none}"
      : > "$RUN/adap_dead_warned" 2>/dev/null
    fi
  fi

  update_desc "auto" "$wdesc" "$cdesc" "$adap"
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

kill_verified() {
  local p="$1" pat="$2" w=0
  [ -n "$p" ] || return 0
  case "$p" in ''|*[!0-9]*) return 0 ;; esac
  [ -r "/proc/$p/cmdline" ] && grep -q "$pat" "/proc/$p/cmdline" 2>/dev/null || return 0
  kill "$p" 2>/dev/null
  while [ "$w" -lt 6 ]; do
    [ ! -r "/proc/$p/cmdline" ] && return 0
    grep -q "$pat" "/proc/$p/cmdline" 2>/dev/null || return 0
    sleep 0.1 2>/dev/null || sleep 1
    w=$(( w + 1 ))
  done
  [ -r "/proc/$p/cmdline" ] && grep -q "$pat" "/proc/$p/cmdline" 2>/dev/null && kill -9 "$p" 2>/dev/null
}

stop_daemons() {
  local p pair pat
  for pair in "ipmon.pid:monitor" "watch.pid:watch_link.sh" "adaptive.pid:adaptive.sh"; do
    pat="${pair#*:}"
    p="$(is_pid_match "$RUN/${pair%%:*}" "$pat")"
    [ -n "$p" ] && kill_verified "$p" "$pat"
    rm -f "$RUN/${pair%%:*}" 2>/dev/null
  done
  # 兜底清理孤儿进程（严格校验 cmdline）
  for pat in "rmg_qspeed/scripts/watch_link.sh" "rmg_qspeed/scripts/adaptive.sh"; do
    for p in $(pgrep -f "$pat" 2>/dev/null); do
      [ "$p" != "$$" ] && kill_verified "$p" "$pat"
    done
  done
  rm -f "$RUN/link.fifo" "$RUN/adap_dead_warned" 2>/dev/null
}

SETSID_BIN="/system/bin/setsid"; [ -x "$SETSID_BIN" ] || SETSID_BIN=""

_spawn_detached() {
  local script="$1"
  if [ -n "$SETSID_BIN" ]; then
    (umask 0022; "$SETSID_BIN" /system/bin/sh "$script" </dev/null >/dev/null 2>&1 &)
  else
    (umask 0022; nohup /system/bin/sh "$script" </dev/null >/dev/null 2>&1 &)
  fi
}

start_watcher() {
  local p
  p="$(is_pid_match "$RUN/watch.pid" "watch_link.sh")"
  [ -n "$p" ] && return 0
  rm -f "$RUN/watch.pid" 2>/dev/null
  _spawn_detached "$MODDIR/scripts/watch_link.sh"
  sleep 0.3 2>/dev/null || sleep 1
  p="$(is_pid_match "$RUN/watch.pid" "watch_link.sh")"
  [ -n "$p" ] && log_ev "已启动 0 轮询网络感知 (watch PID $p)"
}

start_adaptive() {
  local p
  [ "$(get_mode)" = "observe" ] && return 0
  [ "$(get_adaptive)" != "on" ] && return 0
  p="$(is_pid_match "$RUN/adaptive.pid" "adaptive.sh")"
  [ -n "$p" ] && return 0
  rm -f "$RUN/adaptive.pid" "$RUN/adap_dead_warned" 2>/dev/null
  _spawn_detached "$MODDIR/scripts/adaptive.sh"
  sleep 0.3 2>/dev/null || sleep 1
  p="$(is_pid_match "$RUN/adaptive.pid" "adaptive.sh")"
  [ -n "$p" ] && log_ev "已启动加固被动自适应 (adaptive PID $p)"
}

stop_adaptive_only() {
  local p
  p="$(is_pid_match "$RUN/adaptive.pid" "adaptive.sh")"
  [ -n "$p" ] && kill_verified "$p" "adaptive.sh"
  rm -f "$RUN/adaptive.pid" "$RUN/adap_dead_warned" 2>/dev/null
  for p in $(pgrep -f "rmg_qspeed/scripts/adaptive.sh" 2>/dev/null); do
    [ "$p" != "$$" ] && kill_verified "$p" "rmg_qspeed/scripts/adaptive.sh"
  done
}

calibrate_dev() {
  local kind="$1" dev="" prev_cap="" t0 t1 b0 b1 dt_cs db mbps cap ifopt="" warn_vpn=""
  if [ "$kind" = "wifi" ]; then
    dev="wlan0"
    iface_is_up "$dev" || { echo "FAIL: wlan0 未连接"; return 1; }
    get_cur_wifi_info || { echo "FAIL: 无法读取当前 Wi-Fi BSSID"; return 1; }
    [ -n "$CUR_BSSID" ] || { echo "FAIL: 当前 BSSID 无效"; return 1; }
    ifopt="--interface $dev"
    $IP_BIN -br link show tun0 >/dev/null 2>&1 && warn_vpn=" (注意: 检测到 tun0，测速绑定 wlan0 直连)"
  else
    dev="$(detect_cell_ifaces | head -n 1)"
    [ -z "$dev" ] && { echo "FAIL: 无可用蜂窝数据接口"; return 1; }
    iface_is_up "$dev" || { echo "FAIL: $dev 未就绪"; return 1; }
    ifopt="--interface $dev"
  fi

  # 测速前备份当前速率，失败时无损恢复
  prev_cap="$(cur_htb_rate "$dev")"
  $TC_BIN qdisc del dev "$dev" root 2>/dev/null

  b0=$(cat "/sys/class/net/$dev/statistics/tx_bytes" 2>/dev/null || echo 0)
  t0=$(uptime_cs)
  if [ "$kind" = "wifi" ]; then
    # Wi-Fi 启用双并发 4s 测速，避免 5GHz 单流偏保守；蜂窝维持单流省流量
    local _p1 _p2 _st_n=2
    head -c 60000000 /dev/zero | curl -s -o /dev/null --connect-timeout 2 -m 4 $ifopt -X POST --data-binary @- "$CAL_SINK" >/dev/null 2>&1 &
    _p1=$!
    head -c 60000000 /dev/zero | curl -s -o /dev/null --connect-timeout 2 -m 4 $ifopt -X POST --data-binary @- "$CAL_SINK" >/dev/null 2>&1 &
    _p2=$!
    wait "$_p1" "$_p2" 2>/dev/null
  else
    local _st_n=1
    head -c 35000000 /dev/zero | curl -s -o /dev/null --connect-timeout 2 -m 4 $ifopt -X POST --data-binary @- "$CAL_SINK" >/dev/null 2>&1
  fi
  t1=$(uptime_cs)
  b1=$(cat "/sys/class/net/$dev/statistics/tx_bytes" 2>/dev/null || echo 0)

  dt_cs=$(( t1 - t0 )); [ "$dt_cs" -lt 20 ] && dt_cs=20
  db=$(( b1 - b0 )); [ "$db" -lt 0 ] && db=0
  # db * 8 / (dt_cs/100) / 1e6 = db * 8 / (dt_cs * 10000)
  mbps="$(awk -v b="$db" -v t="$dt_cs" 'BEGIN{printf "%d", b*8/(t*10000)}')"

  if [ "$mbps" -lt 5 ]; then
    [ -n "$prev_cap" ] && apply_htb_fq "$dev" "$prev_cap" "calibrate_rollback" >/dev/null 2>&1
    log_ev "测速无效/过低: $dev ${mbps}Mbps (${dt_cs}cs, streams=${_st_n})，已恢复原状(${prev_cap:-原生})"
    log_audit "CAL_FAIL $dev ${mbps}Mbps dt=${dt_cs}cs streams=${_st_n} restored=${prev_cap:-native}"
    echo "WARN: $dev 实测仅 ${mbps}Mbps（过低或空口拥堵），已保持原状"
    return 1
  fi

  cap=$(( mbps * 85 / 100 ))
  [ "$cap" -lt 5 ] && cap=5
  [ "$cap" -gt 200 ] && cap=200

  if [ "$kind" = "wifi" ]; then
    save_bssid_profile "$cap" "$CUR_BSSID" "$CUR_BAND" "$CUR_SSID"
    log_ev "双流测速锁定 Wi-Fi ${CUR_SSID:-?} [${CUR_BSSID}|${CUR_BAND}]: ${mbps}Mbps -> 双类HTB+u32+FQ ${cap}M"
    log_audit "CAL_OK wifi ${CUR_SSID:-?}[${CUR_BSSID}|${CUR_BAND}] measured=${mbps}M cap=${cap}M streams=${_st_n}"
    echo "OK: ${CUR_SSID:-?} (${CUR_BAND}) 双流实测 ${mbps}Mbps -> 已锁定双类 HTB+u32+FQ ${cap}Mbps${warn_vpn}"
  else
    echo "$cap" > "$RUN/cell_rate"
    log_ev "测速锁定蜂窝 $dev: ${mbps}Mbps -> 双类HTB+u32+FQ ${cap}M"
    log_audit "CAL_OK cell $dev measured=${mbps}M cap=${cap}M streams=${_st_n}"
    echo "OK: $dev 实测 ${mbps}Mbps -> 已锁定双类 HTB+u32+FQ ${cap}Mbps (85%)"
  fi
  do_sync
}

iface_json() {
  local d="$1" root qtype htb_r cls st="" sb=0 sp=0 sd=0 so=0 smb="0.0"
  [ -d "/sys/class/net/$d" ] || return 0
  root="$(qdisc_root_line "$d")"
  qtype="$(echo "$root" | awk '{print $2":"$3}')"
  htb_r="$(cur_htb_rate "$d")"; [ -z "$htb_r" ] && htb_r=0
  cls="$(clsact_count "$d")"
  st="$(tc_qdisc_stats "$d")"
  read -r sb sp sd so <<EOF
$st
EOF
  smb="$(awk -v b="${sb:-0}" 'BEGIN{printf "%.1f", b/1048576}')"
  printf '{"dev":"%s","qdisc":"%s","htb":%s,"clsact":%s,"dropped":%s,"overlimits":%s,"sent_mb":%s}' "$d" "$qtype" "$htb_r" "$cls" "${sd:-0}" "${so:-0}" "$smb"
}

json_esc() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

do_status() {
  local m adap cr wp ipm ap sr cells wj cj="" d first=1 profs="" astate=""
  m="$(get_mode)"; adap="$(get_adaptive)"; cr="$(get_cell_rate)"
  wp="$(is_pid_match "$RUN/watch.pid" "watch_link.sh")"; [ -z "$wp" ] && wp=0
  ipm="$(is_pid_match "$RUN/ipmon.pid" "monitor")"; [ -z "$ipm" ] && ipm=0
  ap="$(is_pid_match "$RUN/adaptive.pid" "adaptive.sh")"; [ -z "$ap" ] && ap=0
  CUR_SSID=""; CUR_BSSID=""; CUR_BAND="unk"; CUR_FREQ=0
  get_cur_wifi_info || true
  sr=""; [ -n "$CUR_BSSID" ] && sr="$(lookup_bssid_rate "$CUR_BSSID" "$CUR_BAND" 2>/dev/null || true)"
  wj="$(iface_json wlan0)"; [ -z "$wj" ] && wj="null"
  cells="$(detect_cell_ifaces)"
  for d in $cells; do
    [ "$first" = "0" ] && cj="$cj,"
    cj="$cj$(iface_json "$d")"; first=0
  done
  [ "$first" = "1" ] && [ -d /sys/class/net/rmnet_data0 ] && cj="$(iface_json rmnet_data0)"
  if [ -r "$PROFILES" ]; then
    profs="$(awk -F'\t' 'NF>=3{s=(NF>=4?$4:""); gsub(/\\/,"\\\\",s); gsub(/"/,"\\\"",s); printf "%s{\"rate\":%s,\"bssid\":\"%s\",\"band\":\"%s\",\"ssid\":\"%s\"}",(n++?",":""),$1,$2,$3,s}' "$PROFILES")"
  fi
  [ -r "$RUN/adaptive_state" ] && read -r astate < "$RUN/adaptive_state" 2>/dev/null
  audit_read_stats
  printf '{"ver":"%s","mode":"%s","adaptive":"%s","cell_rate":"%s","watch_pid":%s,"ipmon_pid":%s,"adapt_pid":%s,"adapt_state":"%s","ssid":"%s","bssid":"%s","band":"%s","freq":%s,"ssid_rate":"%s","wlan0":%s,"cell":[%s],"profiles":[%s],"audit":{"ok":%s,"flat":%s,"revert":%s,"expand":%s,"sessions":%s,"hi":%s}}\n' \
    "$VER" "$m" "$adap" "$cr" "$wp" "$ipm" "$ap" "$(json_esc "$astate")" "$(json_esc "$CUR_SSID")" "$CUR_BSSID" "$CUR_BAND" "$CUR_FREQ" "$sr" "$wj" "$cj" "$profs" "$A_OK" "$A_FLAT" "$A_REV" "$A_EXP" "$A_SESS" "$A_HI"
}

do_report() {
  local m adap cr wp ap sr cells d astate="" wr_cur cr_cur st sb sp sd so smb
  m="$(get_mode)"; adap="$(get_adaptive)"; cr="$(get_cell_rate)"
  wp="$(is_pid_match "$RUN/watch.pid" "watch_link.sh")"
  ap="$(is_pid_match "$RUN/adaptive.pid" "adaptive.sh")"
  CUR_SSID=""; CUR_BSSID=""; CUR_BAND="unk"; CUR_FREQ=0
  get_cur_wifi_info || true
  sr=""; [ -n "$CUR_BSSID" ] && sr="$(lookup_bssid_rate "$CUR_BSSID" "$CUR_BAND" 2>/dev/null || true)"
  [ -r "$RUN/adaptive_state" ] && read -r astate < "$RUN/adaptive_state" 2>/dev/null
  audit_read_stats
  echo "[1] 运行与感知:"
  echo "  * 版本: $VER (双类 HTB+u32+FQ 底座 · 仅管上行 TX · 0 sysctl 改动)"
  echo "  * 模式: $m | 蜂窝预设: $cr | 自适应实验开关: $adap"
  if [ -n "$CUR_BSSID" ]; then
    echo "  * Wi-Fi: ${CUR_SSID:-?} [${CUR_BSSID} | ${CUR_BAND} ${CUR_FREQ}MHz]${sr:+ (已锁定 ${sr}Mbps)}"
  else
    echo "  * Wi-Fi: 未连接"
  fi
  echo "  * watch_link.sh: $([ -n "$wp" ] && echo "PID $wp" || echo '未运行') | adaptive.sh: $([ -n "$ap" ] && echo "PID $ap" || echo '关闭')"
  [ -n "$astate" ] && echo "  * 自适应状态: $astate"
  echo ""
  echo "[2] 接口队列:"
  wr_cur="$(cur_htb_rate wlan0)"; [ -n "$wr_cur" ] && wr_cur="${wr_cur}M" || wr_cur="off"
  if [ -d /sys/class/net/wlan0 ]; then
    st="$(tc_qdisc_stats wlan0)"; read -r sb sp sd so <<EOF
$st
EOF
    smb="$(awk -v b="${sb:-0}" 'BEGIN{printf "%.1f", b/1048576}')"
    echo "  * wlan0: $(qdisc_root_line wlan0) | htb=${wr_cur} | sent=${smb}MB ov=${so:-0} drop=${sd:-0} | clsact=$(clsact_count wlan0)"
  fi
  cells="$(detect_cell_ifaces)"
  [ -z "$cells" ] && [ -d /sys/class/net/rmnet_data0 ] && cells="rmnet_data0"
  for d in $cells; do
    cr_cur="$(cur_htb_rate "$d")"; [ -n "$cr_cur" ] && cr_cur="${cr_cur}M" || cr_cur="off"
    st="$(tc_qdisc_stats "$d")"; read -r sb sp sd so <<EOF
$st
EOF
    smb="$(awk -v b="${sb:-0}" 'BEGIN{printf "%.1f", b/1048576}')"
    echo "  * $d: $(qdisc_root_line "$d") | htb=${cr_cur} | sent=${smb}MB ov=${so:-0} drop=${sd:-0} | clsact=$(clsact_count "$d")"
  done
  echo ""
  echo "[3] 优化效果审计 (零额外功耗 · 事件搭便车):"
  echo "  * 累计 HTB 会话: $A_SESS | 高优保护包: $A_HI | 降延迟生效: $A_OK | 持平: $A_FLAT | 扩容: $A_EXP | 止损回退: $A_REV"
}

case "$1" in
  start)
    acquire_lock || exit 0
    do_sync boot
    release_lock
    start_watcher
    start_adaptive
    ;;
  sync)
    acquire_lock || exit 0
    do_sync sync
    ;;
  stop|restore)
    stop_daemons
    acquire_lock || exit 0
    restore_all_ifaces
    echo "0" > "$RUN/wlan_pinned"
    echo "0" > "$RUN/cell_pinned"
    echo "0" > "$RUN/wlan_htb_active"
    echo "0" > "$RUN/cell_htb_active"
    update_desc "observe" "" "" "off"
    log_ev "已停止全部监听并完整回滚原生 mq 0:"
    ;;
  stop_daemons|stop_watcher)
    stop_daemons
    ;;
  restart)
    stop_daemons
    acquire_lock || exit 0
    do_sync boot
    release_lock
    start_watcher
    start_adaptive
    ;;
  status)
    do_status
    ;;
  report)
    do_report
    ;;
  logs)
    echo "=== 优化效果审计日志 (最新 20 条) ==="
    [ -s "$AUDITF" ] && tail -n 20 "$AUDITF" || echo "(暂无 — HTB 会话结束或自适应调速后自动生成)"
    echo ""
    echo "=== 事件与自适应日志 (最新 20 条) ==="
    [ -s "$LOGF" ] && tail -n 20 "$LOGF" || echo "(暂无)"
    ;;
  set_mode)
    case "$2" in
      auto|observe)
        echo "$2" > "$RUN/mode"
        log_ev "模式切换 -> $2"
        if [ "$2" = "observe" ]; then
          stop_adaptive_only
          acquire_lock || exit 0
          do_sync boot
        else
          acquire_lock || exit 0
          do_sync boot
          release_lock
          start_watcher
          start_adaptive
        fi
        ;;
      *) echo "invalid mode"; exit 1 ;;
    esac
    ;;
  set_adaptive)
    case "$2" in
      on|off)
        echo "$2" > "$RUN/adaptive"
        log_ev "自适应实验开关 -> $2"
        if [ "$2" = "off" ]; then
          stop_adaptive_only
          acquire_lock || exit 0
          do_sync boot
        else
          acquire_lock || exit 0
          do_sync boot
          release_lock
          start_adaptive
        fi
        ;;
      *) echo "invalid adaptive"; exit 1 ;;
    esac
    ;;
  set_cell_rate)
    case "$2" in
      off)
        echo "off" > "$RUN/cell_rate"
        log_ev "蜂窝固定档位 -> off (原生)"
        ;;
      ''|*[!0-9]*) echo "invalid rate"; exit 1 ;;
      *)
        r="$2"; [ "$r" -lt 5 ] && r=5; [ "$r" -gt 300 ] && r=300
        echo "$r" > "$RUN/cell_rate"
        log_ev "蜂窝固定档位 -> ${r}Mbit"
        ;;
    esac
    acquire_lock || exit 0
    do_sync
    ;;
  save_wifi_profile|save_ssid_profile)
    case "$2" in ''|*[!0-9]*) echo "invalid rate"; exit 1 ;; esac
    get_cur_wifi_info || { echo "no_wifi"; exit 1; }
    [ -z "$CUR_BSSID" ] && { echo "no_bssid"; exit 1; }
    r="$2"; [ "$r" -lt 5 ] && r=5; [ "$r" -gt 500 ] && r=500
    save_bssid_profile "$r" "$CUR_BSSID" "$CUR_BAND" "$CUR_SSID"
    log_ev "已保存 Wi-Fi 档案: ${CUR_SSID:-?} [${CUR_BSSID}|${CUR_BAND}] -> ${r}Mbit"
    acquire_lock || exit 0
    do_sync
    ;;
  del_wifi_profile|del_ssid_profile)
    get_cur_wifi_info || { echo "no_wifi"; exit 1; }
    [ -z "$CUR_BSSID" ] && { echo "no_bssid"; exit 1; }
    del_bssid_profile "$CUR_BSSID" "$CUR_BAND"
    log_ev "已删除 Wi-Fi 档案: ${CUR_SSID:-?} [${CUR_BSSID}|${CUR_BAND}]"
    acquire_lock || exit 0
    do_sync
    ;;
  calibrate)
    case "$2" in
      wifi|cell)
        acquire_lock || exit 1
        calibrate_dev "$2"
        ;;
      *) echo "usage: calibrate {wifi|cell}"; exit 1 ;;
    esac
    ;;
  *)
    echo "usage: qspeed.sh {start|stop|restore|restart|sync|status|report|logs|set_mode|set_adaptive|set_cell_rate|save_wifi_profile|del_wifi_profile|calibrate}"
    exit 1
    ;;
esac
exit 0
