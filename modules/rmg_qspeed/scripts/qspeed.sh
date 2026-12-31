#!/system/bin/sh
# RMG FlowPacer — 双类 HTB+u32+FQ 塑形底座（BSSID/SSID+频段档案 + 零功耗 hi_pkt 审计 + 双并发 Wi-Fi 校准）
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

umask 0022
MODDIR="${0%/*}/.."
case "$MODDIR" in
  */scripts/..) MODDIR="${MODDIR%/scripts/..}" ;;
esac
[ -f "$MODDIR/module.prop" ] || MODDIR="/data/adb/modules/rmg_qspeed"
. "$MODDIR/scripts/qspeed_lib.sh"

VER="${QSP_VER:-}"
if [ -z "$VER" ]; then
  VER="$(grep '^version=' "$MODDIR/module.prop" 2>/dev/null | head -n 1 | cut -d= -f2)"
fi
VER="${VER:-v0.4.1}"

# 防御性兜底：若 qspeed_lib.sh 尚未提供新契约函数则临时补齐（正常由 qspeed_lib.sh 提供）
if ! type kill_verified >/dev/null 2>&1; then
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
fi
if ! type tc_fq_leaf_drops >/dev/null 2>&1; then
  tc_fq_leaf_drops() { echo "0 0"; }
fi
if ! type roam_bump >/dev/null 2>&1; then
  roam_bump() {
    local c=0
    [ -r "$RUN/roam_count" ] && read -r c < "$RUN/roam_count" 2>/dev/null
    case "$c" in ''|*[!0-9]*) c=0 ;; esac
    c=$(( c + 1 ))
    printf '%s\n' "$c" > "$RUN/roam_count.tmp.$$" 2>/dev/null && mv -f "$RUN/roam_count.tmp.$$" "$RUN/roam_count" 2>/dev/null
  }
fi
if ! type audit_reset >/dev/null 2>&1; then
  audit_reset() {
    printf '0 0 0 0 0 0\n' > "$AUDIT_STATS" 2>/dev/null
    printf '0\n' > "$RUN/roam_count" 2>/dev/null
    date '+%m-%d %H:%M' > "$RUN/audit_since" 2>/dev/null
    : > "$AUDITF" 2>/dev/null
    log_audit "AUDIT_RESET"
  }
fi

trap 'release_lock' EXIT INT TERM

CAL_SINKS="http://upload.qiniup.com/ http://up-z2.qiniup.com/ https://speed.cloudflare.com/__up"

# 读取当前 Wi-Fi：SSID / BSSID(小写) / band(2g|5g|6g|unk) / freq
get_cur_wifi_info() {
  local line=""
  CUR_SSID=""; CUR_BSSID=""; CUR_FREQ=0; CUR_BAND="unk"
  line="$(dumpsys wifi 2>/dev/null | grep -m1 'mWifiInfo SSID:')"
  [ -z "$line" ] && return 1
  CUR_SSID="$(printf '%s\n' "$line" | sed -n 's/.*mWifiInfo SSID: "\([^"]*\)".*/\1/p' | tr -d '\r\n\t')"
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

# 档案兼容解析：同时支持 TSV (rate\tbssid|ssid:<SSID>\tband\tlabel) 与 key=rate (bssid|band=rate / ssid:<SSID>|band=rate)
# 匹配顺序：先查精确 BSSID|band，未命中再查 ssid:<SSID>|band；结果写入 WIFI_RATE 与 WIFI_MATCH_SCOPE
lookup_wifi_profile() {
  local bssid="$1" band="$2" ssid="$3" out="" r="" sc=""
  WIFI_RATE=""
  WIFI_MATCH_SCOPE=""
  [ -r "$PROFILES" ] || return 1
  [ -n "$band" ] || return 1
  [ -n "$bssid" ] || [ -n "$ssid" ] || return 1
  out="$(AP_KEY="$(printf '%s' "$bssid" | tr 'A-F' 'a-f')|${band}" SSID_KEY="${ssid:+ssid:${ssid}|${band}}" awk '
    function parse_line(line,    i, idx, p, lhs, rate, id, band, label, n, f, k, sc) {
      sub(/\r$/, "", line)
      if (line == "" || substr(line, 1, 1) == "#") return 0
      if (index(line, "\t") > 0) {
        n = split(line, f, "\t")
        if (n < 3) return 0
        rate = f[1]; id = f[2]; band = f[3]; label = (n >= 4 ? f[4] : "")
      } else {
        idx = 0
        for (i = length(line); i >= 1; i--) if (substr(line, i, 1) == "=") { idx = i; break }
        if (idx <= 1) return 0
        lhs = substr(line, 1, idx - 1)
        rate = substr(line, idx + 1)
        p = 0
        for (i = length(lhs); i >= 1; i--) if (substr(lhs, i, 1) == "|") { p = i; break }
        if (p <= 1 || p >= length(lhs)) return 0
        id = substr(lhs, 1, p - 1)
        band = substr(lhs, p + 1)
        label = ""
      }
      if (rate !~ /^[0-9]+$/) return 0
      rate = rate + 0
      if (rate < 5 || rate > 500 || band == "") return 0
      if (substr(id, 1, 5) == "ssid:") {
        if (length(id) <= 5) return 0
        sc = "ssid"; k = id "|" band
      } else {
        if (id == "") return 0
        sc = "ap"; k = tolower(id) "|" band
      }
      P_RATE = rate; P_KEY = k; P_SCOPE = sc
      return 1
    }
    BEGIN { ap_k = ENVIRON["AP_KEY"]; ss_k = ENVIRON["SSID_KEY"]; ap_r = 0; ss_r = 0 }
    {
      if (!parse_line($0)) next
      if (P_SCOPE == "ap" && ap_k != "|" && P_KEY == ap_k) ap_r = P_RATE
      else if (P_SCOPE == "ssid" && ss_k != "" && P_KEY == ss_k) ss_r = P_RATE
    }
    END {
      if (ap_r > 0) printf "%d ap\n", ap_r
      else if (ss_r > 0) printf "%d ssid\n", ss_r
    }
  ' "$PROFILES" 2>/dev/null)"
  [ -z "$out" ] && return 1
  read -r r sc <<EOF
$out
EOF
  case "$r" in ''|*[!0-9]*) return 1 ;; esac
  [ "$r" -ge 5 ] && [ "$r" -le 500 ] || return 1
  WIFI_RATE="$r"
  WIFI_MATCH_SCOPE="$sc"
  return 0
}

# 将过滤掉指定 key 后的档案写入目标临时文件（供删除与原子更新共用）
_filter_profiles_without_key() {
  local raw_key="$1" out_file="$2" norm_key=""
  case "$raw_key" in
    ssid:*) norm_key="$raw_key" ;;
    *) norm_key="$(printf '%s' "$raw_key" | tr 'A-F' 'a-f')" ;;
  esac
  if [ ! -r "$PROFILES" ]; then
    : > "$out_file" 2>/dev/null
    return 0
  fi
  TARGET_KEY="$norm_key" awk '
    function line_key(line,    i, idx, p, lhs, rate, id, band, n, f) {
      sub(/\r$/, "", line)
      if (line == "" || substr(line, 1, 1) == "#") return ""
      if (index(line, "\t") > 0) {
        n = split(line, f, "\t")
        if (n < 3) return ""
        rate = f[1]; id = f[2]; band = f[3]
      } else {
        idx = 0
        for (i = length(line); i >= 1; i--) if (substr(line, i, 1) == "=") { idx = i; break }
        if (idx <= 1) return ""
        lhs = substr(line, 1, idx - 1)
        rate = substr(line, idx + 1)
        p = 0
        for (i = length(lhs); i >= 1; i--) if (substr(lhs, i, 1) == "|") { p = i; break }
        if (p <= 1 || p >= length(lhs)) return ""
        id = substr(lhs, 1, p - 1)
        band = substr(lhs, p + 1)
      }
      if (rate !~ /^[0-9]+$/ || band == "") return ""
      if (substr(id, 1, 5) == "ssid:") return id "|" band
      return tolower(id) "|" band
    }
    BEGIN { tk = ENVIRON["TARGET_KEY"] }
    {
      k = line_key($0)
      if (k != "" && k == tk) next
      print $0
    }
  ' "$PROFILES" > "$out_file" 2>/dev/null
}

# 按精确 key 删除任意档案（同时清理 TSV 与 key=rate 写法，原子替换）
del_profile_by_key() {
  local raw_key="$1" tmp="$PROFILES.tmp.$$"
  [ -r "$PROFILES" ] && [ -n "$raw_key" ] || return 0
  if _filter_profiles_without_key "$raw_key" "$tmp"; then
    mv -f "$tmp" "$PROFILES"
  else
    rm -f "$tmp" 2>/dev/null
    return 1
  fi
}

save_bssid_profile() {
  local rate="$1" bssid="$2" band="$3" ssid="$4" tmp="$PROFILES.tmp.$$"
  bssid="$(printf '%s' "$bssid" | tr 'A-F' 'a-f')"
  ssid="$(printf '%s' "$ssid" | tr -d '\r\n\t')"
  [ -n "$bssid" ] && [ -n "$band" ] || return 1
  if _filter_profiles_without_key "${bssid}|${band}" "$tmp" \
    && printf '%s\t%s\t%s\t%s\n' "$rate" "$bssid" "$band" "$ssid" >> "$tmp"; then
    mv -f "$tmp" "$PROFILES"
  else
    rm -f "$tmp" 2>/dev/null
    return 1
  fi
}

save_ssid_profile() {
  local rate="$1" ssid="$2" band="$3" tmp="$PROFILES.tmp.$$"
  ssid="$(printf '%s' "$ssid" | tr -d '\r\n\t')"
  [ -n "$ssid" ] && [ -n "$band" ] || return 1
  if _filter_profiles_without_key "ssid:${ssid}|${band}" "$tmp" \
    && printf '%s\tssid:%s\t%s\t%s\n' "$rate" "$ssid" "$band" "$ssid" >> "$tmp"; then
    mv -f "$tmp" "$PROFILES"
  else
    rm -f "$tmp" 2>/dev/null
    return 1
  fi
}

detect_cell_ifaces() {
  # 仅解析 CONNECTED 态、非 IMS 的 INTERNET 蜂窝 NetworkAgentInfo，数字序排序并优先对齐默认路由接口
  local raw="" def_dev="" d="" found=0
  raw="$(dumpsys connectivity 2>/dev/null | awk '
    /NetworkAgentInfo\{/ && /InterfaceName: rmnet_data[0-9]+/ && /Transports:.*CELLULAR/ && /Capabilities:.*INTERNET/ && !/Capabilities:[^]]*IMS/ && /(^|[^A-Z])CONNECTED([^A-Z]|$)/ {
      if (match($0, /InterfaceName: rmnet_data[0-9]+/)) {
        dev = substr($0, RSTART+15, RLENGTH-15)
        if (!seen[dev]++) {
          num = dev; sub(/^rmnet_data/, "", num)
          printf "%06d %s\n", num+0, dev
        }
      }
    }
  ' | sort -n | awk '{print $2}')"
  [ -z "$raw" ] && return 0
  def_dev="$($IP_BIN route show default 2>/dev/null | awk '/rmnet_data[0-9]+/{for(i=1;i<=NF;i++) if($i=="dev" && i+1<=NF){print $(i+1); exit}}')"
  if [ -z "$def_dev" ]; then
    def_dev="$($IP_BIN route get 223.5.5.5 2>/dev/null | awk '/rmnet_data[0-9]+/{for(i=1;i<=NF;i++) if($i=="dev" && i+1<=NF){print $(i+1); exit}}')"
  fi
  if [ -n "$def_dev" ]; then
    for d in $raw; do
      [ "$d" = "$def_dev" ] && found=1 && break
    done
    if [ "$found" = "1" ]; then
      echo "$def_dev"
      for d in $raw; do
        [ "$d" = "$def_dev" ] || echo "$d"
      done
      return 0
    fi
  fi
  printf '%s\n' "$raw"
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
    desc="RMG FlowPacer ${VER} [只读观测]：已还原原生 mq 0:，未开启塑形。"
  else
    desc="RMG FlowPacer ${VER} [HTB双类+u32+FQ]：Wi-Fi=${wdesc} | 蜂窝=${cdesc} | 自适应=${adap} | 保护 clsact 与 IMS。"
  fi
  KSU_MODULE=rmg_qspeed "$KSUD_BIN" module config set --temp override.description "$desc" >/dev/null 2>&1 || true
}

do_sync() {
  local caller="${1:-sync}" m adap cr sr="" sc="" cells first_cell="" d gw wdesc="原生" cdesc="原生" _ssrc="" w_state="down"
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

  # Wi-Fi: 优先 BSSID|band 精确匹配，未命中回退 ssid:<SSID>|band 通配档案
  CUR_SSID=""; CUR_BSSID=""; CUR_BAND="unk"; CUR_FREQ=0
  if [ -d /sys/class/net/wlan0 ] && iface_is_up wlan0; then
    echo "1" > "$RUN/wlan_up"
    gw="$($IP_BIN route show table wlan0 2>/dev/null | awk '/^default/{print $3; exit}')"
    [ -z "$gw" ] && gw="$($IP_BIN route 2>/dev/null | awk '/^default.*wlan0/{print $3; exit}')"
    printf '%s\n' "$gw" > "$RUN/wlan_gw.tmp.$$" 2>/dev/null && mv -f "$RUN/wlan_gw.tmp.$$" "$RUN/wlan_gw" 2>/dev/null
    get_cur_wifi_info || true
    printf '%s|%s|%s\n' "$CUR_BSSID" "$CUR_BAND" "$CUR_SSID" > "$RUN/wlan_meta.tmp.$$" 2>/dev/null && mv -f "$RUN/wlan_meta.tmp.$$" "$RUN/wlan_meta" 2>/dev/null
    [ -n "$CUR_BSSID" ] || [ -n "$CUR_SSID" ] && w_state="up"
    if lookup_wifi_profile "$CUR_BSSID" "$CUR_BAND" "$CUR_SSID"; then
      sr="$WIFI_RATE"
      sc="$WIFI_MATCH_SCOPE"
    fi
    if [ -n "$sr" ]; then
      echo "1" > "$RUN/wlan_pinned"
      if apply_htb_fq wlan0 "$sr" "wifi_profile"; then
        echo "1" > "$RUN/wlan_htb_active"
        if [ "$sc" = "ssid" ]; then
          wdesc="${sr}M(${CUR_BAND}*)"
        else
          wdesc="${sr}M(${CUR_BAND})"
        fi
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

  # 蜂窝: 仅处理 CONNECTED + INTERNET 且非 IMS 的在线 rmnet_data*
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

  # 巡检清理已切走或失效的旧蜂窝口会话（补记 SESS_END、回原生并清除孤儿 htb_sess_*）
  local _sf _od _in_cells
  for _sf in "$RUN"/htb_sess_rmnet_data*; do
    [ -e "$_sf" ] || continue
    _od="${_sf##*/htb_sess_}"
    _in_cells=0
    for d in $cells; do
      [ "$d" = "$_od" ] && _in_cells=1 && break
    done
    if [ "$_in_cells" = "0" ]; then
      if [ ! -d "/sys/class/net/$_od" ] || ! iface_is_up "$_od" || [ -n "$first_cell" ]; then
        [ -d "/sys/class/net/$_od" ] && restore_iface "$_od"
        rm -f "$_sf" 2>/dev/null
      fi
    fi
  done

  # 逻辑签名去重（不含 BSSID）：仅记录至 events.log，保持 audit.log 100% 纯净存放有效审计事件
  local c_sig="${first_cell:-none}:${cdesc}" _lsig="" _old_lsig="" _old_bssid="" _ap_dead=""
  if [ "$w_state" = "up" ]; then
    _lsig="w=${w_state}:${CUR_SSID:-?}|${CUR_BAND}:${wdesc};c=${c_sig}"
  else
    _lsig="w=down;c=${c_sig}"
  fi
  [ -r "$RUN/last_net_sig" ] && IFS= read -r _old_lsig < "$RUN/last_net_sig" 2>/dev/null
  [ -r "$RUN/last_bssid" ] && IFS= read -r _old_bssid < "$RUN/last_bssid" 2>/dev/null
  if [ "$_lsig" != "$_old_lsig" ]; then
    printf '%s\n' "$_lsig" > "$RUN/last_net_sig" 2>/dev/null
    printf '%s\n' "$CUR_BSSID" > "$RUN/last_bssid" 2>/dev/null
    log_ev "NET_CHG ${_lsig}${CUR_BSSID:+ ap=${CUR_BSSID}}"
  elif [ -n "$CUR_BSSID" ] && [ -n "$_old_bssid" ] && [ "$CUR_BSSID" != "$_old_bssid" ]; then
    # 同 SSID/频段/塑形策略下多 AP 漫游：不进 audit.log，累加 roam_count 并对 events.log 做 5 分钟合并节流
    printf '%s\n' "$CUR_BSSID" > "$RUN/last_bssid" 2>/dev/null
    roam_bump
    local _now _rl_ts=0 _rl_sup=0 _rl_key="" _rkey="${CUR_SSID:-?}|${CUR_BAND}"
    _now="$(uptime_s)"
    if [ -r "$RUN/last_roam_log" ]; then
      IFS='|' read -r _rl_ts _rl_sup _rl_key < "$RUN/last_roam_log" 2>/dev/null
    fi
    case "$_rl_ts" in ''|*[!0-9]*) _rl_ts=0 ;; esac
    case "$_rl_sup" in ''|*[!0-9]*) _rl_sup=0 ;; esac
    if [ "$_rl_key" = "$_rkey" ] && [ $(( _now - _rl_ts )) -lt 300 ]; then
      _rl_sup=$(( _rl_sup + 1 ))
      printf '%s|%s|%s\n' "$_rl_ts" "$_rl_sup" "$_rkey" > "$RUN/last_roam_log" 2>/dev/null
    else
      local _mtag=""
      [ "$_rl_sup" -gt 0 ] && _mtag=" (+${_rl_sup} merged)"
      log_ev "ROAM ${_rkey} ${_old_bssid}->${CUR_BSSID}${_mtag}"
      printf '%s|0|%s\n' "$_now" "$_rkey" > "$RUN/last_roam_log" 2>/dev/null
    fi
  elif [ -n "$CUR_BSSID" ] && [ -z "$_old_bssid" ]; then
    printf '%s\n' "$CUR_BSSID" > "$RUN/last_bssid" 2>/dev/null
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
  qsp_alive_pidfile "$1" "$2"
}

stop_daemons() {
  local p pair pat
  for pair in "ipmon.pid:monitor" "watch.pid:watch_link.sh" "adaptive.pid:adaptive.sh"; do
    pat="${pair#*:}"
    p="$(is_pid_match "$RUN/${pair%%:*}" "$pat")"
    [ -n "$p" ] && kill_verified "$p" "$pat"
    rm -f "$RUN/${pair%%:*}" 2>/dev/null
  done
  for _sc in "watch_link.sh" "adaptive.sh"; do
    qsp_kill_verified_script "$_sc"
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
  qsp_kill_verified_script "adaptive.sh"
}

_CAL_DEV=""
_CAL_PREV_CAP=""
_CAL_ACTIVE=0
_CAL_PIDS=""

_cal_cleanup() {
  local _p
  for _p in $_CAL_PIDS; do
    [ -n "$_p" ] && kill "$_p" 2>/dev/null || true
  done
  if [ "$_CAL_ACTIVE" = "1" ] && [ -n "$_CAL_DEV" ]; then
    if [ -n "$_CAL_PREV_CAP" ]; then
      apply_htb_fq "$_CAL_DEV" "$_CAL_PREV_CAP" "calibrate_abort_restore" >/dev/null 2>&1 || true
    else
      restore_iface "$_CAL_DEV" >/dev/null 2>&1 || true
    fi
    _CAL_ACTIVE=0
  fi
  release_lock
}

_pick_cal_sink() {
  local dev="$1" u code=""
  for u in $CAL_SINKS; do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 -m 3 --interface "$dev" "$u" 2>/dev/null)"
    case "$code" in
      [1-5][0-9][0-9]) echo "$u"; return 0 ;;
    esac
  done
  return 1
}

calibrate_dev() {
  local kind="$1" dev="" prev_cap="" sink="" t0 t1 b0 b1 dt_cs db mbps cap warn_vpn="" max_c=500 _st_n=1
  if [ "$kind" = "wifi" ]; then
    dev="wlan0"
    iface_is_up "$dev" || { echo "FAIL: wlan0 未连接"; return 1; }
    get_cur_wifi_info || { echo "FAIL: 无法读取当前 Wi-Fi BSSID"; return 1; }
    [ -n "$CUR_BSSID" ] || { echo "FAIL: 当前 BSSID 无效"; return 1; }
    $IP_BIN -br link show tun0 >/dev/null 2>&1 && warn_vpn=" (注意: 检测到 tun0，测速绑定 wlan0 直连)"
  else
    dev="$(detect_cell_ifaces | head -n 1)"
    [ -z "$dev" ] && { echo "FAIL: 无可用蜂窝数据接口"; return 1; }
    iface_is_up "$dev" || { echo "FAIL: $dev 未就绪"; return 1; }
    max_c=300
  fi

  # 删除原 qdisc 前先校验测速目标可达性，不可达时零扰动退出
  sink="$(_pick_cal_sink "$dev")"
  if [ -z "$sink" ]; then
    log_ev "测速中止: $dev 测速目标均不可达，保持原队列"
    log_audit "CAL_FAIL $dev unreachable restored=kept"
    echo "FAIL: $dev 测速目标均不可达（请检查联网或门户认证），已保持原状"
    return 1
  fi

  # 测速前备份原限速并安装局部异常恢复 trap，确保意外中断时自动恢复 prev_cap
  prev_cap="$(cur_htb_rate "$dev")"
  _CAL_DEV="$dev"
  _CAL_PREV_CAP="$prev_cap"
  _CAL_PIDS=""
  _CAL_ACTIVE=1
  trap '_cal_cleanup' EXIT INT TERM

  $TC_BIN qdisc del dev "$dev" root 2>/dev/null

  b0=$(cat "/sys/class/net/$dev/statistics/tx_bytes" 2>/dev/null || echo 0)
  t0=$(uptime_cs)
  if [ "$kind" = "wifi" ]; then
    local _p1 _p2
    _st_n=2
    head -c 100000000 /dev/zero | curl -s -o /dev/null --connect-timeout 2 -m 4 --interface "$dev" -X POST --data-binary @- "$sink" >/dev/null 2>&1 &
    _p1=$!
    head -c 100000000 /dev/zero | curl -s -o /dev/null --connect-timeout 2 -m 4 --interface "$dev" -X POST --data-binary @- "$sink" >/dev/null 2>&1 &
    _p2=$!
    _CAL_PIDS="$_p1 $_p2"
    wait "$_p1" "$_p2" 2>/dev/null
    _CAL_PIDS=""
  else
    _st_n=1
    head -c 45000000 /dev/zero | curl -s -o /dev/null --connect-timeout 2 -m 4 --interface "$dev" -X POST --data-binary @- "$sink" >/dev/null 2>&1
  fi
  t1=$(uptime_cs)
  b1=$(cat "/sys/class/net/$dev/statistics/tx_bytes" 2>/dev/null || echo 0)

  dt_cs=$(( t1 - t0 )); [ "$dt_cs" -lt 20 ] && dt_cs=20
  db=$(( b1 - b0 )); [ "$db" -lt 0 ] && db=0
  mbps="$(awk -v b="$db" -v t="$dt_cs" 'BEGIN{printf "%d", b*8/(t*10000)}')"

  if [ "$mbps" -lt 5 ]; then
    [ -n "$prev_cap" ] && apply_htb_fq "$dev" "$prev_cap" "calibrate_rollback" >/dev/null 2>&1
    _CAL_ACTIVE=0
    trap 'release_lock' EXIT INT TERM
    log_ev "测速无效/过低: $dev ${mbps}Mbps (${dt_cs}cs, streams=${_st_n})，已恢复原状(${prev_cap:-原生})"
    log_audit "CAL_FAIL $dev ${mbps}Mbps dt=${dt_cs}cs streams=${_st_n} restored=${prev_cap:-native}"
    echo "WARN: $dev 实测仅 ${mbps}Mbps（过低或空口拥堵），已保持原状"
    return 1
  fi

  cap=$(( mbps * 85 / 100 ))
  [ "$cap" -lt 5 ] && cap=5
  [ "$cap" -gt "$max_c" ] && cap="$max_c"

  _CAL_ACTIVE=0
  trap 'release_lock' EXIT INT TERM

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

# JSON 字符串安全转义：转义 \ " \t \r \n 并剥离所有其他控制字符
json_esc() {
  printf '%s' "$1" | awk '
    BEGIN { ORS="" }
    {
      if (NR > 1) printf "\\n"
      gsub(/\\/, "\\\\")
      gsub(/"/, "\\\"")
      gsub(/\t/, "\\t")
      gsub(/\r/, "\\r")
      gsub(/[[:cntrl:]]/, "")
      print
    }'
}

# 单次 awk 读取 /proc/<pid>/stat 计算 self_s child_s up_s cpu_pct（零额外每进程 fork）
_proc_cpu_stats() {
  local p="$1" up_now="${2:-0}" out=""
  if [ -n "$p" ] && [ "$p" -gt 0 ] 2>/dev/null && [ -r "/proc/$p/stat" ]; then
    out="$(awk -v up="$up_now" '{
      sub(/^[0-9]+ \(.*\) /, "")
      self_s = ($12 + $13) / 100.0
      child_s = ($14 + $15) / 100.0
      st_s = int($20 / 100)
      dur = up - st_s
      if (dur < 1) dur = 1
      pct = (self_s + child_s) * 100.0 / dur
      printf "%.2f %.2f %d %.2f\n", self_s, child_s, dur, pct
    }' "/proc/$p/stat" 2>/dev/null)"
  fi
  if [ -n "$out" ]; then
    echo "$out"
  else
    echo "0.00 0.00 0 0.00"
  fi
}

_fmt_dur_short() {
  local s="${1:-0}"
  case "$s" in ''|*[!0-9]*) echo "0s"; return 0 ;; esac
  if [ "$s" -ge 3600 ]; then
    echo "$(( s / 3600 ))h"
  elif [ "$s" -ge 60 ]; then
    echo "$(( s / 60 ))m"
  else
    echo "${s}s"
  fi
}

# 统一读取 HTB 1:10/1:20 实时包数与去重丢包（Linux 5.15 sch_htb 已将叶 fq 丢包同步计入 class，取 max 消除 2x 虚报）
_iface_htb_class_io() {
  local d="$1" cst="" hb=0 hp=0 hd=0 lb=0 lp=0 ld=0 lq="" hfqd=0 lfqd=0
  HTB_HI_PKT=0; HTB_LO_PKT=0; HTB_HI_DROP=0; HTB_LO_DROP=0
  cst="$(tc_htb_class_stats "$d")"
  read -r hb hp hd lb lp ld <<EOF
$cst
EOF
  lq="$(tc_fq_leaf_drops "$d")"
  read -r hfqd lfqd <<EOF
$lq
EOF
  case "$hp" in ''|*[!0-9]*) hp=0 ;; esac
  case "$lp" in ''|*[!0-9]*) lp=0 ;; esac
  case "$hd" in ''|*[!0-9]*) hd=0 ;; esac
  case "$ld" in ''|*[!0-9]*) ld=0 ;; esac
  case "$hfqd" in ''|*[!0-9]*) hfqd=0 ;; esac
  case "$lfqd" in ''|*[!0-9]*) lfqd=0 ;; esac
  HTB_HI_PKT="$hp"
  HTB_LO_PKT="$lp"
  if [ "$hd" -ge "$hfqd" ]; then HTB_HI_DROP="$hd"; else HTB_HI_DROP="$hfqd"; fi
  if [ "$ld" -ge "$lfqd" ]; then HTB_LO_DROP="$ld"; else HTB_LO_DROP="$lfqd"; fi
}

# 按当前主链路判定 htb_reason（Wi-Fi 在线时优先按 wlan0 判定，不被后台蜂窝锁定覆盖）
_compute_htb_reason() {
  local m="$1" adap="$2" cr="$3" w_up="$4" w_htb="$5" c_htb="$6" sr="$7" first_cell="$8" ap="$9" a_note="${10}"
  local wp_pin="0" cp_pin="0"
  [ -r "$RUN/wlan_pinned" ] && read -r wp_pin < "$RUN/wlan_pinned" 2>/dev/null
  [ -r "$RUN/cell_pinned" ] && read -r cp_pin < "$RUN/cell_pinned" 2>/dev/null

  if [ "$m" = "observe" ]; then
    echo "observe_mode"
  elif [ "$w_up" = "1" ]; then
    if [ "${w_htb:-0}" -gt 0 ]; then
      if [ -n "$sr" ] || [ "$wp_pin" = "1" ]; then
        echo "profile_locked"
      else
        echo "adaptive_active"
      fi
    elif [ "$adap" = "on" ] && [ "${ap:-0}" -gt 0 ]; then
      case "$a_note" in
        sleep) echo "screen_off_sleep" ;;
        cooldown|abort_backoff|noisy_backoff) echo "cooldown" ;;
        *) echo "idle_low_tx" ;;
      esac
    else
      echo "no_profile_native"
    fi
  elif [ "${c_htb:-0}" -gt 0 ]; then
    if [ "$cr" != "off" ] || [ "$cp_pin" = "1" ]; then
      echo "cell_preset"
    else
      echo "adaptive_active"
    fi
  elif [ -z "$first_cell" ]; then
    echo "iface_down"
  elif [ "$adap" = "on" ] && [ "${ap:-0}" -gt 0 ]; then
    case "$a_note" in
      sleep) echo "screen_off_sleep" ;;
      cooldown|abort_backoff|noisy_backoff) echo "cooldown" ;;
      *) echo "idle_low_tx" ;;
    esac
  else
    echo "no_profile_native"
  fi
}

_htb_reason_cn() {
  local r="$1" cdrem="${2:-0}"
  case "$r" in
    profile_locked) echo "已介入塑形（Wi-Fi 档案锁定）" ;;
    cell_preset) echo "已介入塑形（蜂窝固定档位）" ;;
    adaptive_active) echo "已介入塑形（被动自适应控速）" ;;
    observe_mode) echo "只读观测模式（队列保持原生）" ;;
    screen_off_sleep) echo "待机休眠原生（息屏零采样）" ;;
    idle_low_tx) echo "空闲原生通过（上行低负载未触顶）" ;;
    cooldown)
      if [ "${cdrem:-0}" -gt 0 ]; then
        echo "冷却回退原生（保护期剩 ${cdrem}s）"
      else
        echo "冷却回退原生（保护期内暂不介入）"
      fi
      ;;
    no_profile_native) echo "透明原生通过（未匹配档案且自适应关闭）" ;;
    iface_down) echo "待机无活动数据链路" ;;
    *) echo "原生队列" ;;
  esac
}

iface_json() {
  local d="$1" root qtype htb_r cls st="" sb=0 sp=0 sd=0 so=0 smb="0.0"
  local hi_d=0 lo_d=0 hp=0 lp=0
  [ -d "/sys/class/net/$d" ] || return 0
  root="$(qdisc_root_line "$d")"
  qtype="$(echo "$root" | awk '{print $2":"$3}')"
  htb_r="$(cur_htb_rate "$d")"
  case "$htb_r" in ''|*[!0-9]*) htb_r=0 ;; esac
  cls="$(clsact_count "$d")"
  case "$cls" in ''|*[!0-9]*) cls=0 ;; esac
  st="$(tc_qdisc_stats "$d")"
  read -r sb sp sd so <<EOF
$st
EOF
  case "$sb" in ''|*[!0-9]*) sb=0 ;; esac
  case "$sd" in ''|*[!0-9]*) sd=0 ;; esac
  case "$so" in ''|*[!0-9]*) so=0 ;; esac
  smb="$(awk -v b="$sb" 'BEGIN{printf "%.1f", b/1048576}')"
  if [ "$htb_r" -gt 0 ]; then
    _iface_htb_class_io "$d"
    hp="$HTB_HI_PKT"; lp="$HTB_LO_PKT"; hi_d="$HTB_HI_DROP"; lo_d="$HTB_LO_DROP"
  fi
  printf '{"dev":"%s","qdisc":"%s","htb":%s,"clsact":%s,"dropped":%s,"overlimits":%s,"sent_mb":%s,"hi_drop":%s,"lo_drop":%s,"hi_pkt":%s,"lo_pkt":%s}' \
    "$(json_esc "$d")" "$(json_esc "$qtype")" "$htb_r" "$cls" "$sd" "$so" "$smb" "$hi_d" "$lo_d" "$hp" "$lp"
}

_profiles_json() {
  [ -r "$PROFILES" ] || return 0
  awk '
    function esc(s) {
      gsub(/\\/, "\\\\", s)
      gsub(/"/, "\\\"", s)
      gsub(/\t/, "\\t", s)
      gsub(/\r/, "\\r", s)
      gsub(/[[:cntrl:]]/, "", s)
      return s
    }
    {
      line = $0
      sub(/\r$/, "", line)
      if (line == "" || substr(line, 1, 1) == "#") next
      if (index(line, "\t") > 0) {
        nf = split(line, f, "\t")
        if (nf < 3) next
        rate = f[1]; id = f[2]; band = f[3]; lbl = (nf >= 4 ? f[4] : "")
      } else {
        idx = 0
        for (i = length(line); i >= 1; i--) if (substr(line, i, 1) == "=") { idx = i; break }
        if (idx <= 1) next
        lhs = substr(line, 1, idx - 1)
        rate = substr(line, idx + 1)
        p = 0
        for (i = length(lhs); i >= 1; i--) if (substr(lhs, i, 1) == "|") { p = i; break }
        if (p <= 1 || p >= length(lhs)) next
        id = substr(lhs, 1, p - 1)
        band = substr(lhs, p + 1)
        lbl = ""
      }
      if (rate !~ /^[0-9]+$/) next
      rate = rate + 0
      if (rate < 5 || rate > 500 || band == "") next
      if (substr(id, 1, 5) == "ssid:") {
        ss = substr(id, 6)
        if (ss == "") next
        sc = "ssid"; key = "ssid:" ss "|" band; bssid = ""
        if (lbl == "") lbl = ss
      } else {
        if (id == "") next
        sc = "ap"; bssid = tolower(id); key = bssid "|" band; ss = lbl
        if (lbl == "") lbl = bssid
      }
      printf "%s{\"key\":\"%s\",\"label\":\"%s\",\"band\":\"%s\",\"rate\":%d,\"scope\":\"%s\",\"bssid\":\"%s\",\"ssid\":\"%s\"}", \
        (n++ ? "," : ""), esc(key), esc(lbl), esc(band), rate, sc, esc(bssid), esc(ss)
    }
  ' "$PROFILES" 2>/dev/null
}

_read_adaptive_fields() {
  A_STATE_RAW=""; A_DEV=""; A_MBPS=0; A_CAP=0; A_BASE=-1; A_NOTE=""; A_CDREM=0
  if [ -r "$RUN/adaptive_state" ]; then
    IFS= read -r A_STATE_RAW < "$RUN/adaptive_state" 2>/dev/null
    read -r A_DEV A_MBPS A_CAP A_BASE A_NOTE A_CDREM <<EOF
$A_STATE_RAW
EOF
  fi
  case "$A_CDREM" in ''|*[!0-9]*) A_CDREM=0 ;; esac
}

_read_meta_extras() {
  LAST_SESS_VAL=""; AUDIT_SINCE_VAL=""; ROAM_CNT_VAL=0
  if [ -r "$RUN/last_session" ]; then
    IFS= read -r LAST_SESS_VAL < "$RUN/last_session" 2>/dev/null
  fi
  if [ -z "$LAST_SESS_VAL" ] && [ -s "$AUDITF" ]; then
    LAST_SESS_VAL="$(grep 'SESS_END ' "$AUDITF" 2>/dev/null | tail -n 1)"
  fi
  if [ -r "$RUN/audit_since" ]; then
    IFS= read -r AUDIT_SINCE_VAL < "$RUN/audit_since" 2>/dev/null
  fi
  if [ -r "$RUN/roam_count" ]; then
    read -r ROAM_CNT_VAL < "$RUN/roam_count" 2>/dev/null
  fi
  case "$ROAM_CNT_VAL" in ''|*[!0-9]*) ROAM_CNT_VAL=0 ;; esac
}

do_status() {
  local m adap cr wp ipm ap sr="" sc="" cells first_cell="" wj cj="" d first=1 profs=""
  local w_up=0 w_htb=0 c_htb=0 tmp_r="" reason="" cdrem=0 up_now=0 primary_link="none" cell_standby=0
  local wcpu_s="0.00" wcpu_c="0.00" wup_s=0 wpct="0.00"
  local acpu_s="0.00" acpu_c="0.00" aup_s=0 apct="0.00"
  m="$(get_mode)"; adap="$(get_adaptive)"; cr="$(get_cell_rate)"
  wp="$(is_pid_match "$RUN/watch.pid" "watch_link.sh")"; case "$wp" in ''|*[!0-9]*) wp=0 ;; esac
  ipm="$(is_pid_match "$RUN/ipmon.pid" "monitor")"; case "$ipm" in ''|*[!0-9]*) ipm=0 ;; esac
  ap="$(is_pid_match "$RUN/adaptive.pid" "adaptive.sh")"; case "$ap" in ''|*[!0-9]*) ap=0 ;; esac

  up_now="$(uptime_s)"
  read -r wcpu_s wcpu_c wup_s wpct <<EOF
$(_proc_cpu_stats "$wp" "$up_now")
EOF
  read -r acpu_s acpu_c aup_s apct <<EOF
$(_proc_cpu_stats "$ap" "$up_now")
EOF

  CUR_SSID=""; CUR_BSSID=""; CUR_BAND="unk"; CUR_FREQ=0
  if [ -d /sys/class/net/wlan0 ] && iface_is_up wlan0; then
    w_up=1
    get_cur_wifi_info || true
    if lookup_wifi_profile "$CUR_BSSID" "$CUR_BAND" "$CUR_SSID"; then
      sr="$WIFI_RATE"; sc="$WIFI_MATCH_SCOPE"
    fi
    w_htb="$(cur_htb_rate wlan0)"; case "$w_htb" in ''|*[!0-9]*) w_htb=0 ;; esac
  fi
  wj="$(iface_json wlan0)"; [ -z "$wj" ] && wj="null"

  cells="$(detect_cell_ifaces)"
  for d in $cells; do
    if iface_is_up "$d"; then
      [ -z "$first_cell" ] && first_cell="$d"
      tmp_r="$(cur_htb_rate "$d")"; case "$tmp_r" in ''|*[!0-9]*) tmp_r=0 ;; esac
      [ "$tmp_r" -gt "$c_htb" ] && c_htb="$tmp_r"
    fi
    [ "$first" = "0" ] && cj="$cj,"
    cj="$cj$(iface_json "$d")"; first=0
  done
  [ "$first" = "1" ] && [ -d /sys/class/net/rmnet_data0 ] && cj="$(iface_json rmnet_data0)"

  if [ "$w_up" = "1" ]; then
    primary_link="wifi"
    [ "$c_htb" -gt 0 ] && cell_standby="$c_htb"
  elif [ -n "$first_cell" ]; then
    primary_link="cell"
  fi

  profs="$(_profiles_json)"
  _read_adaptive_fields
  _read_meta_extras
  reason="$(_compute_htb_reason "$m" "$adap" "$cr" "$w_up" "$w_htb" "$c_htb" "$sr" "$first_cell" "$ap" "$A_NOTE")"
  [ "$ap" -gt 0 ] && cdrem="$A_CDREM" || cdrem=0
  audit_read_stats

  printf '{"ver":"%s","mode":"%s","adaptive":"%s","cell_rate":"%s","primary_link":"%s","cell_standby_htb":%s,"htb_reason":"%s","cooldown_rem":%s,"watch_pid":%s,"ipmon_pid":%s,"adapt_pid":%s,"adapt_state":"%s","daemons":{"watch_cpu_s":%s,"watch_child_cpu_s":%s,"watch_up_s":%s,"watch_cpu_pct":%s,"adapt_cpu_s":%s,"adapt_child_cpu_s":%s,"adapt_up_s":%s,"adapt_cpu_pct":%s},"ssid":"%s","bssid":"%s","band":"%s","freq":%s,"ssid_rate":"%s","wifi_match_scope":"%s","wlan0":%s,"cell":[%s],"profiles":[%s],"last_session":"%s","audit_since":"%s","roam_count":%s,"audit":{"ok":%s,"flat":%s,"revert":%s,"expand":%s,"sessions":%s,"hi":%s}}\n' \
    "$(json_esc "$VER")" "$m" "$adap" "$cr" "$primary_link" "$cell_standby" "$reason" "$cdrem" "$wp" "$ipm" "$ap" "$(json_esc "$A_STATE_RAW")" \
    "${wcpu_s:-0.00}" "${wcpu_c:-0.00}" "${wup_s:-0}" "${wpct:-0.00}" "${acpu_s:-0.00}" "${acpu_c:-0.00}" "${aup_s:-0}" "${apct:-0.00}" \
    "$(json_esc "$CUR_SSID")" "$(json_esc "$CUR_BSSID")" "$CUR_BAND" "${CUR_FREQ:-0}" "$sr" "$sc" \
    "$wj" "$cj" "$profs" "$(json_esc "$LAST_SESS_VAL")" "$(json_esc "$AUDIT_SINCE_VAL")" "$ROAM_CNT_VAL" \
    "$A_OK" "$A_FLAT" "$A_REV" "$A_EXP" "$A_SESS" "$A_HI"
}

do_summary() {
  local m adap cr wp ap sr="" cells first_cell="" d w_up=0 w_htb=0 c_htb=0 tmp_r="" reason="" cdrem=0 up_now=0
  local wcpu_s="0.00" wcpu_c="0.00" wup_s=0 wpct="0.00"
  local acpu_s="0.00" acpu_c="0.00" aup_s=0 apct="0.00"
  local tot_d=0 tot_hi_d=0 tot_lo_d=0 cls_ok="完好" st sb sp sd so verdict_line=""
  m="$(get_mode)"; adap="$(get_adaptive)"; cr="$(get_cell_rate)"
  wp="$(is_pid_match "$RUN/watch.pid" "watch_link.sh")"; case "$wp" in ''|*[!0-9]*) wp=0 ;; esac
  ap="$(is_pid_match "$RUN/adaptive.pid" "adaptive.sh")"; case "$ap" in ''|*[!0-9]*) ap=0 ;; esac
  up_now="$(uptime_s)"
  read -r wcpu_s wcpu_c wup_s wpct <<EOF
$(_proc_cpu_stats "$wp" "$up_now")
EOF
  read -r acpu_s acpu_c aup_s apct <<EOF
$(_proc_cpu_stats "$ap" "$up_now")
EOF

  CUR_SSID=""; CUR_BSSID=""; CUR_BAND="unk"; CUR_FREQ=0
  if [ -d /sys/class/net/wlan0 ] && iface_is_up wlan0; then
    w_up=1
    get_cur_wifi_info || true
    if lookup_wifi_profile "$CUR_BSSID" "$CUR_BAND" "$CUR_SSID"; then
      sr="$WIFI_RATE"
    fi
    w_htb="$(cur_htb_rate wlan0)"; case "$w_htb" in ''|*[!0-9]*) w_htb=0 ;; esac
  fi

  cells="$(detect_cell_ifaces)"
  for d in $cells; do
    if iface_is_up "$d"; then
      [ -z "$first_cell" ] && first_cell="$d"
      tmp_r="$(cur_htb_rate "$d")"; case "$tmp_r" in ''|*[!0-9]*) tmp_r=0 ;; esac
      [ "$tmp_r" -gt "$c_htb" ] && c_htb="$tmp_r"
    fi
  done

  for d in wlan0 $cells; do
    [ -d "/sys/class/net/$d" ] || continue
    st="$(tc_qdisc_stats "$d")"
    read -r sb sp sd so <<EOF
$st
EOF
    case "$sd" in ''|*[!0-9]*) sd=0 ;; esac
    tot_d=$(( tot_d + sd ))
    tmp_r="$(cur_htb_rate "$d")"
    if [ -n "$tmp_r" ] && [ "$tmp_r" -gt 0 ] 2>/dev/null; then
      _iface_htb_class_io "$d"
      tot_hi_d=$(( tot_hi_d + HTB_HI_DROP ))
      tot_lo_d=$(( tot_lo_d + HTB_LO_DROP ))
    fi
  done

  if [ -n "$first_cell" ] && [ "$(clsact_count "$first_cell")" -lt 1 ] 2>/dev/null; then
    cls_ok="注意(${first_cell}无clsact)"
  elif grep -q 'clsact changed' "$LOGF" 2>/dev/null; then
    cls_ok="历史有告警(请查事件)"
  fi

  _read_adaptive_fields
  reason="$(_compute_htb_reason "$m" "$adap" "$cr" "$w_up" "$w_htb" "$c_htb" "$sr" "$first_cell" "$ap" "$A_NOTE")"
  [ "$ap" -gt 0 ] && cdrem="$A_CDREM" || cdrem=0

  verdict_line="$(_htb_reason_cn "$reason" "$cdrem")"
  if [ "$w_up" = "1" ] && [ "$c_htb" -gt 0 ] && [ "$m" != "observe" ]; then
    if [ "$w_htb" -gt 0 ]; then
      verdict_line="主链路 Wi-Fi ${verdict_line} | 蜂窝 ${c_htb}M 同步就绪"
    else
      verdict_line="主链路 Wi-Fi ${verdict_line} | 蜂窝 ${c_htb}M 待命"
    fi
  fi

  echo "[结论] ${verdict_line} [reason=${reason}]"
  echo "[功耗] watch: $([ "$wp" -gt 0 ] && echo "PID $wp (${wpct}%/$(_fmt_dur_short "$wup_s"), ${wcpu_s}+${wcpu_c}s)" || echo '未运行') | adaptive: $([ "$ap" -gt 0 ] && echo "PID $ap (${apct}%/$(_fmt_dur_short "$aup_s"), ${acpu_s}+${acpu_c}s)" || echo '关闭(0开销)')"
  echo "[安全] 队列总丢包=${tot_d} (高优=${tot_hi_d} 普通=${tot_lo_d}) | clsact=${cls_ok} | tun0/swlan0/IMS=已避让"
}

do_report() {
  local m adap cr wp ap sr="" sc="" cells d wr_cur cr_cur st sb sp sd so smb
  local hi_d lo_d hi_p lo_p
  m="$(get_mode)"; adap="$(get_adaptive)"; cr="$(get_cell_rate)"
  wp="$(is_pid_match "$RUN/watch.pid" "watch_link.sh")"
  ap="$(is_pid_match "$RUN/adaptive.pid" "adaptive.sh")"
  CUR_SSID=""; CUR_BSSID=""; CUR_BAND="unk"; CUR_FREQ=0
  get_cur_wifi_info || true
  if lookup_wifi_profile "$CUR_BSSID" "$CUR_BAND" "$CUR_SSID"; then
    sr="$WIFI_RATE"; sc="$WIFI_MATCH_SCOPE"
  fi
  _read_adaptive_fields
  _read_meta_extras
  audit_read_stats
  echo "[1] 运行与感知:"
  echo "  * 版本: RMG FlowPacer $VER (双类 HTB+u32+FQ 底座 · 仅管上行 TX · 0 sysctl 改动)"
  echo "  * 模式: $m | 蜂窝预设: $cr | 自适应实验开关: $adap"
  if [ -n "$CUR_BSSID" ]; then
    echo "  * Wi-Fi: ${CUR_SSID:-?} [${CUR_BSSID} | ${CUR_BAND} ${CUR_FREQ}MHz]${sr:+ (已锁定 ${sr}Mbps/${sc})}"
  else
    echo "  * Wi-Fi: 未连接"
  fi
  echo "  * watch_link.sh: $([ -n "$wp" ] && echo "PID $wp" || echo '未运行') | adaptive.sh: $([ -n "$ap" ] && echo "PID $ap" || echo '关闭')"
  [ -n "$A_STATE_RAW" ] && echo "  * 自适应状态: $A_STATE_RAW"
  echo ""
  echo "[2] 接口队列:"
  wr_cur="$(cur_htb_rate wlan0)"
  if [ -d /sys/class/net/wlan0 ]; then
    st="$(tc_qdisc_stats wlan0)"; read -r sb sp sd so <<EOF
$st
EOF
    smb="$(awk -v b="${sb:-0}" 'BEGIN{printf "%.1f", b/1048576}')"
    hi_d=0; lo_d=0; hi_p=0; lo_p=0
    if [ -n "$wr_cur" ] && [ "$wr_cur" -gt 0 ] 2>/dev/null; then
      _iface_htb_class_io wlan0
      hi_p="$HTB_HI_PKT"; lo_p="$HTB_LO_PKT"; hi_d="$HTB_HI_DROP"; lo_d="$HTB_LO_DROP"
    fi
    echo "  * wlan0: $(qdisc_root_line wlan0) | htb=$([ -n "$wr_cur" ] && echo "${wr_cur}M" || echo 'off') | sent=${smb}MB ov=${so:-0} drop=${sd:-0}(hi=${hi_d} lo=${lo_d})$([ -n "$wr_cur" ] && echo " pkt=${hi_p}/${lo_p}") | clsact=$(clsact_count wlan0)"
  fi
  cells="$(detect_cell_ifaces)"
  [ -z "$cells" ] && [ -d /sys/class/net/rmnet_data0 ] && cells="rmnet_data0"
  for d in $cells; do
    cr_cur="$(cur_htb_rate "$d")"
    st="$(tc_qdisc_stats "$d")"; read -r sb sp sd so <<EOF
$st
EOF
    smb="$(awk -v b="${sb:-0}" 'BEGIN{printf "%.1f", b/1048576}')"
    hi_d=0; lo_d=0; hi_p=0; lo_p=0
    if [ -n "$cr_cur" ] && [ "$cr_cur" -gt 0 ] 2>/dev/null; then
      _iface_htb_class_io "$d"
      hi_p="$HTB_HI_PKT"; lo_p="$HTB_LO_PKT"; hi_d="$HTB_HI_DROP"; lo_d="$HTB_LO_DROP"
    fi
    echo "  * $d: $(qdisc_root_line "$d") | htb=$([ -n "$cr_cur" ] && echo "${cr_cur}M" || echo 'off') | sent=${smb}MB ov=${so:-0} drop=${sd:-0}(hi=${hi_d} lo=${lo_d})$([ -n "$cr_cur" ] && echo " pkt=${hi_p}/${lo_p}") | clsact=$(clsact_count "$d")"
  done
  echo ""
  echo "[3] 优化效果审计 (零额外功耗 · 统计自 ${AUDIT_SINCE_VAL:-启动以来} · AP漫游 ${ROAM_CNT_VAL} 次):"
  echo "  * 累计 HTB 会话: $A_SESS | 高优保护包: $A_HI | 降延迟生效: $A_OK | 持平: $A_FLAT | 扩容: $A_EXP | 止损回退: $A_REV"
  [ -n "$LAST_SESS_VAL" ] && echo "  * 最近会话: $LAST_SESS_VAL"
}

do_logs() {
  local sub="${1:-audit}" eff=""
  _read_meta_extras
  case "$sub" in
    audit)
      echo "=== 有效审计记录 (统计自 ${AUDIT_SINCE_VAL:-未知} | AP漫游 ${ROAM_CNT_VAL} 次) ==="
      if [ -s "$AUDITF" ]; then
        eff="$(grep -E 'SESS_END|AUDIT_|CAL_|WARN|ADAPT_EXIT' "$AUDITF" 2>/dev/null | tail -n 20)"
        [ -n "$eff" ] && printf '%s\n' "$eff" || echo "(暂无有效审计事件)"
      else
        echo "(暂无 — HTB 会话结束或自适应调速后自动生成)"
      fi
      echo ""
      echo "=== 最近事件日志 (最新 15 条) ==="
      [ -s "$LOGF" ] && tail -n 15 "$LOGF" || echo "(暂无)"
      ;;
    sess)
      echo "=== HTB 会话记录 (最新 20 条) ==="
      if [ -s "$AUDITF" ]; then
        eff="$(grep -E 'SESS_START|SESS_END|SESS_FAIL' "$AUDITF" 2>/dev/null | tail -n 20)"
        [ -n "$eff" ] && printf '%s\n' "$eff" || echo "(暂无会话记录)"
      else
        echo "(暂无会话记录)"
      fi
      ;;
    all)
      echo "=== 完整审计日志 (最新 30 条) ==="
      [ -s "$AUDITF" ] && tail -n 30 "$AUDITF" || echo "(暂无)"
      echo ""
      echo "=== 完整事件日志 (最新 30 条) ==="
      [ -s "$LOGF" ] && tail -n 30 "$LOGF" || echo "(暂无)"
      ;;
    *)
      echo "usage: logs [audit|sess|all]"
      return 1
      ;;
  esac
}

do_diag() {
  local tmb=0 tun_r="" swl_r="" ims_hit=0 d p_cnt=0
  _read_meta_extras
  audit_read_stats
  tmb="$(ls /data/tombstones/ 2>/dev/null | wc -l | tr -d ' ')"
  [ -d /sys/class/net/tun0 ] && tun_r="$(cur_htb_rate tun0)"
  [ -d /sys/class/net/swlan0 ] && swl_r="$(cur_htb_rate swlan0)"
  for d in /sys/class/net/rmnet_data*; do
    [ -d "$d" ] || continue
    d="${d##*/}"
    case "$d" in rmnet_data2|rmnet_data8) [ -n "$(cur_htb_rate "$d")" ] && ims_hit=$(( ims_hit + 1 )) ;; esac
  done
  [ -r "$PROFILES" ] && p_cnt="$(awk 'NF && $1 !~ /^#/{c++} END{print c+0}' "$PROFILES" 2>/dev/null)"
  case "$p_cnt" in ''|*[!0-9]*) p_cnt=0 ;; esac

  echo "=== RMG FlowPacer ${VER} 诊断摘要 ==="
  do_summary
  echo "配置: mode=$(get_mode) adaptive=$(get_adaptive) cell_rate=$(get_cell_rate) profiles=${p_cnt}"
  echo "隔离安全: tun0_htb=${tun_r:-none} swlan0_htb=${swl_r:-none} ims_htb_hits=${ims_hit} tombstones=${tmb:-0}"
  echo "审计统计: sess=${A_SESS} ok=${A_OK} flat=${A_FLAT} expand=${A_EXP} revert=${A_REV} hi_pkt=${A_HI} roam=${ROAM_CNT_VAL} since=${AUDIT_SINCE_VAL:-n/a}"
  echo "最近会话: ${LAST_SESS_VAL:-none}"
  echo "--- 队列状态 ---"
  local dev rline hr st sb sp sd so smb hi_d lo_d hi_p lo_p
  for dev in wlan0 $(detect_cell_ifaces); do
    [ -d "/sys/class/net/$dev" ] || continue
    rline="$(qdisc_root_line "$dev")"
    hr="$(cur_htb_rate "$dev")"
    st="$(tc_qdisc_stats "$dev")"; read -r sb sp sd so <<EOF
$st
EOF
    smb="$(awk -v b="${sb:-0}" 'BEGIN{printf "%.1f", b/1048576}')"
    hi_d=0; lo_d=0; hi_p=0; lo_p=0
    if [ -n "$hr" ] && [ "$hr" -gt 0 ] 2>/dev/null; then
      _iface_htb_class_io "$dev"
      hi_p="$HTB_HI_PKT"; lo_p="$HTB_LO_PKT"; hi_d="$HTB_HI_DROP"; lo_d="$HTB_LO_DROP"
    fi
    echo "  $dev: ${rline} | htb=${hr:-off} sent=${smb}MB ov=${so:-0} drop=${sd:-0} hi_d=${hi_d} lo_d=${lo_d}$([ -n "$hr" ] && echo " pkt=${hi_p}/${lo_p}") clsact=$(clsact_count "$dev")"
  done
  echo "--- 最近有效审计 (最多 5 条) ---"
  if [ -s "$AUDITF" ]; then
    grep -E 'SESS_END|AUDIT_|CAL_|WARN|ADAPT_EXIT' "$AUDITF" 2>/dev/null | tail -n 5 | sed 's/\([0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]:\)[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]\(:[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]\)/\1**:**\2/g; s/^/  /'
  else
    echo "  (无)"
  fi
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
  summary)
    do_summary
    ;;
  report)
    do_report
    ;;
  diag)
    do_diag
    ;;
  logs)
    do_logs "${2:-audit}"
    ;;
  reset_audit)
    audit_reset
    rm -f "$RUN/last_session" 2>/dev/null
    log_ev "已重置审计统计与漫游计数"
    echo "OK: 已清零审计统计与漫游计数（配置档案已保留）"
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
  save_wifi_profile)
    case "$2" in ''|*[!0-9]*) echo "invalid rate"; exit 1 ;; esac
    get_cur_wifi_info || { echo "no_wifi"; exit 1; }
    [ -z "$CUR_BSSID" ] && { echo "no_bssid"; exit 1; }
    r="$2"; [ "$r" -lt 5 ] && r=5; [ "$r" -gt 500 ] && r=500
    save_bssid_profile "$r" "$CUR_BSSID" "$CUR_BAND" "$CUR_SSID"
    log_ev "已保存 Wi-Fi 档案: ${CUR_SSID:-?} [${CUR_BSSID}|${CUR_BAND}] -> ${r}Mbit"
    acquire_lock || exit 0
    do_sync
    echo "OK: 已保存 AP 档案 ${CUR_SSID:-?} [${CUR_BSSID}|${CUR_BAND}] -> ${r}Mbps"
    ;;
  set_ssid_profile|save_ssid_profile)
    case "$2" in ''|*[!0-9]*) echo "invalid rate"; exit 1 ;; esac
    get_cur_wifi_info || { echo "no_wifi"; exit 1; }
    [ -z "$CUR_SSID" ] && { echo "no_ssid"; exit 1; }
    r="$2"; [ "$r" -lt 5 ] && r=5; [ "$r" -gt 500 ] && r=500
    save_ssid_profile "$r" "$CUR_SSID" "$CUR_BAND"
    log_ev "已保存 Wi-Fi 通配档案: ssid:${CUR_SSID}|${CUR_BAND} -> ${r}Mbit"
    acquire_lock || exit 0
    do_sync
    echo "OK: 已保存 SSID 通配档案 ${CUR_SSID} (${CUR_BAND}) -> ${r}Mbps"
    ;;
  del_wifi_profile|del_ssid_profile)
    if [ -n "${2:-}" ]; then
      del_profile_by_key "$2"
      log_ev "已删除 Wi-Fi 档案: $2"
      acquire_lock || exit 0
      do_sync
      echo "OK: 已删除档案 $2"
    else
      get_cur_wifi_info || { echo "no_wifi"; exit 1; }
      [ -z "$CUR_BSSID" ] && { echo "no_bssid"; exit 1; }
      del_profile_by_key "${CUR_BSSID}|${CUR_BAND}"
      log_ev "已删除 Wi-Fi 档案: ${CUR_SSID:-?} [${CUR_BSSID}|${CUR_BAND}]"
      acquire_lock || exit 0
      do_sync
      echo "OK: 已删除当前 AP 档案 ${CUR_SSID:-?} [${CUR_BSSID}|${CUR_BAND}]"
    fi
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
    echo "usage: qspeed.sh {start|stop|restore|restart|sync|status|summary|report|diag|logs|reset_audit|set_mode|set_adaptive|set_cell_rate|save_wifi_profile|set_ssid_profile|del_wifi_profile|calibrate}"
    exit 1
    ;;
esac
exit 0
