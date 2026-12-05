#!/bin/sh
# Copyright (c) 2026 Elvin Li (@elvin-li) — All Rights Reserved. Modification prohibited. See LICENSE.
# 每分钟跑一次的检查脚本（写入路由器 crontab）
# 检查：未知设备、连接数告警、WAN IP 变化
# 触发 → 写入告警 + 推送 Telegram

ALERT_LOG=/tmp/wan2admin_alerts.log
ERROR_LOG=/tmp/wan2admin_errors.log
# R107 安全：清单从 uhttpd docroot（/data/usr/www/.known_devices）迁出 —
# 点文件在 docroot 里可被未认证 GET 直接下载（api.sh _kdf_init 同款搬迁）
KNOWN_DEVICES_FILE=/data/usr/wan2admin_known_devices
SEEN_DEVICES_FILE=/tmp/wan2admin_seen_devices  # 上次见过的设备
# （R104: 删 LAST_WAN*_IP_FILE 死变量 — WAN IP 检查循环用动态 FILE=…_last_${w}_ip，
#   且旧变量名 wan2admin_last_wan2_ip 与真实路径 …_last_wan_2_ip 不一致，纯误导）
HEARTBEAT_FILE=/tmp/wan2admin_cron.last
LOCK_FILE=/tmp/wan2admin_cron.lock

# 并发锁：上次跑还没完（路由器慢 / du 卡）就跳过这次，防 tmp 文件 / alert 竞争
# flock -n: 拿不到锁立刻退 1
exec 9>>"$LOCK_FILE"
flock -n 9 || {
    # 仅记录，不告警（避免每次跳过都推 TG）
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] cron skipped: previous run still active" >> "$ERROR_LOG" 2>/dev/null
    exit 0
}

NOW=$(date +%s)

# R310: 读单行状态文件进 _V（read 内建，零 fork）。原来每次 `$(cat f)` 是一个
# fork+exec，稳态每分钟 9 次（persist/conn/gc 门 + 两条 WAN + 四个服务态）。
# 语义对齐 `$(cat f 2>/dev/null || echo 默认)`：缺文件 → $2；空文件 → 空串；
# 末行缺换行照样取到（read 返回 1 但变量已赋值）。仅多行损坏文件取首行（cat 会
# 整段喂进算术展开直接炸脚本，这里更宽容，不会更严格）。
_rd() {
    _V="$2"
    if [ -f "$1" ]; then
        _V=""
        { read -r _V < "$1"; } 2>/dev/null
    fi
}

# 心跳在 /tmp，供 sys_health 判断 cron 是否仍在跑
printf '%s\n' "$NOW" > "$HEARTBEAT_FILE" 2>/dev/null

# 小米 snapshot 固件重启后可能清掉 /etc/init.d/wan2admin。
# 正常情况下 5 分钟才做一次完整自检；只有面板进程或 init 缺失时才立即修复。
# /data/usr/wan2admin_persist.off 存在时用户从面板关掉了固化，不要自愈。
PERSIST_LAST_FILE=/tmp/wan2admin_persist_check.last
_rd "$PERSIST_LAST_FILE" 0; PERSIST_LAST="$_V"
if [ ! -f /data/usr/wan2admin_persist.off ] && { ! pgrep -f "uhttpd.*(0\.0\.0\.0:7777|127\.0\.0\.1:17777)" >/dev/null 2>&1 || \
   [ ! -x /etc/init.d/wan2admin ] || \
   [ "$((NOW - PERSIST_LAST))" -gt 300 ]; }; then
    if [ -x /data/wan2admin_init.sh ]; then
        # R128: 9>&- 切断本脚本单飞锁 fd 向 check 子树的继承 — check 在 procd
        # 假成功/失效时走 start_direct 直启 uhttpd（ensure_cron 罕见路径还会拉
        # crond），常驻 daemon 抱着继承的 fd 9 把 cron.lock 永久 LOCK_EX：
        # 此后每分钟 flock -n 全部"previous run still active"跳过 — 看门狗
        # 自愈一次就把自己永久毒死，GC/告警/心跳全灭直到 uhttpd 重启
        # （沙箱两级链复现：修前第二轮即 skipped，修后连续拿锁正常；
        # busybox ash 外部命令 exec 剥 CLOEXEC savefd，daemon 实测零锁 fd）
        # R310: check 放后台与下面的设备/WAN/服务检查并行（二者互不依赖：check 只
        # 管面板进程/crontab/firewall include/自启注册，不碰本脚本读写的任何状态文
        # 件）。面板挂掉时 check 内 start_panel 要 sleep 1~2s 才返回，原来整段串在
        # 告警检测之前；现在末尾 wait 收尾，tick 总时长与单飞锁语义不变（锁由本
        # shell 的 fd 9 持有直到 wait 返回，后台子 shell 内 9>&- 仍切断 daemon 继承）。
        ( /data/wan2admin_init.sh check >/dev/null 2>&1 9>&-
          printf '%s\n' "$NOW" > "$PERSIST_LAST_FILE" 2>/dev/null ) &
    fi
fi

log_alert() {
    KEY="$1"; LEVEL="$2"; MSG="$3"
    NOW=$(date +%s)
    # 性能：先 tail -200 减少 grep 扫描量（alert log 上限 600 行，但日常 < 50）
    # 之前 `grep | tail -1` 在每次告警都扫整个 log，O(N) 随 log 增长慢
    # R310: tail|grep|tail|awk 四段（+1 子 shell）合成 tail|awk 两段：KEY 只含
    # MAC/IP/接口/服务名，grep 正则里的 `.` 不可能多匹配（对账见提交说明），
    # index() 字面子串匹配 ≡ 原 grep；取最后一条命中的首字段，同 `tail -1 | awk`
    LAST=$(tail -200 "$ALERT_LOG" 2>/dev/null | awk -F'|' -v k="|$KEY|" 'index($0,k){l=$1} END{print l}')
    # R110: 首字段非纯数字 → 置空（照常告警，牺牲一次去重换不崩）。此 log 是全家
    # 最不可信的状态文件：写入方有三个（本脚本 echo >>、api.sh awk >>、tail+mv 截断），
    # 一行损坏会让 $(( )) fatal 且每分钟复现 — 心跳在脚本开头已写完，sys_health
    # 还显示 cron 健康，GC/WAN 检查却全灭。api.sh 两个读方早有守卫（+0 / 正则）。
    case "$LAST" in *[!0-9]*) LAST="" ;; esac
    # R146: 撕裂粘连首字段（R136 CSV 同机制 — ENOSPC 半行断在时间戳内 + 下一条
    # O_APPEND 粘上）是 11~19 位**纯数字**，穿过上面的非数字守卫后 NOW-LAST 为
    # 巨大负数 → 恒 ≤3600 → 该 key 的告警 + TG 推送被永久静默（粘连行长期是
    # tail -1 的最后命中，且静默本身让它更难被推出 tail -200 窗口 — 沙箱全脚本
    # 级复现 wandown:wan 被吞）。epoch 到 2286 年都是 10 位，>10 位必为粘连 →
    # 视同损坏置空，语义与 R110 相同（照常告警，牺牲一次去重）
    [ "${#LAST}" -gt 10 ] && LAST=""
    if [ -z "$LAST" ] || [ $((NOW - LAST)) -gt 3600 ]; then
        echo "${NOW}|${KEY}|${LEVEL}|${MSG}" >> "$ALERT_LOG"
        tg_push "$MSG"
        # 截断只在累积时做
        LINES=$(wc -l < "$ALERT_LOG" 2>/dev/null || echo 0)
        if [ "$LINES" -gt 600 ]; then
            tail -500 "$ALERT_LOG" > "${ALERT_LOG}.tmp" 2>/dev/null && mv "${ALERT_LOG}.tmp" "$ALERT_LOG" 2>/dev/null
        fi
    fi
}

# R310: TG 推送离开关键路径 — 原来 curl --max-time 8 同步内联：一轮 N 条告警
# 串行最坏 N×8s（WAN 掉线时 TG 本就连不上：wandown×2 + svcdown×≤4 + 重启后
# 未知设备风暴都落在这一刻），后面的 WAN/服务/GC 检测全被拖住、tick 超 60s 还会
# 被单飞锁跳过下一轮。改成后台发送、最多 4 路并发（达到 4 路即 wait 一批，不无限
# 并发：TG 单聊限速约 1 条/秒，且路由器上 curl TLS 握手吃 CPU），末尾统一 wait。
# 消息文本/URL/参数逐字节不变；uci 三个读取每个 tick 只读一次（原来每条告警 3 次）。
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

# 1. 检查未知设备（新 MAC 介入）
# 性能：单次 awk 完成 known/seen join + 新 MAC 提取 + IP/HOST 清洗。
# 原版每分钟对每个在线设备跑 echo|grep（校验）+ grep known + grep seen ≈ 3-4 fork，
# 30 台设备 ≈ 100 fork/分钟；现在稳态（无新设备）固定 1 个 awk。
# 语义保持：known/seen 大小写不敏感（toupper 双侧）、同 MAC 多租约取首条、
# HOST/IP 白名单清洗与截断跟原版逐字符一致。
# 搬迁必须在 touch 之前 — 先 touch 出空新文件会让搬迁条件永远不成立，丢掉旧别名
if [ ! -f "$KNOWN_DEVICES_FILE" ] && [ -f /data/usr/www/.known_devices ]; then
    mv /data/usr/www/.known_devices "$KNOWN_DEVICES_FILE" 2>/dev/null
fi
[ ! -f "$KNOWN_DEVICES_FILE" ] && touch "$KNOWN_DEVICES_FILE"
[ ! -f "$SEEN_DEVICES_FILE" ] && touch "$SEEN_DEVICES_FILE"
TMP_NEW=/tmp/_current_macs.$$
# R310: awk 输出直接进变量，只有真有新设备才落临时文件 — 稳态（无新设备）省掉
# 每分钟一次 `> 文件` 建删 + rm fork；有新设备时的处理（落文件 + 逐行读）不变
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
    printf '%s\n' "$NEW_MACS" > "$TMP_NEW"
    while IFS='|' read mac ip host; do
        [ -z "$mac" ] && continue
        echo "$mac" >> "$SEEN_DEVICES_FILE"
        log_alert "newdev:$mac" "warn" "新设备介入: $mac ($ip $host)"
    done < "$TMP_NEW"
    rm -f "$TMP_NEW"
fi

# 2. 检查连接数高的设备：conntrack 扫描较重，限频到每 2 分钟。
CONN_LAST_FILE=/tmp/wan2admin_conn_scan.last
_rd "$CONN_LAST_FILE" 0; CONN_LAST="$_V"
if [ "$((NOW - CONN_LAST))" -gt 120 ]; then
    printf '%s\n' "$NOW" > "$CONN_LAST_FILE" 2>/dev/null
    THRESHOLD_CONN=$(uci -q get wan2admin.alert.conn_threshold 2>/dev/null || echo 200)
    # 性能：内建校验替代 echo|grep（每 2 分钟省 2 fork）
    case "$THRESHOLD_CONN" in ''|*[!0-9]*) THRESHOLD_CONN=200 ;; esac
    [ "${#THRESHOLD_CONN}" -le 6 ] || THRESHOLD_CONN=200
    TMP_ALERT=/tmp/_alert_conn.$$
    # R310: IPv4 形态校验（原 `echo | grep -qE` 每台超阈设备 1 fork）与 DHCP 主机名
    # 查找+清洗（原 `awk | tr | cut` 3 fork + 子 shell）并进这一个 awk：超阈设备
    # 每 2 分钟都会重复进入本循环（告警只是被 3600s 去重吞掉），持续高连接的
    # 设备（BT/NAS）稳态白付 ~5 fork/台/次。主机名取 leases 里**首条** $3==ip 的
    # $4（同原 `$3==ip{print $4; exit}`），白名单 [a-zA-Z0-9._-] + 截 32 与原 tr/cut
    # 逐字符一致；leases 用 getline 读（缺文件返回 -1 不致命，位置参数文件缺失
    # 会让 awk 整个退出而丢掉连接数扫描）。输出 "ip 连接数 主机名"，主机名可为空。
    NEW_ALERT=$(awk -F'src=' -v t="$THRESHOLD_CONN" '
        BEGIN {
            while ((getline line < "/tmp/dhcp.leases") > 0) {
                split(line, lf, " ")
                if (lf[3] != "" && !(lf[3] in hn)) hn[lf[3]] = lf[4]
            }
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
        printf '%s\n' "$NEW_ALERT" > "$TMP_ALERT"
        while read ip conn HOST; do
            [ -z "$ip" ] && continue
            # R115: 原第二行 [ "$HOST" = "*" ] 是死代码 — tr -cd 白名单已删掉 *，
            # 无主机名的 "*" 占位天然变空串，判断永远为假（语义已由白名单覆盖）
            log_alert "conn:$ip" "warn" "设备 $ip${HOST:+ ($HOST)} 连接数 $conn 异常高（阈值 $THRESHOLD_CONN）"
        done < "$TMP_ALERT"
        rm -f "$TMP_ALERT"
    fi
fi

# 3. 检查 WAN IP 变化（用于公网 IP 监控）
for w in wan wan_2; do
    # R310: sed 管道（子 shell + ifconfig + sed 三 fork）改 ifconfig 一次 + shell
    # 参数展开取 `inet addr:` 后的 [0-9.]*（≡ 原 sed 的 `s/.*inet addr:\([0-9.]*\).*/\1/p`
    # 在 busybox ifconfig 单 inet 行输出上的结果；无 inet 行/接口不存在 → 空串）
    IFC=$(ifconfig pppoe-$w 2>/dev/null)
    CUR_IP=""
    case "$IFC" in
        *"inet addr:"*) CUR_IP=${IFC#*"inet addr:"}; CUR_IP=${CUR_IP%%[!0-9.]*} ;;
    esac
    FILE=/tmp/wan2admin_last_${w}_ip
    _rd "$FILE" ""; LAST_IP="$_V"
    # WAN 完全离线告警
    if [ -z "$CUR_IP" ] && [ -n "$LAST_IP" ]; then
        log_alert "wandown:$w" "err" "$w 离线！原 IP $LAST_IP，现已断"
        > "$FILE"
        continue
    fi
    # WAN 恢复（从无 IP 到有 IP）
    if [ -n "$CUR_IP" ] && [ -z "$LAST_IP" ]; then
        log_alert "wanup:$w" "info" "$w 已恢复在线，IP = $CUR_IP"
    fi
    # WAN IP 变化
    if [ -n "$CUR_IP" ] && [ -n "$LAST_IP" ] && [ "$LAST_IP" != "$CUR_IP" ]; then
        log_alert "wanip:$w" "info" "公网 IP 变化: $w $LAST_IP -> $CUR_IP"
    fi
    [ -n "$CUR_IP" ] && [ "$CUR_IP" != "$LAST_IP" ] && echo "$CUR_IP" > "$FILE"
done

# 4. 检查关键服务状态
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
service_state mwan3track "$1"
service_state wireguard-go "$2"
service_state ddns-go "$3"
service_state dual-ddns "$DUAL"
service_state CrashCore "$4"
[ -x /data/other_vol/AdGuardHome/agh ] && service_state AdGuardHome "$5"

# 5. 文件清理（每分钟跑，每 5 分钟实际执行 — 节省 IO）
# BusyBox find 没 -mmin/-mtime，用 stat + age 计算
GC_FLAG=/tmp/wan2admin_gc.last
_rd "$GC_FLAG" 0; GC_LAST="$_V"
if [ "$((NOW - GC_LAST))" -gt 300 ]; then
    echo "$NOW" > "$GC_FLAG"
    # 通用清理函数：扫指定目录，删超过 N 秒老的文件
    gc_old() {
        DIR="$1"; AGE_SEC="$2"
        [ -d "$DIR" ] || return
        for f in "$DIR"/*; do
            [ -f "$f" ] || continue
            MT=$(stat -c %Y "$f" 2>/dev/null || echo 0)
            [ "$((NOW - MT))" -gt "$AGE_SEC" ] && rm -f "$f"
        done
    }
    # 5.1 token 文件 > 4h（api.sh 登录时也会校验过期，这里物理删）
    gc_old /tmp/wan2admin_tokens 14400
    # 5.2 ratelimit 文件 > 1h
    gc_old /tmp/wan2admin_ratelimit 3600
    # 5.3 SWR 缓存 stale tmp 文件（被 kill 的 CGI 残留）
    #     + du_cache.json.tmp.* (sys_health 异步 du 写途中被 kill 也会残留)
    #     + proc_snap.tmp.* (Round 92 proc_list snapshot 写途中被 kill 残留)
    for f in /tmp/wan2admin_cache/*.tmp.* /tmp/wan2admin_du_cache.json.tmp.* /tmp/wan2admin_proc_snap.tmp.* /tmp/wan2admin_traffic/*.csv.tmp.*; do
        [ -f "$f" ] || continue
        MT=$(stat -c %Y "$f" 2>/dev/null || echo 0)
        [ "$((NOW - MT))" -gt 300 ] && rm -f "$f"
    done
    # 5.4 任务日志 / sed/awk 残留 tmp > 1 天
    # Round 89 改：.wg0.new / .providers.new 都加了 .$$ 后缀，pattern 改 .new.* 才能扫到
    # Round 90 加：wan2admin_alerts.log.tmp.* (traffic_alerts 截断时 CGI 被 kill 残留)
    # Round 99 加：_crash_update.log (crash_sub_update 后台日志，此前从不清理)
    #            + wan2admin_cache/*.lock (swr_refresh 的 flock 锁文件，空但会积少量)
    # Round 101 加：_crash_task_*.lock (crash 任务单飞锁；持有方每次获取都写一行
    #     刷新 mtime，运行中的锁必然 <1 天新，只有闲置锁会被删 — 删闲置锁无害)
    # R106 加：.wg_dump.* (wg_get 热路径临时文件，SIGKILL 跳过 trap 即残留)
    #     + wg0.conf.opt.* / wan2admin_init.sh.* / wan2admin.init.* (低频写路径同类)
    #     + wan2admin_cache/*.tmp.* (swr 原子写中间文件 — cache miss 前台写，被 kill 残留)
    # R107 删：R106 曾把 wan2admin_ratelimit/* 也加进来，但前提（"从不删除"）不成立 —
    #     上面 5.2 的 gc_old 3600 自初版起就每轮删 >1h 的限速文件，86400 条件永远
    #     命不中，只是每轮 GC 白付一遍 glob+stat；删条目即恢复原本就正确的行为
    # R118 删：R106 加的 wan2admin_cache/*.tmp.* 与 R107 那条同病 — 5.3 自初版
    #     起就按 >300s 删同 pattern（GC 每 5 分钟跑，本循环 86400 条件永远命不中，
    #     即使 cron 停摆一天后补跑，5.3 也先于本循环执行），纯白付 glob+stat
    # R121 加：/data/usr/wan2admin_known_devices.tmp.* — devices_add/del_known 的
    #     awk→tmp→mv 中间文件与目标同目录（**闪存** /data，非 tmpfs），CGI 在
    #     awk 后 mv 前被 SIGKILL 即永久残留；全 GC 清单原本只扫 /tmp，闪存这
    #     一处是唯一漏网（其余 /data 写路径的中间文件都落在 /tmp）
    # R128 加：分流双真身 _fwuser/_baidu_persist_sync 裸 cp 改 tmp+mv 原子替换
    #     （断电撕裂防护）后新增的两个同目录闪存中间文件，SIGKILL 残留同族
    # R128 改：.wg0.new/.ddns.new/.providers.new/wg0.conf.opt 四族中间文件从 /tmp
    #     迁到目标同目录（跨文件系统 mv 是 unlink+O_TRUNC 拷贝，断电窗口毁掉
    #     wg0.conf/ddns yaml/providers.cfg 真身；同目录 rename 原子）— pattern
    #     跟着搬进闪存路径，旧 /tmp pattern 删（tmpfs 残留重启即清，同 R107/R118）
    # R128 加：freeze_apply 持久启动器 + deploy install_if_changed 改 tmp+mv 后
    #     的闪存孤儿（cp 后 mv 前被 kill / ssh 断线残留）：/data/wan2admin_init.sh
    #     .tmp.* 与 deploy 的 www 静态资源/api.sh/cron.sh 同目录 tmp
    # R129 加：/data/other/wg/.up.sh.opt.* — wg_optimize 重写 up.sh 从 cat > 截断
    #     写改同目录 tmp+mv 后的闪存中间文件，cat 后 mv 前被 kill 即残留
    # R132 加：/tmp/.wg_batch.* — wg_batch_add 整批暂存文件（tmpfs），CGI 在攒批
    #     与末尾追加之间被 SIGKILL 即残留（.wg_dump.* 同族）
    # R164 加：/etc/crontabs/.root.new.*（**闪存** — crash_cron_add/del 与
    #     energy_cron_toggle 弃 busybox crontab/sed -i 满盘清零后的验证式直装
    #     中间文件，mv 前被 kill 即残留；dot 前缀让 crond 的 getpwnam 查无此
    #     用户自动跳过）+ /data/other_vol/ShellCrash/configs/.shellcrash.cfg.new.*
    #     （crash_mode_set/ruleset_set 弃 sed -i 后的同目录闪存 tmp）
    #     + /etc/firewall.user.tmp.*（ramfs 重启即清，加着白便宜）
    # R179 加：/tmp/wan2admin_ucisnap.*（tg_config_set/params_set 的 uci commit
    #     满盘清空守卫快照，CGI 在 _ucsnap 与 rm 之间被 SIGKILL 即残留；
    #     tmpfs 重启即清，加着白便宜）
    # R180 加：同 glob 顺带覆盖 wan2admin_ucisnap.fw.*（start.sh/deploy 的
    #     ensure_firewall_include 自包含守卫快照）与全部新守卫端点
    #     （mwan3_add/del_port、vlan_set、vlan_set_pppoe、ports_set_vlan、
    #     wizard_apply_recommended、freeze_apply）的 _ucsnap 残留
    # R228 加：/etc/.syslog-ng.conf.opt.*（apply.sh §1 弃就地 cp 覆写改同目录
    #     tmp+mv 后的中间文件，cp 后 mv 前被 kill 即残留；RAM 盘重启即清，
    #     与 firewall.user.tmp.* 同款加着白便宜）
    # R276 加：/data/usr/optimize/boot-history.log.tmp.*（**闪存** — wg-up.sh
    #     （≡ api.sh WGUPEOF）开机路径 boot-history 400→200 截断的 tmp+mv 中间
    #     文件，tail 后 mv 前断电/被 kill 即永久残留；R121「闪存中间文件必进
    #     GC」清单全仓交叉核对后的唯一漏网族，其余 /data 族 R121/R128/R129/
    #     R164 均已入册）+ /etc/dnsmasq.d/wan2_baidu.conf.tmp.*
    #     （mwan3_del_domain 的 awk→tmp→mv 中间文件，CGI 在 awk 后 mv 前被
    #     SIGKILL 即残留；/etc ramfs 重启即清，与 firewall.user.tmp.* /
    #     .syslog-ng.conf.opt.* 同款加着白便宜）
    # R277 加：/etc/init.d/wan2admin.tmp.*（deploy.sh install_if_changed（R128）
    #     的同目录 cp→tmp→mv 中间文件，ssh 在 cp 后 mv 前断线即残留。R128 只
    #     入册了同函数 $DST 展开目标里的四个 /data glob（www 静态资源 +
    #     api.sh + cron.sh + init.sh），/etc/init.d/wan2admin 这个展开漏了，
    #     R276 机械化对账按 R128 glob 认领整族也没拆开变量 — ramfs 重启即清，
    #     与 firewall.user.tmp.* 同款加着白便宜；rc.d 只跑符号链接，孤儿惰性。
    #     seen_devices.tmp 继续不入册 — R224 判例、R276 复核维持，不翻案）
    for f in /tmp/_crash_task_*.log /tmp/_crash_task_*.lock /tmp/_crash_update.log /tmp/_crash_install.log /tmp/_crash_install.lock /tmp/_mihub_action.log /tmp/_mihub_action.lock /data/other/ddns-go/.ddns.new.* /tmp/.cron.snap.* /data/other/wg/.wg0.new.* /data/other/wg/.wg0.conf.opt.* /data/other/wg/.up.sh.opt.* /data/other_vol/ShellCrash/configs/.providers.new.* /data/other_vol/ShellCrash/configs/.shellcrash.cfg.new.* /data/ShellCrash/configs/.providers.new.* /data/ShellCrash/configs/.shellcrash.cfg.new.* /etc/crontabs/.root.new.* /etc/firewall.user.tmp.* /etc/dnsmasq.d/wan2_baidu.conf.tmp.* /etc/.syslog-ng.conf.opt.* /etc/init.d/wan2admin.tmp.* /tmp/wan2admin_ucisnap.* /tmp/_alert_conn.* /tmp/_port_conn.* /tmp/_current_macs.* /tmp/_wg_peer_ips.* /tmp/.wg_dump.* /tmp/.wg_batch.* /tmp/wan2admin_init.sh.* /tmp/wan2admin.init.* /tmp/wan2admin_alerts.log.tmp.* /tmp/wan2admin_errors.log.tmp.* /tmp/wan2admin_cache/*.lock /data/usr/wan2admin_known_devices.tmp.* /data/usr/optimize/firewall.user.remote-priority.tmp.* /data/usr/optimize/boot-history.log.tmp.* /data/usr/wan2admin_baidu.conf.tmp.* /data/wan2admin_init.sh.tmp.* /data/usr/www/*.tmp.* /data/usr/www/cgi-bin/api.sh.tmp.* /data/usr/bin/wan2admin-cron.sh.tmp.*; do
        [ -f "$f" ] || continue
        MT=$(stat -c %Y "$f" 2>/dev/null || echo 0)
        [ "$((NOW - MT))" -gt 86400 ] && rm -f "$f"
    done
    # R106: _wg_ping.* 是 wg_ping_peers 并发 ping 的临时目录 — CGI 被 uhttpd
    #     SIGKILL（脚本超时）时 EXIT trap 不跑会残留；上面文件循环只认 -f，
    #     目录必须单独 -d + rm -rf
    for d in /tmp/_wg_ping.*; do
        [ -d "$d" ] || continue
        MT=$(stat -c %Y "$d" 2>/dev/null || echo 0)
        [ "$((NOW - MT))" -gt 86400 ] && rm -rf "$d"
    done
    # 5.5 deploy 残留：/tmp/wan2admin.tar.gz + /tmp/wan2admin/（旧版安装方式遗物）
    [ -f /tmp/wan2admin.tar.gz ] && rm -f /tmp/wan2admin.tar.gz
    [ -d /tmp/wan2admin ] && rm -rf /tmp/wan2admin
    # R111: 现行 deploy 失败残留 — 远端安装 set -e 中断时末尾清理行不执行，
    # 包（~120KB）+ 解包目录（~500KB）常驻 tmpfs 直到重启（vm.panic_on_oom=2，
    # tmpfs 是敏感资源）。>1h 才删，避开进行中的部署（整个部署只需几秒）。
    # R226: backup/restore/wg-backup 三族路由器侧遗留补进同款清扫 — 与 deploy
    # 同病：backup.sh 打包 FAIL / scp 断线 / 本地验收失败的早退全在步骤 5 清理
    # 之前，/tmp/_router_backup（诊断件+各 tar+FULL-BACKUP，可达数 MB）常驻
    # tmpfs；restore.sh 步骤 2/3 早退留下最多 4 个 _restore_* 上传件（~600KB）；
    # wg-backup.sh 远端打包后 SSH 断线时 exit 1 不清 _wg_bak.tar.gz（行 42 清理
    # 尽力而为也可能失手）。R225 的"下次运行前清"只救有下次的场景 — 用户放弃
    # 重试则占着 tmpfs 直到重启。全是固定名，>1h 门避开进行中的备份/恢复
    # （整个流程只需几秒到几分钟）。_restore_safety_*.tar.gz 刻意不进清单：
    # 那是恢复失败后的保命二次备份，restore.sh 结尾话术让用户拿它救急，
    # 语义就是"留到重启"。
    for p in /tmp/wan2admin-deploy.tar.gz /tmp/_wan2admin_unpack \
             /tmp/_router_backup /tmp/_wg_bak.tar.gz \
             /tmp/_restore_etc-config.tar.gz /tmp/_restore_etc-dnsmasq.d.tar.gz \
             /tmp/_restore_wg.tar.gz /tmp/_restore_firewall.user.txt; do
        [ -e "$p" ] || continue
        MT=$(stat -c %Y "$p" 2>/dev/null || echo 0)
        [ "$((NOW - MT))" -gt 3600 ] && rm -rf "$p"
    done
    # 5.6 流量历史 CSV 截断（Round 99 从 traffic_snapshot 挪来 —
    #     原来 CGI 每 3s 轮询都做 4×wc 检查 ≈ 8 fork；这里 5 分钟一次足够：
    #     追加速率 20 行/分钟/接口，5 分钟窗口内最多浮动到 ~850 行）
    for f in /tmp/wan2admin_traffic/*.csv; do
        [ -f "$f" ] || continue
        CSV_LINES=$(wc -l < "$f" 2>/dev/null || echo 0)
        if [ "$CSV_LINES" -gt 750 ] 2>/dev/null; then
            tail -600 "$f" > "${f}.tmp.$$" 2>/dev/null && mv "${f}.tmp.$$" "$f"
        fi
    done
    # 5.7 seen_devices 列表保护：>500 行截 — DHCP 客户端多年累积可能爆
    if [ -f /tmp/wan2admin_seen_devices ]; then
        LINES=$(wc -l < /tmp/wan2admin_seen_devices 2>/dev/null | tr -d ' ')
        if [ "$LINES" -gt 500 ] 2>/dev/null; then
            tail -300 /tmp/wan2admin_seen_devices > /tmp/wan2admin_seen_devices.tmp.$$ && \
                mv /tmp/wan2admin_seen_devices.tmp.$$ /tmp/wan2admin_seen_devices
        fi
    fi
    # 5.8 errors.log 封顶：写入方有三处（本脚本 flock-skip、api.sh swr_refresh 失败
    #     行 + 失败 compute 的整段 stderr），此前全都只写不截 — 唯一带截断的
    #     log_err() 是从没被调用的死代码（已删）。recurring 错误（如某 compute
    #     持续失败）会让它无界涨；本机 vm.panic_on_oom=2，tmpfs 撑满即整机 panic。
    #     读取方只 tail -100/-200，留 400 行余量足够。
    if [ -f "$ERROR_LOG" ]; then
        LINES=$(wc -l < "$ERROR_LOG" 2>/dev/null || echo 0)
        if [ "$LINES" -gt 400 ] 2>/dev/null; then
            tail -200 "$ERROR_LOG" > "${ERROR_LOG}.tmp.$$" 2>/dev/null && \
                mv "${ERROR_LOG}.tmp.$$" "$ERROR_LOG" 2>/dev/null
        fi
    fi
    # 5.9 wan2admin_start.log 封顶（Round 100 补漏）：init 脚本每次启动尝试追加 +
    #     常驻 uhttpd 的 stdout/stderr 也 >> 到这里。uhttpd 反复启动失败（docroot
    #     缺失等）时每 5 分钟涨两行，常驻实例出错也会刷 — 从不截断。
    #     注意：uhttpd 持有该文件的 O_APPEND fd，不能 tail+mv 换 inode（守护进程
    #     会继续写已删除的旧 inode，新文件永远收不到）→ 必须原 inode 截断
    #     （: > file，O_APPEND 写者自动从新 EOF 续写；与 apply.sh 第 8 节同款处理）。
    START_LOG=/tmp/wan2admin_start.log
    if [ -f "$START_LOG" ] && [ "$(wc -c < "$START_LOG" 2>/dev/null || echo 0)" -gt 262144 ] 2>/dev/null; then
        : > "$START_LOG"
    fi
    # 5.10 alerts.log 封顶（Round 103 从 api.sh traffic_alerts 挪来 — 原来 CGI 每
    #     3s 轮询都 wc -l 全文件扫一遍只为截断，热路径白付 1 fork + 全量读；这里
    #     5 分钟一次足够：CGI 写入方按 IP 3600s 去重，5 分钟窗口最多涨十几行，
    #     600→500 的余量远够。log_alert() 内自带的截断继续兜 cron 自身写入的场景。
    if [ -f "$ALERT_LOG" ]; then
        LINES=$(wc -l < "$ALERT_LOG" 2>/dev/null || echo 0)
        if [ "$LINES" -gt 600 ] 2>/dev/null; then
            tail -500 "$ALERT_LOG" > "${ALERT_LOG}.tmp.$$" 2>/dev/null && \
                mv "${ALERT_LOG}.tmp.$$" "$ALERT_LOG" 2>/dev/null
        fi
    fi
    # 5.11 闪存余量低水位告警（5 分钟顺带查一次，1h 去重）：防 other_vol 写满静默截断订阅/数据库
    OV_KB=$(df -k /data/other_vol 2>/dev/null | awk 'NF>=5 && $NF=="/data/other_vol"{f=$(NF-4)-$(NF-3); if(f<0)f=0; print f}')
    case "$OV_KB" in ''|*[!0-9]*) ;; *)
        [ "$OV_KB" -lt 1536 ] && log_alert "flash:other_vol" "warn" "/data/other_vol 闪存余量仅 $((OV_KB / 1024)) MB（<1.5 MB），更新订阅或数据库可能截断"
        ;;
    esac
fi

# R310: 收后台任务（persist check 子 shell、TG 推送 curl）再退出 — 锁 fd 9 在此之前
# 一直由本 shell 持有，单飞语义同原来的同步执行
wait

exit 0
