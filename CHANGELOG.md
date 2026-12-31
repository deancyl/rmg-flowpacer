# Changelog — RMG FlowPacer

> 所有历史版本说明均基于真实发布包与实机验证记录编写。内部模块 ID 暂保留 `rmg_qspeed` 以兼容无缝升级。

---

<!-- v0.4.1 (2026-12-31) -->
## RMG FlowPacer v0.4.1（内部代号 `rmg_qspeed`）

### 白话说明
这是一次基于 **6 天真机连续挂机审计（2026-12-25 ~ 2026-12-31，92.37 小时连续稳定运行）** 做的精细打磨与防坑升级版。在 `v0.4.0` 已将后台 CPU **砍掉 84.3%**（`1.82% → 0.285%`）的基础上，重点解决 6 个真实问题：

1. **丢包数字不再翻倍虚报**：统一改为精确去重口径，消除“总丢包 50（高优 38 / 普通 62）”的自相矛盾，还原真实的 `高优 19 / 普通 31`。
2. **根治热更新/重启时的潜在卡死黑洞**：实机捕获 Android `toybox tr` 直接读将死进程 `/proc/<pid>/cmdline` 时遇 `ESRCH` 陷入 99% CPU 死循环的底层坑，已改为 `cat | tr` 管道加前置 `kill -0` 判活，连跑 2 次 `restart` 秒级通过、零残留。
3. **长传大文件防锯齿腰斩 + 解除低速扩容卡死**：补齐限速触顶门控、单步最多降 `30%` 护栏、轻抖动 2 轮确认，并改千分位扩容门槛与分级加速爬坡。
4. **后台再省一波电**：外出锁死蜂窝固定档位（如 `15M`）且无待释放自适应 HTB 时直接跳过 `dumpsys power` 休眠 `30s`；亮屏空闲满 `60s` 后渐进退避 `10s → 15s → 20s`；热循环消除每轮 4 次 subshell fork。
5. **高优小包缓冲更稳 + 蜂窝比例微调**：`1:10` 叶队列扩至 `fq flow_limit 300p` 并在 `rate >= 10` 时给 `30%` 保底比例（如 `15M → 5M/10M`）。
6. **日志更干净、界面更好懂**：`audit.log` 移除 `NET_CHG` 噪声；自动清理切换遗留的孤儿 `htb_sess_*`；Wi-Fi 在线时按主链路判定并附带 `蜂窝 15M 待命` 副标；WebUI 补齐实时高优保护包数、守护 CPU%/时长、蜂窝自定义锁定徽章、`4s测速存85%` 文案与中文 `last_session` 摘要。

### 技术细节
- **`scripts/qspeed_lib.sh`**：`restore_iface()` 丢包改为 `max(class_drop, fq_leaf_drop)`；`qsp_matches_script()` 改为 `cat "/proc/$pid/cmdline" 2>/dev/null | tr '\0' '\n'` + `kill_verified()` 前置 `kill -0`；`apply_htb_fq()` 为 `1:10` 显式加 `fq flow_limit 300`（`1:20` 维持 `100p`），同速快路径校验 `flow_limit 300p` 实现无感原地重建；`htb_split_rates()` `rate >= 10` 时 `1:10` 给 `30%`；`restore_iface()` 在接口消失或已回原生时清理 `$RUN/htb_sess_${d}`。
- **`scripts/adaptive.sh`**：`is_pinned` 且无待释放 HTB 时跳过 `screen_on()` 休眠 `30s`；亮屏空闲 `10s → 15s → 20s` 退避；内联 `read` / 变量返回消除 4 次 subshell fork（保留权威 `dumpsys power | head -n 60`）；已限速收紧加 `tx_kbps >= cur_cap * 600` 门控与单步 `30%` 封顶护栏（移除与 `floor_cap` 冲突的 `target_cap < mbps`）；轻度抖动（`<= base + 50ms`）2 轮确认、重度 1 轮速降；扩容改 `tx_kbps >= cur_cap * 800` + `expand_streak`（`+15%/3M → +25%/5M → +35%/8M`）。
- **`scripts/qspeed.sh` / `action.sh` / `webroot/index.html`**：新增 `_iface_htb_class_io()` 统一 5 处 `max()` 丢包；`_compute_htb_reason()` 按主链路优先并新增 `primary_link` / `cell_standby_htb`；`do_sync()` 末尾巡检清理孤儿 `htb_sess_rmnet_data*` 并移除 `log_audit "NET_CHG ..."`；`_proc_cpu_stats()` 零额外 fork 产出 `*_up_s`/`*_cpu_pct`；WebUI `m_vip` 显示实时 `hi_pkt`/`lo_pkt` 与丢包、`d_tags` 显示 CPU% 与时长、`cell_lock_badge` 显示当前锁定档位、`m_last` 中文摘要胶囊、按钮修正为 `4s测速存85%`。
- **版本**：`module.prop` 升为 `v0.4.1`（`versionCode=8`，保留 `id=rmg_qspeed`）。

### 实测验证（`SM-S9180`）
- `ksud v3.3.2` 原生免重启热安装 `update=false`，配置与审计历史无损保留；`rmnet_data0` 原地重建为 `5M/10M` + `fq flow_limit 300p` + 13 条 `u32` + `clsact` 完好。
- 旧队列实测丢包立改 `50 (hi=19, lo=31)`；`primary_link="wifi"`、`htb_reason="idle_low_tx"`、`cell_standby_htb=15`；`htb_sess_rmnet_data7` 自动清除；`audit.log` `NET_CHG` 0 新增。
- 持续亮屏 `wlan0` 空闲 35.16s 总 CPU **`0.88%`**（较 `v0.4.0` 亮屏 `1.08%` 再降 **18.5%**）；连续 2 次 `qspeed.sh restart` 均 `RC=0`、`TR_PROC_COUNT=0`；同伴模块原 PID 零重启、`tombstones=64`（0 新增）、`SELinux=Enforcing`。

### 附件校验
- `rmg_qspeed-v0.4.1.zip`（42264 bytes）
- SHA256: `7402e80addfeb0f22acee886ca2057634ddf5dba6faf839574d45752d864b183`

---

<!-- v0.4.0 (2026-12-25) -->
## RMG FlowPacer v0.4.0（内部代号 `rmg_qspeed`）

### 白话说明
这是一次从「能用」迈向「省电、干净、看得懂」的全面升级版，重点解决 5 个真实挂机才暴露的痛点：

1. **揪出并根治自适应后台的隐性耗电黑洞**：旧版 `adaptive.sh` 表面看 CPU 很低，实际每 6s/30s 全量扫描 5,322 行 `dumpsys power` 电源日志，31 小时里子进程偷偷吃掉了 31 分钟 CPU（息屏也在持续消耗）。新版截断只读前 60 行（单次耗时从 `156~207ms` 降到 `60~75ms`，快 **2.5~3 倍**），加上零 fork 读写时间戳/流量与息屏 `30s → 60s → 120s` 退避，显著压低后台开销。
2. **告别企业多 AP Wi-Fi 漫游刷屏**：同 SSID 切 AP 不再疯狂往 `audit.log` 写 `NET_CHG` 把真实塑形记录挤掉；同时支持可选的 **`SSID+频段` 通配档案**，企业多 AP 环境不用逐台路由器测速保存。
3. **升级双类 VIP 高优车道与丢包真相**：IPv4 小包高优阈值从 `<64B` 放宽到 **`<128B`**（护住带 TS+SACK 选项的 TCP ACK），补齐 TCP `53`（DNS over TCP）和 `853`（DoT），并为 HTB 显式下发钳制后的 `quantum`；同时合并叶队列 `fq` 的真实丢包，不再出现“总丢包 2 但高优/低优都显示 0d”的口径矛盾。
4. **修好 WebUI 测速值一闪而逝 + 补齐实用工具**：操作/测速输出不再被紧随其后的自动刷新覆写；补齐并发防重入与 JSON 控制字符清洗；新增 **逐条删档、清空审计（不动档案）、一键复制脱敏诊断**，以及卡片【执行】顶部 3 秒看懂的 **`[结论]` / `[功耗]` / `[安全]`** 总览。
5. **全链路统一为 `RMG FlowPacer`**：模块展示名、动态描述、WebUI 与体检输出全部统一；内部 `id` 继续保留 `rmg_qspeed`，旧版直接覆盖/热安装无损迁移配置与审计历史。

### 技术细节
- **功耗与状态机加固（`scripts/adaptive.sh`）**：`screen_on()` 改为 `dumpsys power | head -n 60`（保留双字段权威判定）；`read_tx()` 改纯 mksh 零 fork 读 `tx_bytes`；息屏休眠 `30s → 60s → 120s` 退避、亮屏空闲 `10s`；`tx_kbps < 3000` 判空闲、`min_cap >= mbps` 防呆；空闲满 `15s` 再清止损态、`AUDIT_FLAT` 恶化缩至 `20s` 释放、`noisy_backoff` 双次确认、BSSID 漫游重置 `base_rtt`；`wlan0` 探针优先 `-I wlan0`（含 IPv6 回退）；`adaptive_state` 扩展为 6 列（含 `cooldown_rem`）。
- **并发锁、原子统计与双类 HTB/u32 升级（`scripts/qspeed_lib.sh`）**：导出 `QSP_VER`；`uptime_s()` 改纯 mksh 零 fork；下沉 `kill_verified`；`acquire_lock()` 写 `pid:starttime` 并自动清理残缺空锁目录；`audit_bump()` / `audit_reset()` / `roam_bump()` 走独立轻锁 `$RUN/audit.lock.d` + `tmp.$$` 原子替换；新增 `tc_fq_leaf_drops()` 并在 `restore_iface()` 合并叶 `fq` 丢包与写入 `$RUN/last_session`；`apply_htb_fq()` 对 `class add/change` 显式下发钳制 `quantum`（`1514..60000`），IPv4 `u32` 小包放宽至 `<128B`（`0x0000 0xff80`）并补 IPv4/IPv6 TCP `53`/`853`（共 **13 条 `u32`**，`ip`/`ipv6` `pref 1-4` 隔离，禁 UDP 443）。
- **守护与生命周期（`watch_link.sh` / `module.prop` / `service.sh` / `customize.sh` / `hotinstall.sh` / `uninstall.sh`）**：`watch_link.sh` 改用单调秒、稳定运行清零 `retry`、`cleanup()` 校验 `$$`；`module.prop` 统一 `RMG FlowPacer (HTB+FQ Shaper)`、`v0.4.0`（`versionCode=7`）并保留 `id=rmg_qspeed`；`customize.sh` 补齐 11 项状态/历史迁移；`uninstall.sh` 清理 `override.description`。
- **CLI、体检与 WebUI（`scripts/qspeed.sh` / `action.sh` / `webroot/index.html`）**：`audit.log` 逻辑签名去重并记录 `roam_count`（`events.log` 5 分钟节流）；支持 `ssid:<SSID>|band` 通配档与全原子写；新增 `set_ssid_profile`、`del_wifi_profile`、`reset_audit`、`summary`、`diag`（MAC 脱敏）、`logs [audit|sess|all]`；`detect_cell_ifaces()` 补 `CONNECTED` 过滤；`calibrate_dev()` 加可达性探测与异常恢复 trap；`json_esc()` 剥离控制字符；`status` 新增 `htb_reason`/`cooldown_rem`/`daemons`/`last_session`/`audit_since`/`roam_count`/`hi_drop`/`lo_drop`；`action.sh` 顶部 3 行总览且不再吞 `start` 报错；WebUI `refresh(quiet)` 防覆写、`busy` 入口防重入、逐条删档、清空审计、复制诊断、移动触控区 `>=40px` 与 `safe-area-inset-bottom`。

### 实测验证（`SM-S9180`）
- `ksud v3.3.2` 免重启热安装 `update=false`，配置与历史 `audit_stats=0 1 0 0 2 3978` 无损保留；`rmnet_data0` 45M 临时挂载 13 条 `u32` 全生效、`clsact 1->1`、干净回滚 `mq 0:`。
- `dumpsys power | head -n 60` 单次 **`60~75ms`**（旧版 `156~207ms`，提速 **2.5~3x**）；持续亮屏 `Awake` 35.25s 总 CPU **`1.08%`**（较旧版含息屏 31h 均值 `1.82%` 降 **41%**；息屏长期退避降耗待持续观察）。
- 与 `rmg_netguard` / `AdGuardHome` / `rmg_memtonic` 原 PID 全部存活零重启、`tombstones=64`（0 新增）、`SELinux=Enforcing`、网络连通 0% 丢包。

### 附件校验
- `rmg_qspeed-v0.4.0.zip`（39186 bytes）
- SHA256: `577124077a9226efbc529b698bde9a1f7936f4ebc1268b08d7a38b0f856fc5f2`

---

<!-- v0.3.1 (2026-12-24) -->
## RMG FlowPacer v0.3.1（内部代号 `rmg_qspeed`）

### 白话说明
一轮面向真实隔夜挂机复盘的可靠性修复版！重点修好了 4 个只有真机跑过夜才会暴露的问题：① **蜂窝接口偶尔被误判为空**（导致切回 4G/5G 时漏挂塑形）；② **升级热安装会丢掉 `audit.log` 历史审计记录**；③ **中途动态调速后，会话结束报告仍显示建树时的旧速率**；④ **清场脚本匹配兼容 Android `awk` 并提速 160 倍**（`18.1s → 0.11s`）。同时把自适应止损判断严格对齐 `max(10ms, 20%)` 并补全 `pid:starttime` 防 PID 复用校验。

### 技术细节
- **修复蜂窝接口识别被子 `NetworkRequest` 污染（`scripts/qspeed.sh`）**：`detect_cell_ifaces()` 改为仅匹配单行 `NetworkAgentInfo{...}`，避免其下方子 `NetworkRequest` 行内的 `Capabilities: IMS` 污染状态机导致 `rmnet_data0` 被误排除；`rmnet_data2`/`rmnet_data8` 等真 IMS PDN 仍严格跳过。
- **修复升级丢失审计历史（`customize.sh`）**：迁移清单补齐 `audit.log`、`audit_stats`、`last_net_sig`。
- **修复动态调速 `SESS_END` 速率滞后（`scripts/qspeed_lib.sh`）**：`class change` 成功后保持原 `start_ts` 与 `src` 并刷新 `$RUN/htb_sess_${d}` 中的 `rate` 字段。
- **止损阈值对齐注释（`scripts/adaptive.sh`）**：`abort_backoff` 从固定 `< 10ms` 修复为 `< max(10ms, 20%)`（`min_imp=$(( rtt_before_tighten * 20 / 100 ))`，下限 `10ms`）。
- **防 PID 复用与高速精确清场（`scripts/qspeed_lib.sh` / `adaptive.sh` / `watch_link.sh`）**：
  - PID 文件升级为 `pid:starttime`（`/proc/<pid>/stat` post-comm 第 20 字段），新增 `qsp_alive_pidfile()`。
  - `qsp_matches_script()` 使用 `tr '\0' '\n'` + shell `while read` 解析 `argv[0]`/`argv[1]`（修复 Android `one-true-awk` 不支持 `RS="\0"` 丢失 `argv[1]` 的问题）。
  - `qsp_kill_verified_script()` 先通过 `ps -A -o PID,ARGS | awk` 预筛候选 PID 再精验，避免全量遍历 900+ `/proc/[0-9]*` 目录。
- 版本为 `v0.3.1`（`versionCode=6`）；内部 `id=rmg_qspeed` 保持不变以无缝覆盖升级。

### 实测验证（`SM-S9180`）
- **隔夜 `v0.3.0` 基线**：单次 660s 会话传输 `1,364.1 MB`、`hi=711,342(0d)`、`lo=926,089(0d)`、`ov=99,155`、`drop=0` → `已介入整形`；`8` 次 `AUDIT_OK`（如 `RTT 211→2ms`、`49→4ms`）、`0` 次 `AUDIT_FLAT`/`AUDIT_REVERT`；息屏 `Dozing` 正确切入 `sleep`。
- **`qspeed_lib.sh` 三版对比实测（`972` 个 `/proc` 进程）**：
  - 旧 `awk RS="\0"`：`wp=FAIL`, `ap=FAIL`。
  - 中间版 `tr | awk` + `/proc` 遍历：`PASS`，但单次扫描平均 **`18.1s`**。
  - 最终版 `tr | while read` + `ps` 预筛（`a436da20`）：**`PASS`（假阳性诱饵全部拦截）**，单次匹配 **`11ms`**，全量扫描均值 **`113ms`（快 ~160×）**。
- **`v0.3.1` 升级回归**：
  - `customize.sh` 热升级完整保留 `audit.log` 与 `audit_stats` 哨兵标记；`update_flag=NO`。
  - `detect_cell_ifaces` 正确检出 `rmnet_data0`（`ims2=0, ims8=0`）。
  - `45M → 80M → 20M → off`：`fq` handles 不变（`fq_same=YES`），`htb_sess_rmnet_data0` 同步刷新为 `45 → 80 → 20`，`SESS_END` 精确记录 `rate=20M ... hi=3(0d) lo=4(0d)`。
  - `stop` 后零孤儿残留，`start` 后 3 守护均为 `pid:starttime`；`tombstones=64`、`SELinux=Enforcing`、`clsact=1`。

### 附件校验
- `rmg_qspeed-v0.3.1.zip`（27804 bytes）
- SHA256: `736fe5e5bcf2bc4ad6cffac9d2c96ceeb972343486d574145ceb5a7202fc6fd5`

---

<!-- v0.3.0 (2026-12-23) -->
## RMG FlowPacer v0.3.0（内部代号 `rmg_qspeed`）

### 白话说明
这是目前最接近完整“流量节奏塑形”的正式版！在之前单队列的基础上，把**控制小包（ping / 网页 DNS 查询 / 下载确认回包 ACK / 握手包）单独分到 VIP 高优车道**，就算你上传大文件把宽带跑满，小包也能插队抢先发出——实测 5GHz Wi-Fi 平均 ping 比上一版再降 **`30%–45%`**！同时把 Wi-Fi 一键测速升级成**双并发 4 秒测速**（以前单流测太保守，5GHz 只能测出 `72M`，现在能准确测出 **`184M`**），审计日志也新增了“到底保护了多少个高优小包”的统计。

### 技术细节
- **核心升级：双类 `HTB + u32 纯协议优先级 + FQ`（`scripts/qspeed_lib.sh`）**
  - qdisc 树结构：`root 1: htb default 20` → 父桶 `1:1`（共享总上限 `CAP`）→ 子桶 `1:10`（`prio 1`，保底 `25%` / 下限 `2M` / 可借用 `100%` + `fq`）与 `1:20`（`prio 2`，保底 `75%` / 可借用 `100%` + `fq`）。
  - 9 条纯协议 `u32` 分类规则（零 `iptables mangle`、零 App 白名单）：IPv4（`ICMP`、`UDP:53`、`<64B TCP ACK/ctrl`、`SYN`、`FIN`、`RST`）+ IPv6（`ICMPv6`、`UDPv6:53`、`<64B TCPv6 ACK/ctrl`）；单条失败仅记 `WARN u32_fail` 容错跳过不阻断。
  - 保持纯净 `default 20`，不加 `catchall` filter（实测 `ip`/`ipv6` 同 `prio` 会触发 `RTNETLINK: Invalid argument`，而 `default 20` 无重建间隙时 `dropped=0`、`direct_packets_stat=3`）。
- **兼容性修复与无断流动态调速**
  - `cur_htb_rate()` 改为精确匹配父桶 **`class htb 1:1`**（避免误读子桶 `1:10` 的 `25%` 速率，同时向后兼容旧单类 `1:10`）。
  - `apply_htb_fq()` 支持动态 `class change`：**扩容先父后子，缩容先子后父**，调速期间 `fq` handle 保持不变（零重建断流）。
- **审计升级 `hi_pkt`（零额外轮询开销）**
  - 新增 `tc_htb_class_stats()`；`audit_stats` 向后兼容旧 5 列并扩充第 6 列 `hi_total`。
  - `SESS_END` 新增 `hi=<pkt>(<drop>d) lo=<pkt>(<drop>d)` 字段；WebUI 与 `action.sh` 同步展示 `高优` 保护包总数。
- **P2：Wi-Fi 双并发 4s 测速校准（`scripts/qspeed.sh`）**
  - `calibrate wifi` 升级为 2 路并发 `curl --interface wlan0 -m 4`（总耗时仍 ~4s，封顶 `200 Mbps`）；蜂窝维持单流省流量；`CAL_OK` 增加 `streams=2|1`。
- **文档/UI 同步**：`module.prop`、`customize.sh`、`action.sh`、`watch_link.sh`、`adaptive.sh`、`webroot/index.html` 统一同步至 `v0.3.0`（`versionCode=5`）；保留内部 `id=rmg_qspeed` 以无缝覆盖升级。

### 实测验证（`SM-S9180`）
- **A/B 对比（5GHz Wi-Fi `60M`，3 轮复核）**：双类较单类平均 ping **`6.6–7.5ms → 4.1–4.7ms`（`-30% ~ -45%`）**；HTTP TTFB 中位 **`42–45ms → 39–41ms`**（较原生 `49ms` **`-16% ~ -20%`**）；高优桶 `1:10` 始终 `dropped=0`。
- **动态调速**：`45M → 80M → 20M` 期间 `fq` handles 始终为 `8263:,8264:` 未重建，`u32_rules=9`，`status.htb` 准确返回父桶速率。
- **双流校准**：5GHz Wi-Fi 实测 **`184Mbps → 156Mbps`**（原单流仅 `72M→61M`），无残留 `curl`；`SESS_END` 实测捕获 **`hi=659(0d) lo=26(0d)`**。
- **回归与安全**：本地 `37/37 PASS`；设备端 `mksh -n` 8/8 通过；`tombstones=64`（无新增）；`SELinux=Enforcing`；`clsact=1`、`ims2/8=0`、`rmg_netguard v3.4.0` 健康。

### 已知小瑕疵
- 动态 `class change` 调速时未刷新 `htb_sess_<dev>` 中记录的初始 `rate` 字段，故中途调速会话的 `SESS_END` 显示为建树初始速率（无功能影响，待后续版本顺手同步）。

### 附件校验
- `rmg_qspeed-v0.3.0.zip`（27002 bytes）
- SHA256: `c9b35d3eeb69f5cf17bc9bc1f0f003f2822638739e6cf62230953fb57482fee7`

---

<!-- v0.2.1 (2026-12-23) -->
## RMG FlowPacer v0.2.1（内部代号 `rmg_qspeed`）

### 白话说明
实机挂机一天查日志抓出并修好了 2 个导致“自适应开了却在装睡/消失”的真 bug，同时加上了**不费电的“到底有没有优化网速”审计日志**——不用后台轮询，点开卡片或 WebUI 就能看懂有没有介入限速、有没有丢包、延迟到底降没降。

### 技术细节
- **修复亮息屏误判（`scripts/adaptive.sh`）**：`SM-S9180` 实测 `panel/brightness` 与 `panel0-backlight/actual_brightness` 恒为 `0`，`panel0-backlight/brightness` 息屏仍非零（`122`）；改为读取 `dumpsys power` 权威判断 `mWakefulness=Awake` **且** `mHoldingDisplaySuspendBlocker=true`（实测耗时 `~50ms`，默认 `adaptive=off` 时零开销）。
- **修复后台会话脱离与 PID 权限（`scripts/qspeed.sh` / `watch_link.sh`）**：`start_watcher` / `start_adaptive` 统一使用 `/system/bin/setsid` + `umask 0022`，解决 WebUI `umask 0077` 导致 `adaptive.pid` 为 `0600` 及潜在连带 `SIGKILL` 风险；`adaptive.sh` 异常终止时写 `ADAPT_EXIT reason=signal`。
- **新增零功耗事件驱动审计日志（`run/audit.log` + `run/audit_stats`）**：
  - `NET_CHG`：基于 `run/last_net_sig` 去重记录网络跃迁。
  - `SESS_START` / `SESS_END`：撤回 HTB 前抓一次 `tc -s qdisc`，输出 `dur`、`sent`、`pkt`、`ov`（overlimits）、`drop` 与结论（`已介入整形` / `未触顶透明通过` / `有队列丢包`）。
  - `AUDIT_OK` / `AUDIT_FLAT` / `AUDIT_REVERT` / `AUDIT_EXPAND`：直接复用 `tighten` 下一轮自然 RTT 采样对比前后延迟，**0 额外 ping**。
- **修复 2 个验证期发现的状态机瑕疵**：
  1. `adaptive=on` 下手动取消 `cell_preset` / `wifi_profile` 时，按 `htb_sess_<dev>` 来源立即回滚原生，不再误标为“自适”残留。
  2. `start`/`restart` 启动链传 `do_sync boot` 跳过 `WARN adaptive_missing` 假告警；仅 `watch_link.sh` 触发的 `sync` 检测异常缺失。
- **`action.sh` & `webroot/index.html`**：新增 `[3] 优化效果审计`、审计摘要行与 `ov`/`drop` 徽标；修复 `htb=offM` 文案。

### 实测验证（`SM-S9180`）
- 本地回归 `28/28 PASS`；`mksh -n` 8/8 通过。
- `umask 0077` 模拟下 `watch.pid`/`adaptive.pid` 权限均为 `0644`，且 `ppid=1, sid=pid` 独立会话；亮屏状态正确进入 `wlan0 0 0 -1 idle`。
- 连续 2 次 `sync` 去重校验 `audit_lines: 5 -> 5`；`tombstones` 无新增。

### 附件校验
- `rmg_qspeed-v0.2.1.zip`（25514 bytes）
- SHA256: `5d3ae4afda4a74e69fb46149e328288088bbf5d95013eb92ede6a16d7f213e05`

---

<!-- v0.2.0 (2026-12-22) -->
## RMG FlowPacer v0.2.0（内部代号 `rmg_qspeed`）

### 白话说明
**彻底推翻重做的大版本！** 把实测坑人的 `fq_codel` 和 TCP 参数改动全部删掉，换成实机对决胜出的 **`HTB + FQ`** 方案——蜂窝满载网页首包时间直接腰斩（`-48%`），5GHz Wi-Fi 满载最高延迟降了 `76%`，而且 **0 丢包**。同时按路由器物理地址+频段分开记忆档案，并加了一个**默认关闭**的“被动自适应”实验开关。

### 技术细节
- **核心架构重构（11 个文件，`versionCode=3`）**：新增共享库 `scripts/qspeed_lib.sh`（安全 `MODDIR` 探测、`return` 保护、共用原子锁 `LOCKD`、单调时钟 `/proc/uptime`、`htb_params_for_rate()` 按速率区间匹配 `r2q`/`burst`）与独立控制器 `scripts/adaptive.sh`（默认 `off`）。
- **调度切换为 `HTB + FQ`**：移除 `fq_codel` 与全部 TCP `sysctl` 改动；统一通过 `apply_htb_fq` / `restore_iface` 管理并校验 `clsact` 数量不变。
- **档案精确化**：Wi-Fi 档案键从 `SSID` 升级为 **`BSSID|band`（`2g`/`5g`/`6g`）**，防止双频合一路由互串。
- **测速校准加固**：`calibrate` 改用 `/proc/uptime` 百分秒计速，`<5 Mbps` 或失败自动恢复 `prev_cap`，检测 `tun0` 时输出直连绑定提醒。
- **守护可靠性修复**：`qspeed.sh` 新增 `kill_verified()`（校验 `/proc/<pid>/cmdline` 后 `TERM → 0.6s → KILL`），修复 `stop` / `set_adaptive off` 时子进程偶发残留；`service.sh` 对齐调用 `stop_daemons`。
- **加固被动自适应（默认关闭）**：共用 `LOCKD`、严格尊重 `is_pinned`、3 样本中位数 RTT + IPv6 回退（`2400:3200::1`）、慢上浮 `base_rtt`、连续 2 次收紧无改善止损回退并冷却 `300s`。

### 实测验证（`SM-S9180`）
- 蜂窝 `rmnet_data0`（`45M`）：HTTP TTFB 中位 **`176ms → 92ms`（`-48%`）**，0 丢包。
- 5GHz Wi-Fi（`61M`）：满载 ping max **`71.3ms → 16.8ms`（`-76%`）**，0 丢包。
- 本地回归 `20/20 PASS`；`mksh -n` 8/8 通过；`tombstones` 未增。

### 附件校验
- `rmg_qspeed-v0.2.0.zip`（22159 bytes）
- SHA256: `0961abcc4fccb3ec89f68f210d145ffa7608d7c29619ee889cac25d25c6d0e64`

---

<!-- v0.1.1 (2026-12-22) -->
## RMG FlowPacer v0.1.1（历史归档 · 内部代号 `rmg_qspeed`）

> [!WARNING]
> **已废弃版本（仅供历史演进归档，请勿在生产环境安装）**
> 与 `v0.1.0` 一样仍使用 `fq_codel` + TCP `sysctl` 三件套（蜂窝实测存在高丢包及上传降速问题），已在 `v0.2.0` 彻底推翻重构为 `HTB + FQ`。请直接下载最新正式版 **`v0.3.0`**。

### 白话说明
在第一版基础上的小修小补：减少网络事件误触发、修好带特殊字符 Wi-Fi 名称的档案保存 bug、修复手机端 WebUI 状态标签换行挤排版的问题。

### 技术细节（相对 `v0.1.0` 的真实代码差异）
- **`scripts/watch_link.sh`**：增加 netlink 状态过滤，仅响应 `state UP` / `state DOWN` / `state UNKNOWN` / `NO-CARRIER` / `LOWER_UP` / `Deleted ` 事件，避免无关链路消息频繁触发 `sync`。
- **`scripts/qspeed.sh`**：`save_ssid_profile` / `del_ssid_profile` 中 `awk -v s="$ssid"` 改为 `SSID="$ssid" awk '... ENVIRON["SSID"]'`，消除 SSID 含反斜杠时的转义隐患。
- **`webroot/index.html`**：左侧 `.row span` 增加 `white-space:nowrap;flex-shrink:0`，右侧 `.row b` 支持 `flex-wrap` 并微调徽标字号与内边距。
- 元数据更新至 `v0.1.1`（`versionCode=2`）。

### 附件校验
- `rmg_qspeed-v0.1.1.zip`（15519 bytes）
- SHA256: `5f226aeeb799030a0f311ec1af240e00c68549b30d0b27c163cdaec70c3fe862`

---

<!-- v0.1.0 (2026-12-22) -->
## RMG FlowPacer v0.1.0（历史归档 · 内部代号 `rmg_qspeed`）

> [!WARNING]
> **已废弃版本（仅供历史演进归档，请勿在生产环境安装）**
> 后续实机 A/B 测试证实本版本采用的 `fq_codel` 在蜂窝 `rmnet_data0` 上会引起 **15%–36% ping 丢包**与流不均衡，TCP `sysctl` 三件套中 `tcp_notsent_lowat=32KB` 会使上传下降约 **-16%**。请直接下载最新正式版 **`v0.3.0`**。

### 白话说明
这是第一版原型：尝试在不改系统文件的前提下，用零轮询监听网络变化，给 Wi-Fi 和蜂窝挂上队列调度并微调 TCP 参数，顺带提供 KernelSU 卡片执行按钮和 WebUI 控制台。

### 技术细节
- **文件结构**（9 个文件，`versionCode=1`）：`action.sh`、`customize.sh`、`hotinstall.sh`、`service.sh`、`uninstall.sh`、`module.prop`、`scripts/qspeed.sh`、`scripts/watch_link.sh`、`webroot/index.html`。
- **调度方案**：保留高通多队列框架（显式 `root handle 1: mq`）并在子队列挂载 `fq_codel`；Wi-Fi 支持手动/按 SSID `HTB` 限速。
- **内核参数**：应用 `tcp_slow_start_after_idle=0`、`tcp_notsent_lowat=32768`、`tcp_mtu_probing=1`（支持回滚恢复）。
- **感知与保护**：使用 `ip -o monitor link` 阻塞监听 FIFO；跳过 IMS PDN 并保留热点 `clsact` BPF。

### 附件校验
- `rmg_qspeed-v0.1.0.zip`（15428 bytes）
- SHA256: `e9a3edaa5d600eb489c4a727bf378d2c8c016ea9432b02378cfe165a792cce42`

