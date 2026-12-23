# RMG FlowPacer

> 面向 Android / KernelSU 的**零轮询、事件驱动上行（TX）流量节奏塑形模块**（基于 Linux 内核原生 `HTB + u32 + FQ`）。
> 首发验证机型：Samsung Galaxy S23 Ultra（`SM-S9180`，Android 16 / One UI 8.5，KernelSU `v3.3.2` 临时 Root，内核 `5.15.189`）。

> **命名说明**：本仓库使用原创名称 **`RMG FlowPacer`**（`rmg-flowpacer`），避免与已有商业软件/游戏商标混淆。为确保旧版安装用户可**无缝覆盖升级**而不变成两个模块，当前安装包内部模块目录与 `module.prop` 的 `id` 暂保持为 **`rmg_qspeed`**（后续大版本如迁移再另行说明）。

---

## 核心特性

- **双类 `HTB + u32 + FQ` 纯协议优先级（不挑 App）**
  - 父桶 `1:1` 共享总上行上限 `CAP`，子桶 `1:10`（`prio 1`，保底 `25%` / 可借用 `100%`）与 `1:20`（`prio 2`，保底 `75%` / 可借用 `100%`）各自挂载 `fq`。
  - 通过内核 `u32` 纯协议规则将 **ICMP / ICMPv6、UDP/UDPv6:53（DNS）、`<64B` 纯 TCP ACK/控制小包、SYN/FIN/RST** 送入 `1:10` 抢先发出，大包上传流走 `1:20`。
  - **零 `iptables mangle`、零 App 白名单、零 `sysctl` 改动**，不与 Clash / `rmg_netguard` / AdGuardHome 抢规则。
- **零轮询事件驱动感知**
  - `watch_link.sh` 阻塞在 `ip -o monitor link` FIFO 上，平时 CPU 占用接近 `0%`。
  - 按 **`BSSID + 频段`（`2g` / `5g` / `6g`）** 精确记忆 Wi-Fi 档案，避免双频合一同名 SSID 互串。
  - 自动跳过非 `INTERNET` 与 `IMS` 蜂窝接口（如 `rmnet_data2`、`rmnet_data8`）。
- **无断流动态调速**：扩容先父后子、缩容先子后父，动态 `class change` 期间 `fq` handle 不变。
- **零额外功耗审计日志（`run/audit.log`）**：搭便车记录网络切换 `NET_CHG`、会话统计 `SESS_END`（`sent` / `hi` 高优保护包 / `ov` 限速命中 / `drop` 丢包）及自适应延迟改善 `AUDIT_OK` / `AUDIT_FLAT` / `AUDIT_REVERT`。
- **安全与共存**：不修改 `/system`、`/vendor`、`/product`；完整保留热点 `clsact` BPF 与 `tun0`；`tc qdisc del dev <dev> root` 一条命令全量还原。

---

## 真机实测效果（`SM-S9180`）

| 场景 | 对比方案 | 关键指标 | 结果 |
|---|---|---|---|
| **蜂窝 `rmnet_data0`（`45M`）** | 原生 `mq 0:` vs `HTB+FQ` | 满载并发 HTTP TTFB 中位数 | `176ms → 92ms`（**`-48%`**，0 丢包） |
| **5GHz Wi-Fi（`60M`）** | 原生 `mq 0:` vs 单类 `HTB+FQ` | 满载网关 ping 最大值 | `71.3ms → 16.8ms`（**`-76%`**，0 丢包） |
| **5GHz Wi-Fi（`60M`，3 轮复核）** | 单类 `HTB+FQ` vs **双类 `HTB+u32+FQ`** | 满载平均 ping / HTTP TTFB 中位 | ping `6.6–7.5ms → 4.1–4.7ms`（**`-30% ~ -45%`**）；TTFB `42–45ms → 39–41ms`（较原生 `49ms` **`-16% ~ -20%`**） |
| **5GHz 双并发 4s 校准** | 单流 4s vs **双流 4s** | 测速准确度 | `72M→61M` 提升至 **`184M→156M`**（无残留 `curl`） |

> 注：早期 `v0.1.0`/`v0.1.1` 使用 `fq_codel` + TCP `sysctl` 三件套，实测在蜂窝网络导致 `15%–36%` 丢包与上传 `-16%` 负优化，已在 `v0.2.0` 彻底废弃；请直接安装最新版本 **[v0.3.0](https://github.com/deancyl/rmg-flowpacer/releases/latest)**。

---

## 使用说明（简版）

1. **安装**：在 KernelSU Manager「模块」页刷入最新版 Release `.zip`（支持 KernelSU `v3.3.2+` 免重启热安装）。
2. **推荐日常用法（零额外开销）**：
   - `运行模式 = auto`，`自适应 = 关闭`，蜂窝保持 `原生`。
   - 连上常用 Wi-Fi 后点 WebUI 的 **「双流4s测速」**（或手动输入上行带宽的 `85%` 存档案）。
3. **蜂窝经常发大文件 / 开热点**：点 **「3s测速存85%」**（单流省流量）或选 `20M / 45M / 80M` 预设。
4. **自适应实验开关**：默认建议关闭；开启后仅在 **【亮屏 或 开热点】且【上传 `>= 3 Mbps`】** 时采样，息屏无热点自动释放并休眠，连续 2 次压速无改善会自动止损回退并冷却 `300s`。
5. **查看是否真正生效**：点 KernelSU 卡片【执行】按钮，或展开 WebUI 的 **「审计与事件日志」**，重点看 `SESS_END` 中的：
   - `hi=N(0d)`：高优抢先保护的小包数（`0d` 表示零丢包）
   - `ov>0` 且 `drop=0` → `已介入整形`（真正压低缓冲且无损）
   - `ov=0` → `未触顶透明通过`（未达到上限，零副作用）
6. **回滚与卸载**：点击 WebUI **「回滚原生」** 可立刻停止全部守护并还原 `mq 0:`；直接卸载模块同样会自动还原。

---

## 已知边界

- **仅塑形上行（TX）**：不影响下行（RX）队列延迟。
- **无法修复物理层故障**：如严重拥堵的 2.4GHz 频段（高丢包/高抖动）或运营商基站拥塞。
- **内核依赖**：需内核支持 `CONFIG_NET_SCH_HTB`、`CONFIG_NET_SCH_FQ`、`CONFIG_NET_CLS_U32`（单条 `u32` 规则失败时会自动跳过并告警，不阻断 `HTB+FQ`）。

---

## 目录与更新日志

- 模块源码：[`modules/rmg_qspeed/`](modules/rmg_qspeed/)
- 完整变更日志：[`CHANGELOG.md`](CHANGELOG.md)
- 各版本 Release 说明：[`docs/releases/`](docs/releases/)
- 许可证：[MIT](LICENSE)
