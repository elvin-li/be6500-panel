# BE6500 统一 Web 管理面板功能使用教程 / Tutorials

本文档带你熟悉 `:7777` 面板的核心日常用法，重点介绍 **ShellCrash 全网页化控制台**、**小米中枢网关 Tier-2 `runc` 拆包省内存（及与 UniHome / XiaomiHub 联动）**、**双 WAN mwan3 分流** 与 **WireGuard / 运维**。安装流程请看 [安装手册](INSTALL.md)，疑难排查请看 [常见问题](FAQ.md)。

---

## 目录

1. [安全登录、持久分区与重启守护机制](#1-安全登录持久分区与重启守护机制)
2. [ShellCrash 全网页化控制台实战](#2-shellcrash-全网页化控制台实战)
3. [小米中枢网关 Tier-2 `runc` 拆包（省 50~70 MB 内存 + 零闪存磨损）](#3-小米中枢网关-tier-2-runc-拆包省-5070-mb-内存--零闪存磨损)
4. [双 WAN 分流（mwan3）与单 WAN 通用场景](#4-双-wan-分流mwan3与单-wan-通用场景)
5. [WireGuard 服务端与 DDNS](#5-wireguard-服务端与-ddns)
6. [接口无线、诊断监控、一键体检与备份](#6-接口无线诊断监控一键体检与备份)

---

## 1. 安全登录、持久分区与重启守护机制

- **免改密登录**：在浏览器打开 `http://<路由器IP>:7777`，直接输入小米路由器后台 `root` 密码即可（后端直接与 `/etc/shadow` 比对 hash，绝不存储明文密码；会话 Token 为 40 位随机 hex，有效期 4 小时）。
- **重启与官方 OTA 持久化**：所有面板资源、ShellCrash 配置与中枢拆包脚本均安放在 `/data` 持久分区，并通过 `firewall.wan2admin`、`/data/auto_start.sh` 与分钟级 cron 看门狗保证路由器重启后自动拉起。

![仪表盘总览](screenshots/01-dashboard.png)

---

## 2. ShellCrash 全网页化控制台实战

安装完成进入侧边栏 **🚀 ShellCrash** 模块后，无需再进 SSH 终端敲数字菜单：

1. **网页一键安装/卸载**：如果安装面板时没装 ShellCrash，在网页端点击「一键安装」即可自动部署至 `/data/ShellCrash`（预设 `meta` 内核、混合模式、`mix` DNS）。
2. **多订阅 / 单订阅管理 + `provider-sync`**：
   - 在订阅页直接粘贴多个机场订阅链接，通过内置 `linux/arm64` 编译的 `provider-sync` 自动拉取并合成；
   - 一键测速并切换节点，随时切换规则/全局/直连模式与内置 DNS 模式。
3. **局域网设备 MAC 黑白名单与端口过滤**：
   - 勾选特定智能家居设备走直连（例如让网关或小米电视绕过代理），或仅代理指定设备，全部网页表单实时生效。
4. **在线编辑与定时任务**：
   - 直接在网页端在线编辑 `rules.yaml`、`user.yaml`、`proxies.yaml`（均经过同目录 `tmp` + 哨兵校验 + `mv` 原子写入防断电损坏）；
   - 一键更新内核/Geo 数据库并配置定时更新。

![ShellCrash 概览](screenshots/02-shellcrash.png)

---

## 3. 小米中枢网关 Tier-2 `runc` 拆包（省 50~70 MB 内存 + 零闪存磨损）

BE6500 / BE6500Pro 出厂将内置小米中枢 `miot_central` 跑在完整 `dockerd + containerd` 栈上，常驻占用较高内存且产生闪存写入磨损。

### 3.1 一键启用 Tier-2 `runc` 拆包
1. 打开面板 **🏠 小米中枢拆包** 页面，先查看当前探测到的原厂 Docker 内存占用与局域网主/备中枢状态。
2. 点击 **「一键启用 runc 拆包」**：
   - 将官方 `miot_central` 容器根文件系统拆解由轻量 **`runc` + `tmpfs overlayfs`** 直接拉起，**停掉臃肿的 `dockerd + containerd` 常驻进程**；
   - 实测可节省约 **50 ~ 70 MB** 宝贵路由器内存，且运行期写入全部落在 RAM `tmpfs` 中，实现 **零闪存写入磨损**；
   - 完整保留米家本地中枢自动化、极客版与局域网设备控制，**不丢失设备与配置**。

### 3.2 路由器固件 OTA 升级后如何同步 & 一键回滚
- **路由器 OTA 升级后**：进入同一页面点击 **「同步 Docker RootFS」**，即可提取新固件自带的新版中枢包覆盖拆包镜像；
- **一键回滚**：随时可点击 **「一键回滚原厂 Docker」** 秒级恢复原厂 `mi_docker` 运行方式。

### 3.3 与 UniHome / XiaomiHub 生态联动（强推组合）
- **搭配 [UniHome](https://github.com/elvin-li/unihome)**：开启面板固化 SSH 后，在 UniHome「高级 → 网关与中枢」填上 BE6500 的 IP 与 SSH 凭据并开启「硬件中枢快速直连」，即可绕过外部 mTLS 实现 **`<5 ms`** 往返直控全屋米家设备；
- **搭配 [XiaomiHub](https://github.com/elvin-li/xiaomihub)**：在 HAOS / Linux / Mac 上部署 XiaomiHub 作为这台 BE6500 主中枢的**异机热备网关**，万一路由器断电重启或检修，XiaomiHub 自动接管并在路由器恢复后自动交还。

![小米中枢拆包](screenshots/04-mihub-runc.png)

---

## 4. 双 WAN 分流（mwan3）与单 WAN 通用场景

> 说明：`v1.0+` 已兼容单 WAN 与 DHCP 通用家用网络（单宽带环境下不会误报双 WAN 错误）。

如果你接入了两条宽带（如电信 + 移动/联通）：
- 进入 **🔀 双 WAN 分流**：
  - **按 MAC 绑线**：指定某台 NAS、电脑或游戏主机固定走指定宽带出口；
  - **按域名绑线（`dnsmasq + ipset`）**：指定网盘、公司内网域名走特定线路；
  - **端口分流与 ShellCrash 旁路**：合理划分代理流量与直连端口的负载均衡或主备切换。

---

## 5. WireGuard 服务端与 DDNS

- **🔐 WireGuard**：在网页端一键生成服务端/客户端密钥对并直接生成离线二维码（使用本地 `qrcode.js`，不把密钥发往任何在线二维码接口），手机 WireGuard App 扫码即可回家访问 NAS 与 Home Assistant。
- **🌍 DDNS**：集成 `dual-ddns.sh` 状态与跟随当前主线路的动态域名管理与日志查看。

---

## 6. 接口无线、诊断监控、一键体检与备份

- **🌐 接口与无线**：查看物理网口 VLAN 状态、网络接口详情、Wi-Fi 射频信道与已连接客户端列表；
- **🩺 诊断与监控**：直接在网页做 ping / DNS / 路由 / 测速排查、进程实时监控及查看 mwan3 / PPPoE / WireGuard / 告警日志；
- **⚡ 优化与固化**：调整 mwan3/告警参数、管理开机自启固化、一键系统体检优化与节能模式；
- **⚙️ 系统信息**：查看系统只读运行详情，并可**一键打包下载完整配置备份**（建议在折腾大型配置或官方固件升级前先下载留档）。
