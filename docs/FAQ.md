# BE6500 统一 Web 管理面板常见问题解答 / FAQ & Troubleshooting

这里汇总了解锁 SSH、安装加速、ShellCrash、小米中枢 `runc` 拆包与升级维护中的常见问题。

---

## 一、开启 SSH 与安装阶段

### 1. 浏览器获取 `stok` 注入命令开启 SSH 失败了怎么办？
较新版本的 BE6500 / BE6500Pro 官方固件可能封堵了早期 `arn_switch` 接口注入。请直接改用 **方式 A：`xmir-patcher`**（开源工具，输入路由器 IP 与管理密码即可按菜单解锁 SSH），解锁成功后同样可直接执行 `install.sh`。

### 2. 路由器国内网络执行 `curl ... install.sh` 卡住或下载失败怎么办？
请务必使用带 `GH_PROXY` 镜像加速的安装命令，同时在安装 ShellCrash 时配合 `SHELLCRASH_SOURCE=jsdelivr`（默认）或 `ghproxy`：
```sh
GH_PROXY="https://gh-proxy.com/" curl -fsSL https://gh-proxy.com/https://raw.githubusercontent.com/elvin-li/be6500-panel/main/install.sh | sh
```

### 3. 安装完成后 `:7777` 面板的登录密码是什么？安装脚本会改掉我的路由器密码吗？
**绝不会修改你的系统密码。** `:7777` 面板直接调用 `openssl passwd` 比对 `/etc/shadow` 里的系统 root hash，因此请直接使用你**登录 SSH 的 root 密码（或路由器后台管理密码）**登录即可。

### 4. 安装脚本提示成功，但浏览器打不开 `http://192.168.31.1:7777` 怎么排查？
1. 确认路由器 LAN IP 是否改成了非 `192.168.31.1`（例如 `10.0.0.1`），请访问实际的 `http://<路由器LAN_IP>:7777`；
2. SSH 上去查看服务健康检查与启动日志：
   ```sh
   cat /tmp/wan2admin_start.log
   curl -s http://127.0.0.1:7777/cgi-bin/api.sh?action=ping || curl -s http://127.0.0.1:17777/cgi-bin/api.sh?action=ping
   ```
3. 确认你电脑与路由器处于同一 LAN 网段且未被访客网络隔离。

---

## 二、小米中枢 `runc` 拆包与固件升级

### 5. 开启「小米中枢 Tier-2 `runc` 拆包」后会丢失米家设备、本地自动化或破坏原厂中枢吗？
**不会丢失，且支持随时一键秒级回滚。** `runc` 拆包只是把原本由臃肿 `dockerd + containerd` 启动的官方 `miot_central` 容器改由轻量 `runc` + `tmpfs overlayfs` 直接运行，所有中枢持久数据原封保留，反而在省出 50~70 MB 内存的同时把运行时写盘全放到内存 `tmpfs` 中，大幅降低了闪存损耗。若不习惯，在网页【小米中枢拆包】点击「一键回滚原厂 Docker」即可恢复原状。

### 6. 路由器升级官方固件或重启后，SSH、面板和中枢拆包还会保留吗？
- **重启后**：面板全部文件保存在 `/data` 持久分区，配合 `firewall.wan2admin`、`/data/auto_start.sh`、`/data/auto_ssh/ssh_persist.sh` 与分钟级 cron 看门狗，重启自动恢复；
- **官方固件 OTA 升级后**：SSH 与 `/data` 数据依然保留，升级完建议登录 `:7777` 面板 → **🏠 小米中枢拆包** 点击一次 **「同步 Docker RootFS」**，让 `runc` 镜像同步到新固件自带的最新中枢版本。

### 7. 卸载面板前，处于 `runc` 拆包状态的小米中枢会怎样？
`uninstall.sh` 内置安全保护：检测到小米中枢正运行在 `runc` 模式时，会在卸载前**自动执行 `rollback_to_docker` 先回滚回原厂 `mi_docker`**，确保卸载面板后原厂中枢依然正常自愈运行。

---

## 三、兼容机型、单宽带与日常运维

### 8. 我家只有一条宽带（单 WAN），没有双 WAN，能装这个面板吗？
**完全可以。** 自重构版本起面板已全面支持 **单 WAN / DHCP / 普通家用拓扑**，仪表盘、ShellCrash 全网页控制台、WireGuard、SSH 固化与小米中枢 `runc` 拆包均可正常使用。

### 9. 卸载面板会把我的 ShellCrash 订阅、WireGuard 密钥或 mwan3 分流规则删掉吗？
**不会。** `uninstall.sh` 仅移除面板本身的文件、服务与 cron 钩子，你的 `/data/ShellCrash`、WireGuard 配置、mwan3 与防火墙基础配置全部原样保留。

### 10. 可以在 BE6500 / BE6500Pro 以外的小米路由器上安装吗？
**不建议。** 本项目内置的 `provider-sync` 为 `linux/arm64` 编译，且小米中枢 `runc` 拆包与网络接口脚本针对 **BE6500 / BE6500Pro** 的目录结构与内核适配；其他型号（如非 ARM64 架构或无内置中枢机型）可能缺少对应组件导致部分功能不可用。

### 11. 如何把面板升级到最新版本？
直接在路由器 SSH 再执行一次一键安装命令即可原地原子升级（`/data` 中的个人配置不受影响）。

### 12. 能否修改前端页面文字或自己打包发布修改版？
**禁止。** 请参阅仓库 [LICENSE](../LICENSE)：本项目仅授权个人用户在个人路由器上**原样下载安装使用**，严禁修改源码/界面、删除版权声明、创建衍生魔改版或用于任何商业/收费代装用途。
