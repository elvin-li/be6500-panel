#!/bin/sh
# Copyright (c) 2026 Elvin Li (@elvin-li) — All Rights Reserved. Modification prohibited. See LICENSE.
# 路由器每分钟巡检脚本（crontab 调度）：检查未知设备、异常连接数、WAN IP 变化与关键服务状态，
# 触发告警后写入日志并异步推送 Telegram，每 5 分钟执行一次临时文件 GC 与日志截断。

ALERT_LOG=/tmp/wan2admin_alerts.log
ERROR_LOG=/tmp/wan2admin_errors.log
# 已知设备清单存放在 docroot 之外，防止被 uhttpd 未认证直接读取
KNOWN_DEVICES_FILE=/data/usr/wan2admin_known_devices
SEEN_DEVICES_FILE=/tmp/wan2admin_seen_devices
HEARTBEAT_FILE=/tmp/wan2admin_cron.last
LOCK_FILE=/tmp/wan2admin_cron.lock

# 单实例并发锁：上一轮未结束时跳过本轮，防止状态文件与告警竞争
exec 9>>"$LOCK_FILE"
flock -n 9 || {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] cron skipped: previous run still active" >> "$ERROR_LOG" 2>/dev/null
    exit 0
}

NOW=$(date +%s)

# 使用内建 read 读取单行状态文件到 _V（零 fork）；缺文件返回默认值 $2
_rd() {
    _V="$2"
    if [ -f "$1" ]; then
        _V=""
        { read -r _V < "$1"; } 2>/dev/null
    fi
}

# 按行数上限 $2 截断文件 $1 到保留末尾 $3 行（同目录 tmp+mv 原子替换）
cap_lines() {
    [ -f "$1" ] || return 0
    _CL=$(wc -l < "$1" 2>/dev/null)
    set -- "$1" "$2" "$3" $_CL
    _CL=$4
    case "$_CL" in ''|*[!0-9]*) return 0 ;; esac
    if [ "$_CL" -gt "$2" ]; then
        tail -"$3" "$1" > "$1.tmp.$$" 2>/dev/null && mv "$1.tmp.$$" "$1" 2>/dev/null
    fi
}

# 写入心跳时间戳供 sys_health 判断巡检活性
printf '%s\n' "$NOW" > "$HEARTBEAT_FILE" 2>/dev/null

# 小米固件重启后可能清除 /etc/init.d/wan2admin：每 5 分钟完整自检一次，面板或 init 缺失时立即拉起。
# /data/usr/wan2admin_persist.off 存在时表示用户关闭固化，跳过自愈。
PERSIST_LAST_FILE=/tmp/wan2admin_persist_check.last
_rd "$PERSIST_LAST_FILE" 0; PERSIST_LAST="$_V"
if [ ! -f /data/usr/wan2admin_persist.off ] && { ! pgrep -f "uhttpd.*(0\.0\.0\.0:7777|127\.0\.0\.1:17777)" >/dev/null 2>&1 || \
   [ ! -x /etc/init.d/wan2admin ] || \
   [ "$((NOW - PERSIST_LAST))" -gt 300 ]; }; then
    if [ -x /data/wan2admin_init.sh ]; then
        # 后台并行执行自检并用 9>&- 切断锁 fd 继承，避免直启守护进程长期持有 cron.lock
        ( /data/wan2admin_init.sh check >/dev/null 2>&1 9>&-
          printf '%s\n' "$NOW" > "$PERSIST_LAST_FILE" 2>/dev/null ) &
    fi
fi

log_alert() {
    KEY="$1"; LEVEL="$2"; MSG="$3"
    ANOW=$(date +%s)
    # 只扫描末尾 200 行以控制开销，并用 index() 字面匹配 key
    LAST=""
    [ -s "$ALERT_LOG" ] && LAST=$(tail -200 "$ALERT_LOG" 2>/dev/null | awk -F'|' -v k="|$KEY|" 'index($0,k){l=$1} END{print l}')
    # 损坏或行粘连导致首字段非纯数字或超过 10 位（epoch 位数）时视同无记录，避免算术报错或永久静默
    case "$LAST" in *[!0-9]*) LAST="" ;; esac
    [ "${#LAST}" -gt 10 ] && LAST=""
    if [ -z "$LAST" ] || [ $((ANOW - LAST)) -gt 3600 ]; then
        printf '%s|%s|%s|%s\n' "$ANOW" "$KEY" "$LEVEL" "$MSG" >> "$ALERT_LOG"
        tg_push "$MSG"
        cap_lines "$ALERT_LOG" 600 500
    fi
}

# 异步推送 Telegram 告警（每轮最多 4 路并发并在脚本末尾 wait）；每个巡检周期仅读取一次 UCI 配置
TG_LOADED=""
TG_N=0
tg_push() {
    if [ -z "$TG_LOADED" ]; then
        TG_TOKEN=$(uci -q get wan2admin.tg.token 2>/dev/null)
        TG_CHAT=$(uci -q get wan2admin.tg.chat_id 2>/dev/null)
        TG_ENABLED=$(uci -q get wan2admin.tg.enabled 2>/dev/null)
        TG_LOADED=1
    fi
    [ "$TG_ENABLED" != "1" ] || [ -z "$TG_TOKEN" ] || [ -z "$TG_CHAT" ] && return
    curl -s --max-time 8 "https://api.telegram.org/bot${TG_TOKEN}/sendMessage" \
        -d "chat_id=${TG_CHAT}" \
        --data-urlencode "text=🚨 $1" >/dev/null 2>&1 </dev/null &
    TG_N=$((TG_N + 1))
    if [ "$TG_N" -ge 4 ]; then
        wait
        TG_N=0
    fi
}

# 1. 检查未知设备（新 MAC 接入）：单次 awk 完成 known/seen 关联、去重与 IP/主机名白名单清洗
# 若 docroot 仍存在迁移源点文件且新清单尚不存在，先迁移再补空文件
if [ ! -f "$KNOWN_DEVICES_FILE" ] && [ -f /data/usr/www/.known_devices ]; then
    mv /data/usr/www/.known_devices "$KNOWN_DEVICES_FILE" 2>/dev/null
fi
[ ! -f "$KNOWN_DEVICES_FILE" ] && : > "$KNOWN_DEVICES_FILE"
[ ! -f "$SEEN_DEVICES_FILE" ] && : > "$SEEN_DEVICES_FILE"
NEW_MACS=$(awk '
    FILENAME ~ /known_devices$/ { known[toupper($1)] = 1; next }
    FILENAME ~ /seen_devices$/  { seen[toupper($1)] = 1; next }
    {
        mac = toupper($2); ip = $3; host = $4
        if (mac !~ /^[0-9A-F]{2}(:[0-9A-F]{2}){5}$/) next
        if (mac in known || mac in seen || mac in dup) next
        dup[mac] = 1
        if (host == "*") host = ""
        gsub(/[^0-9.]/, "", ip);            ip = substr(ip, 1, 15)
        gsub(/[^a-zA-Z0-9._-]/, "", host);  host = substr(host, 1, 32)
        printf "%s|%s|%s\n", mac, ip, host
    }
' "$KNOWN_DEVICES_FILE" "$SEEN_DEVICES_FILE" /tmp/dhcp.leases 2>/dev/null)
if [ -n "$NEW_MACS" ]; then
    TMP_NEW=/tmp/_current_macs.$$
    printf '%s\n' "$NEW_MACS" > "$TMP_NEW"
    while IFS='|' read mac ip host; do
        [ -z "$mac" ] && continue
        printf '%s\n' "$mac" >> "$SEEN_DEVICES_FILE"
        log_alert "newdev:$mac" "warn" "新设备介入: $mac ($ip $host)"
    done < "$TMP_NEW"
    rm -f "$TMP_NEW"
fi

# 2. 检查连接数高的设备：conntrack 扫描限频为每 2 分钟一次
CONN_LAST_FILE=/tmp/wan2admin_conn_scan.last
_rd "$CONN_LAST_FILE" 0; CONN_LAST="$_V"
if [ "$((NOW - CONN_LAST))" -gt 120 ]; then
    printf '%s\n' "$NOW" > "$CONN_LAST_FILE" 2>/dev/null
    THRESHOLD_CONN=$(uci -q get wan2admin.alert.conn_threshold 2>/dev/null || echo 200)
    case "$THRESHOLD_CONN" in ''|*[!0-9]*) THRESHOLD_CONN=200 ;; esac
    [ "${#THRESHOLD_CONN}" -le 6 ] || THRESHOLD_CONN=200
    # 单次 awk 同时完成 conntrack 聚合、IPv4 校验与 dhcp.leases 首条主机名关联清洗
    NEW_ALERT=$(awk -F'src=' -v t="$THRESHOLD_CONN" '
        BEGIN {
            while ((getline line < "/tmp/dhcp.leases") > 0) {
                split(line, lf, " ")
                if (lf[3] != "" && !(lf[3] in hn)) hn[lf[3]] = lf[4]
            }
            close("/tmp/dhcp.leases")
        }
        /ESTABLISHED|SYN_SENT/ {
            for(i=1;i<=NF;i++) if($i~/^(192\.168\.|10\.|172\.(1[6-9]|2[0-9]|3[01])\.)/) {split($i,a," "); ip=a[1]; n[ip]++}
        }
        END {
            for (ip in n) if(n[ip]>t+0) {
                if (ip !~ /^[0-9]{1,3}(\.[0-9]{1,3}){3}$/) continue
                h = hn[ip]; gsub(/[^a-zA-Z0-9._-]/, "", h); h = substr(h, 1, 32)
                printf "%s %d %s\n", ip, n[ip], h
            }
        }
    ' /proc/net/nf_conntrack 2>/dev/null)
    if [ -n "$NEW_ALERT" ]; then
        TMP_ALERT=/tmp/_alert_conn.$$
        printf '%s\n' "$NEW_ALERT" > "$TMP_ALERT"
        while read ip conn HOST; do
            [ -z "$ip" ] && continue
            log_alert "conn:$ip" "warn" "设备 $ip${HOST:+ ($HOST)} 连接数 $conn 异常高（阈值 $THRESHOLD_CONN）"
        done < "$TMP_ALERT"
        rm -f "$TMP_ALERT"
    fi
fi

# 3. 检查 WAN IP 变化（支持 PPPoE / DHCP / Static；未配置双 WAN 时跳过 wan_2）
cron_wan_l3_dev() {
    _w="$1"; _cands="$1"; _dev=""
    [ "$_w" = "wan_2" ] && _cands="wan_2 wan2"
    for _n in $_cands; do
        _dev=$(ubus call "network.interface.${_n}" status 2>/dev/null | sed -n 's/.*"l3_device": *"\([^"]*\)".*/\1/p')
        [ -n "$_dev" ] && [ -d "/sys/class/net/$_dev" ] && { printf '%s' "$_dev"; return 0; }
        [ -d "/sys/class/net/pppoe-${_n}" ] && { printf '%s' "pppoe-${_n}"; return 0; }
        for _k in device ifname; do
            _dev=$(uci -q get "network.${_n}.${_k}" 2>/dev/null)
            _dev=${_dev%% *}
            [ -n "$_dev" ] && [ -d "/sys/class/net/$_dev" ] && { printf '%s' "$_dev"; return 0; }
        done
    done
    if [ "$_w" = "wan" ]; then
        _dev=$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev"){d=$(i+1); if(d !~ /^(wg|tun|utun|lo)/){print d; exit}}}')
        [ -n "$_dev" ] && [ -d "/sys/class/net/$_dev" ] && { printf '%s' "$_dev"; return 0; }
    fi
    return 1
}

for w in wan wan_2; do
    if [ "$w" = "wan_2" ]; then
        uci -q get network.wan_2 >/dev/null 2>&1 || uci -q get network.wan2 >/dev/null 2>&1 || [ -d /sys/class/net/pppoe-wan_2 ] || continue
    fi
    WDEV=$(cron_wan_l3_dev "$w" || true)
    CUR_IP=""
    if [ -n "$WDEV" ]; then
        CUR_IP=$(ip -4 addr show dev "$WDEV" 2>/dev/null | awk '/inet /{sub(/\/.*/, "", $2); print $2; exit}')
        if [ -z "$CUR_IP" ]; then
            IFC=$(ifconfig "$WDEV" 2>/dev/null)
            case "$IFC" in
                *"inet addr:"*) CUR_IP=${IFC#*"inet addr:"}; CUR_IP=${CUR_IP%%[!0-9.]*} ;;
            esac
        fi
    fi
    FILE=/tmp/wan2admin_last_${w}_ip
    _rd "$FILE" ""; LAST_IP="$_V"
    # WAN 离线告警
    if [ -z "$CUR_IP" ] && [ -n "$LAST_IP" ]; then
        log_alert "wandown:$w" "err" "$w 离线！原 IP $LAST_IP，现已断"
        : > "$FILE"
        continue
    fi
    # WAN 恢复在线
    if [ -n "$CUR_IP" ] && [ -z "$LAST_IP" ]; then
        log_alert "wanup:$w" "info" "$w 已恢复在线，IP = $CUR_IP"
    fi
    # WAN IP 变化
    if [ -n "$CUR_IP" ] && [ -n "$LAST_IP" ] && [ "$LAST_IP" != "$CUR_IP" ]; then
        log_alert "wanip:$w" "info" "公网 IP 变化: $w $LAST_IP -> $CUR_IP"
    fi
    [ -n "$CUR_IP" ] && [ "$CUR_IP" != "$LAST_IP" ] && printf '%s\n' "$CUR_IP" > "$FILE"
done

# 4. 检查已安装的关键服务状态
SVC_LINE=$(ps w 2>/dev/null | awk '
    /mwan3track/ && !/awk/ { m=1 }
    /wireguard-go/ && !/awk/ { w=1 }
    /ddns-go/ && !/awk/ { d=1 }
    /CrashCore/ && !/awk/ { c=1 }
    /AdGuardHome\/agh -c/ && !/awk/ { a=1 }
    END { printf "%d %d %d %d %d", m+0, w+0, d+0, c+0, a+0 }
')
set -- $SVC_LINE
DUAL=0
grep -q '/data/usr/optimize/dual-ddns.sh' /etc/crontabs/root 2>/dev/null && DUAL=1
service_state() {
    SVC="$1"; NEW="$2"; FILE="/tmp/wan2admin_svc_${SVC}"
    _rd "$FILE" ""; OLD="$_V"
    [ "$OLD" = "$NEW" ] && return
    [ "$NEW" = "1" ] && [ "$OLD" = "0" ] && log_alert "svcup:$SVC" "info" "服务 $SVC 已恢复"
    [ "$NEW" = "0" ] && [ "$OLD" = "1" ] && log_alert "svcdown:$SVC" "err" "服务 $SVC 异常停止"
    printf '%s\n' "$NEW" > "$FILE"
}
[ -f /etc/config/mwan3 ] && command -v mwan3 >/dev/null 2>&1 && service_state mwan3track "$1"
[ -x /data/other/wg/wireguard-go ] && service_state wireguard-go "$2"
[ -x /data/other/ddns-go/ddns-go ] && service_state ddns-go "$3"
[ -x /data/usr/optimize/dual-ddns.sh ] && service_state dual-ddns "$DUAL"
CRASH_INST=0
for _cd in /data/other_vol/ShellCrash /data/ShellCrash /etc/ShellCrash /usr/share/ShellCrash; do
    [ -x "$_cd/start.sh" ] && { CRASH_INST=1; break; }
done
[ "$CRASH_INST" = "1" ] && service_state CrashCore "$4"
[ -x /data/other_vol/AdGuardHome/agh ] && service_state AdGuardHome "$5"

# 5. 临时文件 GC 与日志封顶（每 5 分钟执行一次；BusyBox find 无 -mmin/-mtime，用 stat + mtime 差值判断）
GC_FLAG=/tmp/wan2admin_gc.last
_rd "$GC_FLAG" 0; GC_LAST="$_V"
if [ "$((NOW - GC_LAST))" -gt 300 ]; then
    printf '%s\n' "$NOW" > "$GC_FLAG"
    is_older() {
        _MT=$(stat -c %Y "$1" 2>/dev/null || echo 0)
        [ "$((NOW - _MT))" -gt "$2" ]
    }
    gc_old() {
        DIR="$1"; AGE_SEC="$2"
        [ -d "$DIR" ] || return
        for f in "$DIR"/*; do
            [ -f "$f" ] || continue
            is_older "$f" "$AGE_SEC" && rm -f "$f"
        done
    }
    # 5.1 token 文件 > 4h
    gc_old /tmp/wan2admin_tokens 14400
    # 5.2 ratelimit 文件 > 1h
    gc_old /tmp/wan2admin_ratelimit 3600
    # 5.3 SWR 缓存、du 缓存、进程快照与流量 CSV 原子写残留 tmp（> 5min）
    for f in /tmp/wan2admin_cache/*.tmp.* /tmp/wan2admin_du_cache.json.tmp.* /tmp/wan2admin_proc_snap.tmp.* /tmp/wan2admin_traffic/*.csv.tmp.*; do
        [ -f "$f" ] || continue
        is_older "$f" 300 && rm -f "$f"
    done
    # 5.4 任务日志、锁文件以及 /tmp、/etc、/data 原子写中断残留 tmp（> 1 天）
    for f in /tmp/_crash_task_*.log /tmp/_crash_task_*.lock /tmp/_crash_update.log /tmp/_crash_install.log /tmp/_crash_install.lock /tmp/_mihub_action.log /tmp/_mihub_action.lock /data/other/ddns-go/.ddns.new.* /tmp/.cron.snap.* /data/other/wg/.wg0.new.* /data/other/wg/.wg0.conf.opt.* /data/other/wg/.up.sh.opt.* /data/other_vol/ShellCrash/configs/.providers.new.* /data/other_vol/ShellCrash/configs/.shellcrash.cfg.new.* /data/ShellCrash/configs/.providers.new.* /data/ShellCrash/configs/.shellcrash.cfg.new.* /etc/crontabs/.root.new.* /etc/firewall.user.tmp.* /etc/dnsmasq.d/wan2_baidu.conf.tmp.* /etc/.syslog-ng.conf.opt.* /etc/init.d/wan2admin.tmp.* /tmp/wan2admin_ucisnap.* /tmp/_alert_conn.* /tmp/_port_conn.* /tmp/_current_macs.* /tmp/_wg_peer_ips.* /tmp/.wg_dump.* /tmp/.wg_batch.* /tmp/wan2admin_init.sh.* /tmp/wan2admin.init.* /tmp/wan2admin_alerts.log.tmp.* /tmp/wan2admin_errors.log.tmp.* /tmp/wan2admin_cache/*.lock /data/usr/wan2admin_known_devices.tmp.* /data/usr/optimize/firewall.user.remote-priority.tmp.* /data/usr/optimize/boot-history.log.tmp.* /data/usr/wan2admin_baidu.conf.tmp.* /data/wan2admin_init.sh.tmp.* /data/usr/www/*.tmp.* /data/usr/www/cgi-bin/api.sh.tmp.* /data/usr/bin/wan2admin-cron.sh.tmp.*; do
        [ -f "$f" ] || continue
        is_older "$f" 86400 && rm -f "$f"
    done
    # 并发 ping 临时目录（> 1 天）
    for d in /tmp/_wg_ping.*; do
        [ -d "$d" ] || continue
        is_older "$d" 86400 && rm -rf "$d"
    done
    # 5.5 遗留解压目录与部署/备份/恢复中断残留（> 1h，避开进行中的任务；保留 _restore_safety_*.tar.gz 应急备份）
    [ -f /tmp/wan2admin.tar.gz ] && rm -f /tmp/wan2admin.tar.gz
    [ -d /tmp/wan2admin ] && rm -rf /tmp/wan2admin
    for p in /tmp/wan2admin-deploy.tar.gz /tmp/_wan2admin_unpack \
             /tmp/_router_backup /tmp/_wg_bak.tar.gz \
             /tmp/_restore_etc-config.tar.gz /tmp/_restore_etc-dnsmasq.d.tar.gz \
             /tmp/_restore_wg.tar.gz /tmp/_restore_firewall.user.txt; do
        [ -e "$p" ] || continue
        is_older "$p" 3600 && rm -rf "$p"
    done
    # 5.6 流量历史 CSV 截断（>750 行保留末尾 600 行）
    for f in /tmp/wan2admin_traffic/*.csv; do
        cap_lines "$f" 750 600
    done
    # 5.7 seen_devices 列表封顶（>500 行保留末尾 300 行）
    cap_lines "$SEEN_DEVICES_FILE" 500 300
    # 5.8 errors.log 封顶（>400 行保留末尾 200 行，防止占满 tmpfs）
    cap_lines "$ERROR_LOG" 400 200
    # 5.9 wan2admin_start.log 封顶：uhttpd 持有 O_APPEND fd，必须原 inode 截断
    START_LOG=/tmp/wan2admin_start.log
    if [ -f "$START_LOG" ] && [ "$(wc -c < "$START_LOG" 2>/dev/null || echo 0)" -gt 262144 ] 2>/dev/null; then
        : > "$START_LOG"
    fi
    # 5.10 alerts.log 封顶（>600 行保留末尾 500 行）
    cap_lines "$ALERT_LOG" 600 500
    # 5.11 闪存余量低水位告警（<1.5 MB 时告警，按 1h 去重）
    OV_KB=$(df -k /data/other_vol 2>/dev/null | awk 'NF>=5 && $NF=="/data/other_vol"{f=$(NF-4)-$(NF-3); if(f<0)f=0; print f}')
    case "$OV_KB" in ''|*[!0-9]*) ;; *)
        [ "$OV_KB" -lt 1536 ] && log_alert "flash:other_vol" "warn" "/data/other_vol 闪存余量仅 $((OV_KB / 1024)) MB（<1.5 MB），更新订阅或数据库可能截断"
        ;;
    esac
fi

# 等待后台自检与 TG 推送完成再释放锁 fd 9
wait

exit 0
