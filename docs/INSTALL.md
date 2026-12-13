# BE6500 统一 Web 管理面板（`:7777`）安装与卸载手册 / Installation Guide

本文档覆盖小米 BE6500 / BE6500Pro 解锁 SSH、一键安装环境变量参数、国内网络加速、安装后健康检查、升级以及无损卸载全流程。日常 11 大模块操作请看 [功能使用教程](TUTORIAL.md)，常见报错排查请看 [常见问题](FAQ.md)。

---

## 一、适用机型与前提条件

| 检查项 | 要求说明 |
| --- | --- |
| **适用机型** | **小米路由器 BE6500 / BE6500Pro**（ARM64 / `aarch64` OpenWrt/MiWiFi 固件；内置 `provider-sync` 针对 `linux/arm64` 编译） |
| **系统依赖** | 已解锁 SSH（`root` 权限）、`/data` 持久分区可写、具备 `/usr/sbin/uhttpd` 及 `curl` 或 `wget` |
| **拓扑兼容** | 同时适配 **双 WAN（mwan3 分流）** 与 **单 WAN / DHCP 通用家用网络** |

---

## 二、前置步骤：开启 SSH / 获取 `root` 权限

如果尚未开启 SSH，任选以下一种方式（后续执行 `install.sh` 会自动固化 SSH 权限，**绝不修改你的 root 密码**）：

### 方式 A：`xmir-patcher`（推荐，兼容最新官方固件）
1. 在电脑端下载开源工具 `xmir-patcher` 并运行；
2. 输入路由器局域网 IP（原厂默认 `192.168.31.1`）与网页后台管理密码；
3. 按菜单一键解锁 SSH 并获取 `root` 登录权限。

### 方式 B：浏览器 `stok` 命令注入（经典方式）
1. 浏览器登录小米路由器后台（例如 `http://192.168.31.1`），从浏览器地址栏复制 `;stok=` 与 `/web` 之间的字符串记为 `<STOK>`；
2. 在电脑终端依次执行以下 4 条命令开启临时 SSH：
   ```sh
   curl -X POST "http://192.168.31.1/cgi-bin/luci/;stok=<STOK>/api/misystem/arn_switch" -d "open=1&model=1&level=%0Anvram%20set%20ssh_en%3D1%0A"
   curl -X POST "http://192.168.31.1/cgi-bin/luci/;stok=<STOK>/api/misystem/arn_switch" -d "open=1&model=1&level=%0Anvram%20commit%0A"
   curl -X POST "http://192.168.31.1/cgi-bin/luci/;stok=<STOK>/api/misystem/arn_switch" -d "open=1&model=1&level=%0Ased%20-i%20's%2Fchannel%3D.*%2Fchannel%3D%22debug%22%2Fg'%20%2Fetc%2Finit.d%2Fdropbear%0A"
   curl -X POST "http://192.168.31.1/cgi-bin/luci/;stok=<STOK>/api/misystem/arn_switch" -d "open=1&model=1&level=%0A%2Fetc%2Finit.d%2Fdropbear%20start%0A"
   ```
3. 访问 [https://miwifi.dev/ssh](https://miwifi.dev/ssh) 输入路由器底部 **SN 码** 算出 `root` 密码，然后 `ssh root@192.168.31.1` 登录。

---

## 三、SSH 一键安装与全部环境变量参数

登录路由器 SSH 后执行以下任意一条命令（安装包失败时会自动从 `Releases` 回退至 `main/dist/be6500-panel-arm64.tar.gz`）：

```sh
# 1. 标准一键安装（直连 GitHub）
curl -fsSL https://raw.githubusercontent.com/elvin-li/be6500-panel/main/install.sh | sh

# 2. 国内网络镜像加速安装（推荐国内用户）
GH_PROXY="https://gh-proxy.com/" curl -fsSL https://gh-proxy.com/https://raw.githubusercontent.com/elvin-li/be6500-panel/main/install.sh | sh

# 3. 安装面板的同时自动安装 ShellCrash
WITH_SHELLCRASH=1 GH_PROXY="https://gh-proxy.com/" curl -fsSL https://gh-proxy.com/https://raw.githubusercontent.com/elvin-li/be6500-panel/main/install.sh | sh
```

### 可选环境变量一览

| 环境变量 | 默认值 | 说明 |
| --- | --- | --- |
| `GH_PROXY` | `""`（空） | GitHub 加速前缀（如 `"https://gh-proxy.com/"`） |
| `PANEL_VERSION` | `v1.0.0` | 指定拉取的 Release 标签（未命中时自动回退仓库 `main/dist` 最新包） |
| `WITH_SHELLCRASH` | `auto` | `1` 强制安装 ShellCrash；`auto` 按需检测；安装完也可直接在面板【ShellCrash】页一键点击安装 |
| `SHELLCRASH_SOURCE` | `jsdelivr` | ShellCrash 下载源：`jsdelivr`（`testingcf.jsdelivr.net`）、`github` 或 `ghproxy` |
| `PERSIST_SSH` | `1` | `1` 自动部署 `/data/auto_ssh/ssh_persist.sh`（固化 `ssh_en=1`/`telnet_en=1`/`uart_en=1`/`boot_wait=on` 并注册防火墙自启，绝不改密码）；传 `0` 跳过 |

---

## 四、安装后健康检查与访问

1. 安装脚本第 `[4/4]` 步会自动向本地服务发起 ping 自检：
   - 原生模式监听 `7777` 端口；如果路由器已有 `nginx` 反代 `:7777`，`uhttpd` 自动监听回环 `17777` 避免端口冲突。
   - 若自检失败，查看 `/tmp/wan2admin_start.log` 定位原因。
2. 浏览器访问 `http://<路由器LAN_IP>:7777`（例如 `http://192.168.31.1:7777`）。
3. 使用路由器系统 **`root` / 后台管理密码** 登录（后端直接通过 `openssl passwd` 比对 `/etc/shadow` 校验）。

---

## 五、原地升级与安全无损卸载

- **原地升级**：重新执行一遍上面的 `install.sh` 一键命令即可原子覆盖前端与 CGI 脚本，你已配置的 ShellCrash 订阅/规则、WireGuard 密钥、mwan3 分流策略与面板参数全部完整保留。
- **无损卸载**：
  ```sh
  curl -fsSL https://raw.githubusercontent.com/elvin-li/be6500-panel/main/uninstall.sh | sh
  # 国内加速：
  curl -fsSL https://gh-proxy.com/https://raw.githubusercontent.com/elvin-li/be6500-panel/main/uninstall.sh | sh
  ```
  `uninstall.sh` 在删除面板前会**自动检测小米中枢是否处于 `runc` 拆包模式，并先安全回滚回原厂 `mi_docker`**，同时**原样保留**你的 ShellCrash、WireGuard、mwan3 与网络配置。
