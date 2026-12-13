# BE6500 统一 Web 管理面板（`:7777`）

[![Platform](https://img.shields.io/badge/Router-Xiaomi%20BE6500%20%2F%20BE6500Pro-41BDF5?style=flat-square)](https://github.com/elvin-li/be6500-panel)
[![Arch](https://img.shields.io/badge/arch-linux%2Farm64-4c8bf5?style=flat-square)](https://github.com/elvin-li/be6500-panel/releases)
[![License](https://img.shields.io/badge/License-Proprietary%20(No--Modification)-d97706?style=flat-square)](LICENSE)

[中文说明](#目录) · [English Summary](#english-summary) · [详细安装手册](docs/INSTALL.md) · [功能使用教程](docs/TUTORIAL.md) · [常见问题 FAQ](docs/FAQ.md)

> **Copyright (c) 2026 Elvin Li (@elvin-li). All Rights Reserved.**  
> **版权声明：本项目源码与构建产物仅限个人下载并在个人路由器上原样运行，严禁修改源码、二次魔改、去除版权声明或用于任何商业用途。详见 [LICENSE](LICENSE)。**

为 **小米 BE6500 / BE6500Pro（已解锁 SSH 的 OpenWrt/MiWiFi 固件）** 打造的超轻量级 `:7777` 统一管理面板：
- **一键 SSH 安装 & 永久固化**：一条命令部署完成，自动适配原生 `:7777` 直连或 `nginx :7777` 反代，同时支持单 WAN / DHCP 与双 WAN 拓扑。
- **ShellCrash 全网页化**：ShellCrash 退居纯后台引擎，**安装/卸载、单&多订阅管理（`provider-sync`）、节点切换与测速、重定向与 DNS 模式、黑白名单 MAC 过滤、YAML 规则在线编辑、内核/数据库更新、定时任务**全部在 `:7777` 网页完成，无需再进入 SSH 终端菜单。
- **小米中枢网关 Tier-2 `runc` 拆包省资源模块**：将内置 `miot_central` 容器从臃肿的 `dockerd + containerd` 拆包出来，改用轻量 `runc` + `tmpfs overlayfs` 运行，节省约 **50~70 MB** 内存并实现运行时零闪存写入磨损，支持固件 OTA 后一键同步 RootFS 及一键无损回滚。

---

## 目录

- [关联项目与生态选型](#关联项目与生态选型)
- [🖼️ 界面预览（已脱敏）](#️-界面预览已脱敏)
- [🔓 前置步骤：BE6500 开启 SSH / 获取 root 权限](#-前置步骤be6500-开启-ssh--获取-root-权限)
- [🚀 SSH 一键安装与卸载](#-ssh-一键安装与卸载)
- [📦 模块整合清单（11 大模块）](#-模块整合清单11-大模块)
- [高频问答精选（FAQ）](#高频问答精选faq)
- [🔐 安全与持久化设计](#-安全与持久化设计)
- [🛠️ 开发者构建与文档导航](#️-开发者构建与文档导航)
- [English Summary](#english-summary)
- [📜 版权与许可声明](#-版权与许可声明)

---

## 关联项目与生态选型

| 项目 | 定位与职责 | 与 BE6500 Panel 的联动 |
| --- | --- | --- |
| **[BE6500 Panel](https://github.com/elvin-li/be6500-panel)**（当前项目） | 小米 BE6500 / BE6500Pro `:7777` OpenWrt 统一面板 | 路由器端固化 SSH、全网页管理 ShellCrash 并对小米主中枢做 `runc` 拆包省内存 |
| **[UniHome](https://github.com/elvin-li/unihome)** | 全屋多生态本地统一 HA 集成（15+ 品牌 / WebRTC / BLE Mesh / 能源 / AI） | **最佳拍档**：利用 BE6500 固化的 SSH 通道开启「硬件中枢快速直连」，实现 `<5 ms` 内存转发直控全屋米家设备 |
| **[XiaomiHub](https://github.com/elvin-li/xiaomihub)** | 小米中枢备网关、容灾接管与纯本地 BLE / Mesh 2.0 网关 | 可作为 BE6500 小米主中枢的异机热备网关，在路由器重启或离线时自动接管 |
| **[ESPHome Xiaomi Mesh](https://github.com/elvin-li/esphome-xiaomi-mesh)** | ESP32 代理免网关本地接入小米 BLE Mesh 1.0/2.0 与被动蓝牙 | 补充路由器蓝牙覆盖盲区，与 BE6500 中枢共存协同 |
| **[ESPHome Daikin BRY88AB151K](https://github.com/elvin-li/esphome-daikin-bry88ab151k)** | 大金空气检测仪免拆机无线直刷 ESPHome 预编译固件 | 房间高精度空气监测 + 分布式 ESP32 蓝牙代理节点 |
| **[ZhongHong Local VRF](https://github.com/elvin-li/zhonghong-local)** | 中弘中央空调 VRF `<1 ms` 零依赖 HA 集成 | 局域网直连中央空调网关 |

---

## 🖼️ 界面预览（已脱敏）

| 仪表盘总览 | ShellCrash 全网页控制台 |
|---|---|
| ![仪表盘](docs/screenshots/01-dashboard.png) | ![ShellCrash概览](docs/screenshots/02-shellcrash.png) |
| **ShellCrash 分流与防火墙** | **小米中枢网关 runc 拆包** |
| ![ShellCrash防火墙](docs/screenshots/03-shellcrash-fw.png) | ![小米中枢拆包](docs/screenshots/04-mihub-runc.png) |

---

## 🔓 前置步骤：BE6500 开启 SSH / 获取 root 权限

如果您的 BE6500 / BE6500Pro 尚未解锁 SSH，可任选以下方式开启后再执行一键安装（详版说明见 **[docs/INSTALL.md](docs/INSTALL.md)**）：

### 方式 A：使用 `xmir-patcher`（推荐，兼容最新固件）
1. 电脑下载开源工具 `xmir-patcher` 并运行；
2. 输入路由器 IP（默认 `192.168.31.1`）与后台管理密码；
3. 按菜单一键解锁 SSH 并获取 `root` 登录权限。

### 方式 B：浏览器获取 `stok` + 命令注入（经典方式）
1. 浏览器登录 `http://192.168.31.1`，复制地址栏中 `;stok=` 与 `/web` 之间的字符串记为 `<STOK>`；
2. 电脑终端依次执行以下 4 条命令开启临时 SSH：
   ```sh
   curl -X POST "http://192.168.31.1/cgi-bin/luci/;stok=<STOK>/api/misystem/arn_switch" -d "open=1&model=1&level=%0Anvram%20set%20ssh_en%3D1%0A"
   curl -X POST "http://192.168.31.1/cgi-bin/luci/;stok=<STOK>/api/misystem/arn_switch" -d "open=1&model=1&level=%0Anvram%20commit%0A"
   curl -X POST "http://192.168.31.1/cgi-bin/luci/;stok=<STOK>/api/misystem/arn_switch" -d "open=1&model=1&level=%0Ased%20-i%20's%2Fchannel%3D.*%2Fchannel%3D%22debug%22%2Fg'%20%2Fetc%2Finit.d%2Fdropbear%0A"
   curl -X POST "http://192.168.31.1/cgi-bin/luci/;stok=<STOK>/api/misystem/arn_switch" -d "open=1&model=1&level=%0A%2Fetc%2Finit.d%2Fdropbear%20start%0A"
   ```
3. 打开 [https://miwifi.dev/ssh](https://miwifi.dev/ssh) 输入路由器底部 **SN 码** 算出 `root` 密码，使用 `ssh root@192.168.31.1` 登录。

> **自动 SSH 永久固化**：执行下方 `install.sh` 时会自动部署 `/data/auto_ssh/ssh_persist.sh`（写入 `ssh_en=1` / `telnet_en=1` / `uart_en=1` / `boot_wait=on`、放行 dropbear 并注册防火墙自启，**绝不修改您的 root 密码**；如需跳过可传 `PERSIST_SSH=0`）。

---

## 🚀 SSH 一键安装与卸载

> 全部环境变量参数（`GH_PROXY` / `WITH_SHELLCRASH` / `SHELLCRASH_SOURCE` / `PERSIST_SSH` / `PANEL_VERSION`）与健康校验步骤见 **[安装手册 docs/INSTALL.md](docs/INSTALL.md)**。

SSH 登录到小米 BE6500 路由器后，执行以下命令即可完成安装（或原地升级）：

```sh
curl -fsSL https://raw.githubusercontent.com/elvin-li/be6500-panel/main/install.sh | sh
```

### 国内网络镜像加速

```sh
GH_PROXY="https://gh-proxy.com/" curl -fsSL https://gh-proxy.com/https://raw.githubusercontent.com/elvin-li/be6500-panel/main/install.sh | sh
```

### 同时自动安装 ShellCrash（可选）

如果路由器尚未安装 ShellCrash，既可以在安装面板时带上 `WITH_SHELLCRASH=1`，也可以安装完面板后在网页端【ShellCrash】页一键点击安装：

```sh
WITH_SHELLCRASH=1 curl -fsSL https://raw.githubusercontent.com/elvin-li/be6500-panel/main/install.sh | sh
```

安装完成后，浏览器访问 `http://<路由器LAN_IP>:7777`（例如 `http://192.168.31.1:7777`），使用路由器 **root / 后台密码** 登录即可。

### 卸载（自动安全回滚中枢并保留用户配置）

```sh
curl -fsSL https://raw.githubusercontent.com/elvin-li/be6500-panel/main/uninstall.sh | sh
```

---

## 📦 模块整合清单（11 大模块）

> 各模块图文操作指引与中枢 `runc` 拆包详解请见 **[功能使用教程 docs/TUTORIAL.md](docs/TUTORIAL.md)**。

原来的 20 个分散菜单已按使用场景重组为清晰紧凑的 11 个模块（子功能以顶部标签页切换）：

| 分类 | 模块 | 包含功能 |
|---|---|---|
| **总览** | 📊 仪表盘 | WAN 状态/IP/uptime · 系统资源 · 服务与中枢状态 · 实时流量曲线 |
| **总览** | 📈 流量与设备 | 流量审计 · 设备清单（已知设备告警标记）· 单 IP 连接分析与反查 |
| **核心引擎** | 🚀 ShellCrash | 全网页化控制台：一键安装/卸载 · 节点切换与测速 · 多/单订阅 + `provider-sync` · 模式/DNS/端口/MAC 过滤 · `rules.yaml`/`user.yaml`/`proxies.yaml` 在线编辑 · 更新与定时 |
| **核心引擎** | 🏠 小米中枢拆包 | Tier-2 `runc` 拆包省资源：实时对比内存占用 · 主/备中枢探测 · 一键启用拆包 · 同步 Docker RootFS · 一键回滚原厂 Docker |
| **网络** | 🔀 双 WAN 分流 | mwan3 按 MAC 绑线 · 按域名绑线（dnsmasq + ipset）· 端口分流规则 · ShellCrash 旁路 |
| **网络** | 🌐 接口与无线 | VLAN / WAN 配置 · 物理网口 VLAN · 网络接口详情 · WiFi 射频与客户端 |
| **网络** | 🔐 WireGuard | 服务端状态 · Peer 列表与握手 · 一键生成 Peer 密钥与离线二维码 |
| **网络** | 🌍 DDNS | `dual-ddns.sh` 状态 · 跟随主线路域名管理 · 日志查看 |
| **运维** | 🩺 诊断与监控 | ping/DNS/路由/测速诊断 · 进程实时监控 · 系统/mwan3/PPPoE/WG/告警日志 |
| **运维** | ⚡ 优化与固化 | mwan3/告警参数调整 · 开机固化自动化 · 一键体检优化 · 节能模式 |
| **运维** | ⚙️ 系统信息 | 系统只读详情 · 一键打包下载配置备份 |

---

## 高频问答精选（FAQ）

> 完整 12 项排错与运维问答请参阅 **[完整常见问题解答 docs/FAQ.md](docs/FAQ.md)**。

<details>
<summary><strong>1. 登录 <code>:7777</code> 面板的密码是什么？安装脚本会更改我的 root 密码吗？</strong></summary>

直接使用你登录路由器后台 / SSH 的 **root 密码** 即可。面板通过 `openssl passwd` 实时比对 `/etc/shadow` 的哈希，**绝不修改或保存明文系统密码**。
</details>

<details>
<summary><strong>2. 只有单条宽带（不是双 WAN），可以安装吗？</strong></summary>

**完全支持。** 面板已适配单 WAN / DHCP 通用家用场景，仪表盘、ShellCrash 全网页控制台、WireGuard、SSH 固化与小米中枢 `runc` 拆包功能均可正常使用。
</details>

<details>
<summary><strong>3. 开启「小米中枢 Tier-2 <code>runc</code> 拆包」安全吗？以后路由 OTA 升级了怎么办？</strong></summary>

非常安全。拆包仅以轻量 `runc` + `tmpfs overlayfs` 替换 `dockerd + containerd`，完整保留原中枢数据并实现运行时零闪存写入；如路由器官方 OTA 升级，升级完在【小米中枢拆包】页点击一次「同步 Docker RootFS」即可同步新版镜像，且支持随时一键无损回滚回原厂 Docker。
</details>

<details>
<summary><strong>4. 卸载面板会删掉 ShellCrash、WireGuard 或 mwan3 配置吗？</strong></summary>

**不会。** `uninstall.sh` 仅移除面板本身的文件与启动项，若检测到小米中枢正运行在 `runc` 模式还会先自动安全回滚至原厂 `mi_docker`，您的 ShellCrash、WireGuard 与网络配置全部原样保留。
</details>

---

## 🔐 安全与持久化设计

- **零明文密码**：登录直接通过 `openssl passwd` 比对 `/etc/shadow` 的 root hash，绝不修改或存储系统密码；Cookie/Bearer Token 为 40 位随机 hex，4 小时自动过期。
- **输入白名单与原子落盘**：所有外部参数均经过白名单校验；配置文件写入采用同目录 `tmp` + 哨兵校验 + `mv` 原子替换，防止闪存写满或断电导致配置损坏。
- **小米固件重启持久化**：核心文件全部安装于 `/data` 持久分区，并通过 `firewall.wan2admin` include、`/data/auto_start.sh` 与分钟级 cron 看门狗保障系统重启或固件刷新后自动恢复。

---

## 🛠️ 开发者构建与文档导航

- **文档导航**：[详细安装与解锁手册](docs/INSTALL.md) · [11 大模块使用教程](docs/TUTORIAL.md) · [常见问题 FAQ](docs/FAQ.md)
- **构建发布包（Mac / Linux）**：
  ```sh
  ./build-release.sh
  # 生成 dist/be6500-panel-arm64.tar.gz 与 dist/SHA256SUMS
  ```

---

## English Summary

**BE6500 Unified Panel (`:7777`)** is a lightweight web control plane for **Xiaomi BE6500 / BE6500Pro routers** running SSH-unlocked OpenWrt / MiWiFi firmware (`linux/arm64`), supporting both single-WAN/DHCP and dual-WAN (`mwan3`) setups.

- **One-Command SSH Install**: `curl -fsSL https://raw.githubusercontent.com/elvin-li/be6500-panel/main/install.sh | sh` (supports `GH_PROXY`, `WITH_SHELLCRASH=1`, and automatic non-destructive SSH persistence under `/data/auto_ssh/ssh_persist.sh` without modifying your root password).
- **Full-Web ShellCrash Console**: Install/uninstall, multi-subscription `provider-sync`, latency testing & node switching, DNS/port/MAC filtering, and live YAML editing straight from `:7777`.
- **Xiaomi Central Hub Tier-2 `runc` Unpacking**: Replaces bloated `dockerd + containerd` with lightweight `runc` + `tmpfs overlayfs`, saving ~**50–70 MB RAM** with zero runtime flash wear and one-click Docker rollback (pairs seamlessly with [UniHome](https://github.com/elvin-li/unihome) `<5 ms` LAN Direct and [XiaomiHub](https://github.com/elvin-li/xiaomihub) standby failover).
- **Docs**: [Install Guide](docs/INSTALL.md) · [Tutorials](docs/TUTORIAL.md) · [FAQ](docs/FAQ.md).

---

## 📜 版权与许可声明

Copyright © 2026 **Elvin Li (@elvin-li)**. All Rights Reserved.

- ✅ **允许**：个人用户免费下载并在本人路由器上**原样**安装使用。
- ❌ **禁止**：修改任何源代码或前端页面、基于本项目创建衍生/魔改分支、移除或替换版权声明、或将本项目用于任何商业用途及收费服务。

详细条款请参阅 [LICENSE](LICENSE)。
