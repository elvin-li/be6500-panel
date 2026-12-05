#!/bin/sh
# 2026-11-30 Tier 2 runc-aware central hub watchdog (replaces /etc/periodic/02_check_central.sh)

[ "$1" != "5min" ] && exit 0
[ "$(cat /proc/xiaoqiang/ft_mode 2>/dev/null)" = "1" ] && exit 0
[ "$(awk -F. '{print $1}' /proc/uptime 2>/dev/null || echo 0)" -lt "600" ] && exit 0
[ "$(uci -q get miio_ot.ot.bound)" != "1" ] && exit 0
[ -n "$(pidof central_software_pack.sh)" ] && exit 0

count=$(nvram get other_format_count)
[ -z "$count" ] && count=0

central_alive() {
    if [ ! -f /data/usr/optimize/.disable-runc-central ] && [ -x /data/usr/optimize/central-runc.sh ]; then
        /data/usr/optimize/central-runc.sh is_running && return 0
    fi
    [ -S /var/run/docker.sock ] && /data/docker/docker ps 2>/dev/null | grep -qsw miot_central && return 0
    return 1
}

for i in 1 2 3; do
    [ -f "/tmp/central_normal_stop" ] && exit 0
    if central_alive; then
        [ "$count" -gt 0 ] && {
            nvram set other_format_count=0
            nvram commit
        }
        exit 0
    fi
    if [ "$i" -eq 1 ] && [ ! -f /data/usr/optimize/.disable-runc-central ] && [ -x /data/usr/optimize/central-runc.sh ]; then
        logger -t 02_check_central "miot_central down in runc mode, attempting self-heal"
        /data/usr/optimize/central-runc.sh start >/dev/null 2>&1 || true
    fi
    sleep 20
done

# Fail-safe: fall back to stock mi_docker rather than triggering flash erase!
if [ ! -f /data/usr/optimize/.disable-runc-central ] && [ -x /data/usr/optimize/central-runc.sh ]; then
    logger -t 02_check_central "runc self-heal failed, falling back to stock mi_docker"
    /data/usr/optimize/central-runc.sh rollback_to_docker >/dev/null 2>&1 && exit 0
fi

count=$((count + 1))
[ "$count" -le 3 ] && {
    echo "FATAL: Central container not found, mtd erase other, count:$count." > /dev/console
    nvram set other_format_count=$count
    nvram commit
    reboot
}
