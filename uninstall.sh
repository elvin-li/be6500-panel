#!/bin/sh
# Copyright (c) 2026 Elvin Li (@elvin-li) — All Rights Reserved. Modification prohibited. See LICENSE.
# 卸载 BE6500 统一管理面板（保留用户 ShellCrash / WireGuard / mwan3 配置）

set -eu
echo "正在卸载 BE6500 管理面板..."

# 若小米中枢处于 runc 拆包模式，先回滚回原厂 docker 以免卸载脚本后失去自愈保护
if [ -x /data/usr/optimize/central-runc.sh ] && /data/usr/optimize/central-runc.sh is_running >/dev/null 2>&1; then
    echo "检测到小米中枢处于 runc 模式，正在回滚至原厂 mi_docker..."
    /data/usr/optimize/central-runc.sh rollback_to_docker || true
fi

if [ -x /etc/init.d/wan2admin ]; then
    /etc/init.d/wan2admin stop >/dev/null 2>&1 || true
    /etc/init.d/wan2admin disable >/dev/null 2>&1 || true
fi
pkill -f "uhttpd.*0\.0\.0\.0:7777" 2>/dev/null || true
pkill -f "uhttpd.*127\.0\.0\.1:17777" 2>/dev/null || true

if uci -q get firewall.wan2admin.path >/dev/null 2>&1; then
    uci delete firewall.wan2admin 2>/dev/null || true
    uci commit firewall >/dev/null 2>&1 || true
fi

if [ -f /etc/crontabs/root ]; then
    awk '!/wan2admin-cron|central-runc\.sh/' /etc/crontabs/root > /tmp/.cron.uninst.$$ 2>/dev/null && \
        mv /tmp/.cron.uninst.$$ /etc/crontabs/root || rm -f /tmp/.cron.uninst.$$
    /etc/init.d/cron restart >/dev/null 2>&1 || true
fi

if [ -f /data/auto_start.sh ]; then
    awk '!/wan2admin_init\.sh|central-runc\.sh/' /data/auto_start.sh > /tmp/.as.uninst.$$ 2>/dev/null && \
        mv /tmp/.as.uninst.$$ /data/auto_start.sh || rm -f /tmp/.as.uninst.$$
fi

rm -rf /data/usr/www /data/wan2admin_init.sh /etc/init.d/wan2admin \
    /data/usr/bin/provider-sync /data/usr/bin/shellcrash-align.sh /data/usr/bin/wan2admin-cron.sh \
    /data/usr/optimize/central-runc.sh /data/usr/optimize/02_check_central.sh \
    /data/usr/optimize/central_software_pack.sh /data/usr/optimize/miot_centralctld_hook.sh \
    /data/usr/optimize/rollback-tier2.sh /tmp/wan2admin_* 2>/dev/null || true

echo "✅ 面板已卸载（ShellCrash / WireGuard / 网络配置均原样保留）。"
