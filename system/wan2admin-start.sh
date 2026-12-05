#!/bin/sh
# Copyright (c) 2026 Elvin Li (@elvin-li) — All Rights Reserved. Modification prohibited. See LICENSE.
# 持久化启动器：/data 保留，/etc/init.d 可被系统重置后重建。

DOCROOT=/data/usr/www
INIT=/etc/init.d/wan2admin
CRON_SCRIPT=/data/usr/bin/wan2admin-cron.sh
LOG=/tmp/wan2admin_start.log

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "$LOG" 2>/dev/null
}

resolve_listen() {
    if [ -f /etc/nginx/conf.d/7777.conf ] && pidof nginx >/dev/null 2>&1; then
        echo "127.0.0.1:17777"
    else
        echo "0.0.0.0:7777"
    fi
}

is_running() {
    pgrep -f "uhttpd.*(0\.0\.0\.0:7777|127\.0\.0\.1:17777)" >/dev/null 2>&1
}

write_init() {
    mkdir -p /etc/init.d
    TMP_INIT=/tmp/wan2admin.init.$$
    if ! cat > "$TMP_INIT" 2>/dev/null <<'INITEOF'
#!/bin/sh /etc/rc.common
# /etc/init.d/wan2admin
# Copyright (c) 2026 Elvin Li (@elvin-li) — All Rights Reserved. Modification prohibited. See LICENSE.
# 路由器管理面板 - 独立 uhttpd 实例（默认 0.0.0.0:7777；若存在 nginx :7777 反代则自动绑定 127.0.0.1:17777）

START=99
STOP=10
USE_PROCD=1

DOCROOT=/data/usr/www

resolve_listen() {
    if [ -f /etc/nginx/conf.d/7777.conf ] && pidof nginx >/dev/null 2>&1; then
        echo "127.0.0.1:17777"
    else
        echo "0.0.0.0:7777"
    fi
}

start_service() {
    [ ! -d "$DOCROOT" ] && return 1
    local listen
    listen=$(resolve_listen)
    procd_open_instance wan2admin
    procd_set_param command /usr/sbin/uhttpd \
        -f \
        -p "$listen" \
        -h "$DOCROOT" \
        -I index.html \
        -A 60 \
        -T 30 \
        -n 10 \
        -N 50 \
        -k 30 \
        -i .sh=/bin/sh
    procd_set_param respawn 3600 5 5
    procd_set_param stderr 1
    procd_set_param stdout 1
    procd_close_instance
}

stop_service() {
    pkill -f "uhttpd.*0\.0\.0\.0:7777" 2>/dev/null
    pkill -f "uhttpd.*127\.0\.0\.1:17777" 2>/dev/null
}

reload_service() {
    stop
    sleep 1
    start
}
INITEOF
    then
        rm -f "$TMP_INIT"
        log "write_init: stage to /tmp failed (disk full?), kept existing init"
        return 1
    fi
    if [ ! -f "$INIT" ] || ! cmp -s "$TMP_INIT" "$INIT" 2>/dev/null; then
        cp "$TMP_INIT" "$INIT"
    fi
    rm -f "$TMP_INIT"
    [ -x "$INIT" ] || chmod +x "$INIT"
    ls /etc/rc.d/S*wan2admin >/dev/null 2>&1 || "$INIT" enable >/dev/null 2>&1 || true
}

ensure_cron() {
    mkdir -p /etc/crontabs
    if ! grep -q "wan2admin-cron" /etc/crontabs/root 2>/dev/null; then
        _CSZ=""
        [ -f /etc/crontabs/root ] && { _CSZ=$(wc -c < /etc/crontabs/root 2>/dev/null); case "$_CSZ" in "") _CSZ="?" ;; *[!0-9]*) _CSZ="?" ;; esac; }
        [ -s /etc/crontabs/root ] && [ -n "$(tail -c 1 /etc/crontabs/root 2>/dev/null)" ] && echo >> /etc/crontabs/root
        if echo "* * * * * $CRON_SCRIPT >/dev/null 2>&1" >> /etc/crontabs/root; then
            /etc/init.d/cron restart >/dev/null 2>&1 || true
        else
            case "$_CSZ" in
                "") rm -f /etc/crontabs/root 2>/dev/null ;;
                *[!0-9]*) ;;
                *) dd if=/dev/null of=/etc/crontabs/root bs=1 seek="$_CSZ" 2>/dev/null ;;
            esac
            log "ensure_cron: crontab append failed (disk full?), rolled back"
        fi
    fi
}

ensure_firewall_include() {
    CUR_PATH=$(uci -q get firewall.wan2admin.path 2>/dev/null)
    CUR_ENABLED=$(uci -q get firewall.wan2admin.enabled 2>/dev/null)
    [ "$CUR_PATH" = "/data/wan2admin_init.sh" ] && [ "$CUR_ENABLED" != "0" ] && return 0
    uci delete firewall.wan2admin 2>/dev/null || true
    uci set firewall.wan2admin=include
    uci set firewall.wan2admin.type="script"
    uci set firewall.wan2admin.path="/data/wan2admin_init.sh"
    uci set firewall.wan2admin.enabled="1"
    _FWS="/tmp/wan2admin_ucisnap.fw.$$"
    true > "$_FWS" 2>/dev/null
    chmod 600 "$_FWS" 2>/dev/null
    cat /etc/config/firewall >> "$_FWS" 2>/dev/null
    _FWPRE=$(uci -q show firewall 2>/dev/null | grep -c '^firewall\.')
    uci commit firewall >/dev/null 2>&1 || true
    _FWPOST=$(uci -q show firewall 2>/dev/null | grep -c '^firewall\.')
    if [ "$_FWPOST" != "$_FWPRE" ] || [ "$(uci -q get firewall.wan2admin.path 2>/dev/null)" != "/data/wan2admin_init.sh" ]; then
        if [ -s "$_FWS" ]; then
            cmp -s "$_FWS" /etc/config/firewall 2>/dev/null || cat "$_FWS" > /etc/config/firewall 2>/dev/null
        fi
        uci -q revert firewall 2>/dev/null || true
        log "ensure_firewall_include: uci commit failed (disk full?), restored /etc/config/firewall"
    fi
    rm -f "$_FWS" 2>/dev/null
}

ensure_auto_start() {
    if [ ! -f /data/auto_start.sh ]; then
        echo "#用于自定义需要开机启动的功能或者命令，会在开机后自动运行" > /data/auto_start.sh
    fi
    if grep -q '^[^#]*wan2admin_init\.sh' /data/auto_start.sh 2>/dev/null; then
        [ -x /data/auto_start.sh ] || chmod +x /data/auto_start.sh 2>/dev/null || true
        return 0
    fi
    if grep -q 'wan2admin_init\.sh' /data/auto_start.sh 2>/dev/null; then
        TMP=/tmp/wan2admin_autostart.$$
        awk '
            !done && /^[[:space:]]*#/ && /wan2admin_init\.sh/ {
                sub(/^[[:space:]]*#[[:space:]]*/, "")
                done = 1
            }
            { print }
        ' /data/auto_start.sh > "$TMP" && mv "$TMP" /data/auto_start.sh
        rm -f "$TMP"
    else
        _ASZ=""
        [ -f /data/auto_start.sh ] && { _ASZ=$(wc -c < /data/auto_start.sh 2>/dev/null); case "$_ASZ" in "") _ASZ="?" ;; *[!0-9]*) _ASZ="?" ;; esac; }
        [ -s /data/auto_start.sh ] && [ -n "$(tail -c 1 /data/auto_start.sh 2>/dev/null)" ] && echo >> /data/auto_start.sh
        if ! echo "/data/wan2admin_init.sh check >/dev/null 2>&1 & # wan2admin" >> /data/auto_start.sh; then
            case "$_ASZ" in
                "") rm -f /data/auto_start.sh 2>/dev/null ;;
                *[!0-9]*) ;;
                *) dd if=/dev/null of=/data/auto_start.sh bs=1 seek="$_ASZ" 2>/dev/null ;;
            esac
            log "ensure_auto_start: append failed (disk full?), rolled back"
        fi
    fi
    [ -x /data/auto_start.sh ] || chmod +x /data/auto_start.sh 2>/dev/null || true
}

restore_wan2_dnsmasq() {
    [ -f /etc/dnsmasq.d/wan2_baidu.conf ] && return 0
    grep -q "^ipset=" /data/usr/wan2admin_baidu.conf 2>/dev/null || return 0
    mkdir -p /etc/dnsmasq.d
    cp /data/usr/wan2admin_baidu.conf /etc/dnsmasq.d/wan2_baidu.conf 2>/dev/null || return 0
    /etc/init.d/dnsmasq restart >/dev/null 2>&1 || true
}

start_direct() {
    [ -d "$DOCROOT" ] || { log "docroot missing: $DOCROOT"; return 1; }
    LISTEN=$(resolve_listen)
    /usr/sbin/uhttpd \
        -f \
        -p "$LISTEN" \
        -h "$DOCROOT" \
        -I index.html \
        -A 60 \
        -T 30 \
        -n 10 \
        -N 50 \
        -k 30 \
        -i .sh=/bin/sh >> "$LOG" 2>&1 &
}

start_panel() {
    if is_running; then
        return 0
    fi
    write_init
    "$INIT" restart >/dev/null 2>&1 || start_direct
    sleep 1
    if is_running; then
        log "wan2admin started on $(resolve_listen)"
        return 0
    fi
    start_direct
    sleep 1
    if is_running; then
        log "wan2admin started via direct fallback on $(resolve_listen)"
        return 0
    fi
    log "failed to start wan2admin"
    return 1
}

case "$1" in
    install)
        write_init
        ensure_cron
        ensure_firewall_include
        ensure_auto_start
        restore_wan2_dnsmasq
        start_panel
        ;;
    start|check|"")
        if [ -f /data/usr/wan2admin_persist.off ]; then
            log "persist disabled, skip"
            exit 0
        fi
        write_init
        ensure_cron
        ensure_firewall_include
        ensure_auto_start
        restore_wan2_dnsmasq
        start_panel
        ;;
    *)
        echo "usage: $0 [install|start|check]" >&2
        exit 2
        ;;
esac
