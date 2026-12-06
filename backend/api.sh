#!/bin/sh
# ============================================================
# Copyright (c) 2026 Elvin Li (@elvin-li) — All Rights Reserved.
# Modification, derivative works, and commercial use are prohibited. See LICENSE.
#
# 路由器管理面板 - 统一 API 入口
#
# 安全设计：
#   - 密码：openssl passwd -1 比对 /etc/shadow root hash（不修改）
#   - Token：sha256 随机 token，存 /tmp 4 小时过期
#   - Auth：Authorization: Bearer TOKEN（uhttpd 唯一可靠传递的 header）
#   - 输入：仅支持 urlencoded（multipart 在 BusyBox awk 下不可靠）
# ============================================================

# ---------- 工具函数 ----------

# JSON 字符串转义（控制字符替换为空格或 ?，避免破坏 JSON）
jesc() {
    awk 'BEGIN{ORS=""} {
        gsub(/\\/, "\\\\");
        gsub(/"/, "\\\"");
        gsub(/\r/, "\\r");
        gsub(/\t/, "\\t");
        gsub(/[\001-\010\013\014\016-\037]/, "?");
        if (NR>1) print "\\n";
        print
    }'
}

# 内建数字校验
_is_num() { case "$1" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }

# 内建 hex token 校验（40-64 位小写 hex）
_is_hex_token() {
    case "$1" in '') return 1 ;; esac
    _len=${#1}
    [ "$_len" -lt 40 ] && return 1
    [ "$_len" -gt 64 ] && return 1
    case "$1" in *[!a-f0-9]*) return 1 ;; esac
    return 0
}

# 剥离前导零（"0" 保留单零），结果放入 _PZ
_psn_ztrim() {
    _PZ=$1
    while :; do case "$_PZ" in 0?*) _PZ=${_PZ#0} ;; *) break ;; esac; done
}

# mwan3 端口规格校验与归一化（iptables multiport：最多 15 槽，连字符范围转为冒号，剥前导零），结果放入 _PSN
_ports_norm() {
    _PSN=""; _psn_rest="$1,"; _psn_slots=0
    case "$1" in ''|*[!0-9:,-]*) return 1 ;; esac
    while [ -n "$_psn_rest" ]; do
        _psn_el=${_psn_rest%%,*}
        _psn_rest=${_psn_rest#*,}
        case "$_psn_el" in
            '') return 1 ;;
            *-*) case "$_psn_el" in
                     *-*-*|*-*:*|*:*-*) return 1 ;;
                     *) _psn_el="${_psn_el%-*}:${_psn_el#*-}" ;;
                 esac ;;
        esac
        case "$_psn_el" in
            *:*)
                _psn_a=${_psn_el%%:*}; _psn_b=${_psn_el#*:}
                case "$_psn_b" in *:*) return 1 ;; esac
                _is_num "$_psn_a" && _is_num "$_psn_b" || return 1
                [ "${#_psn_a}" -le 5 ] && [ "${#_psn_b}" -le 5 ] || return 1
                [ "$_psn_a" -le 65535 ] && [ "$_psn_b" -le 65535 ] && [ "$_psn_a" -le "$_psn_b" ] || return 1
                _psn_ztrim "$_psn_a"; _psn_a=$_PZ
                _psn_ztrim "$_psn_b"; _psn_b=$_PZ
                _psn_el="$_psn_a:$_psn_b"
                _psn_slots=$((_psn_slots + 2))
                ;;
            *)
                _is_num "$_psn_el" || return 1
                [ "${#_psn_el}" -le 5 ] && [ "$_psn_el" -le 65535 ] || return 1
                _psn_ztrim "$_psn_el"; _psn_el=$_PZ
                _psn_slots=$((_psn_slots + 1))
                ;;
        esac
        _PSN="${_PSN:+$_PSN,}$_psn_el"
    done
    [ "$_psn_slots" -le 15 ]
}

# crontab 字段值域校验（$1=字段值 $2=低界 $3=高界）
_cron_field() {
    _cfl=$2; _cfh=$3; _cfrest="$1,"
    case "$1" in ''|*[!0-9*/,-]*) return 1 ;; esac
    while [ -n "$_cfrest" ]; do
        _cfe=${_cfrest%%,*}; _cfrest=${_cfrest#*,}
        [ -n "$_cfe" ] || return 1
        case "$_cfe" in
            */*) _cfs=${_cfe#*/}; _cfe=${_cfe%%/*}
                 _is_num "$_cfs" && [ "${#_cfs}" -le 3 ] && [ "$_cfs" -ge 1 ] || return 1 ;;
        esac
        case "$_cfe" in
            '*') ;;
            *-*)
                _cfa=${_cfe%%-*}; _cfb=${_cfe#*-}
                _is_num "$_cfa" && _is_num "$_cfb" || return 1
                [ "${#_cfa}" -le 3 ] && [ "${#_cfb}" -le 3 ] || return 1
                [ "$_cfa" -ge "$_cfl" ] && [ "$_cfa" -le "$_cfh" ] && \
                [ "$_cfb" -ge "$_cfl" ] && [ "$_cfb" -le "$_cfh" ] || return 1
                ;;
            *)
                _is_num "$_cfe" && [ "${#_cfe}" -le 3 ] || return 1
                [ "$_cfe" -ge "$_cfl" ] && [ "$_cfe" -le "$_cfh" ] || return 1
                ;;
        esac
    done
    return 0
}

# 内嵌换行检测（防多行注入）
_LF='
'
_has_nl() { case "$1" in *"$_LF"*) return 0 ;; *) return 1 ;; esac; }

# 满盘写不完整检测：写端末尾追加 _TMPEOF，验证完整后原地截掉哨兵行
_TMPEOF='#WAN2ADMIN_TMP_EOF'
tmp_ok() {
    _tsz=$(wc -c < "$1" 2>/dev/null)
    case "$_tsz" in ''|*[!0-9]*) return 1 ;; esac
    _tmk=$(( ${#_TMPEOF} + 1 ))
    if [ "$_tsz" -eq "$_tmk" ]; then
        read -r _tline < "$1" 2>/dev/null || return 1
        [ "$_tline" = "$_TMPEOF" ] || return 1
        _tcut=0
    elif [ "$_tsz" -gt "$_tmk" ]; then
        [ "$(tail -c $(( _tmk + 1 )) "$1" 2>/dev/null)" = "$_LF$_TMPEOF" ] || return 1
        _tcut=$(( _tsz - _tmk ))
    else
        return 1
    fi
    dd if=/dev/null of="$1" bs=1 seek="$_tcut" 2>/dev/null || return 1
}

# 原子提交临时文件：校验哨兵、内容无变化则跳过写盘、可选 chmod、原子 mv
# 返回：0=已更新，1=写入不完整，2=无变更，3=mv 失败
_tmp_commit() {
    _tc_tmp=$1; _tc_dst=$2; _tc_mode=${3:-}
    tmp_ok "$_tc_tmp" || { rm -f "$_tc_tmp" 2>/dev/null; return 1; }
    if cmp -s "$_tc_tmp" "$_tc_dst" 2>/dev/null; then
        rm -f "$_tc_tmp" 2>/dev/null
        return 2
    fi
    [ -n "$_tc_mode" ] && chmod "$_tc_mode" "$_tc_tmp" 2>/dev/null
    mv "$_tc_tmp" "$_tc_dst" 2>/dev/null || { rm -f "$_tc_tmp" 2>/dev/null; return 3; }
    return 0
}

# 追加写快照与失败回滚（ENOSPC 部分写入时截回原长或删除新建文件）
_apw_snap() {
    _APW_F=$1
    _APW_SZ=""
    [ -f "$1" ] || return 0
    _APW_SZ=$(wc -c < "$1" 2>/dev/null)
    case "$_APW_SZ" in '') _APW_SZ="?" ;; *[!0-9]*) _APW_SZ="?" ;; esac
}
_apw_undo() {
    case "$_APW_SZ" in
        '') rm -f "$_APW_F" 2>/dev/null ;;
        *[!0-9]*) ;;
        *) dd if=/dev/null of="$_APW_F" bs=1 seek="$_APW_SZ" 2>/dev/null ;;
    esac
    return 0
}

# uci commit 快照与回滚（防满盘写入不完整）
_ucsnap() {
    _UCSNAP_T="/tmp/wan2admin_ucisnap.$$"
    true > "$_UCSNAP_T" 2>/dev/null
    chmod 600 "$_UCSNAP_T" 2>/dev/null
    cat "/etc/config/$1" >> "$_UCSNAP_T" 2>/dev/null
    return 0
}
_ucundo() {
    cmp -s "$_UCSNAP_T" "/etc/config/$1" 2>/dev/null || \
        cat "$_UCSNAP_T" > "/etc/config/$1" 2>/dev/null
    uci -q revert "$1" 2>/dev/null
    rm -f "$_UCSNAP_T" 2>/dev/null
    return 0
}

# 动态定位 ShellCrash 安装目录（结果存入 _CDIR；_crash_dir 兼容子壳调用）
_crash_dir_into() {
    if [ -n "${CRASHDIR:-}" ] && [ -d "$CRASHDIR" ]; then
        _CDIR="$CRASHDIR"; return
    fi
    if [ -f /etc/profile ]; then
        _CDIR=$(awk -F'=' '/^[[:space:]]*(export[[:space:]]+)?CRASHDIR=/{v=$2; gsub(/['\''"\r\t ]/,"",v); print v; exit}' /etc/profile 2>/dev/null)
        case "$_CDIR" in */ShellCrash) [ -d "$_CDIR" ] && return ;; esac
    fi
    for _CDIR in /data/other_vol/ShellCrash /data/ShellCrash /etc/ShellCrash /usr/share/ShellCrash; do
        [ -d "$_CDIR" ] && return
    done
    [ -d /data/other_vol ] && _CDIR="/data/other_vol/ShellCrash" || _CDIR="/data/ShellCrash"
}
_crash_dir() { _crash_dir_into; echo "$_CDIR"; }

# 原子更新 ShellCrash.cfg 中的单个键
_crash_cfg_set() {
    _ccf=$1; _ckey=$2; _cval=$3
    [ -f "$_ccf" ] || return 1
    grep -qxF "${_ckey}=${_cval}" "$_ccf" 2>/dev/null && return 0
    _cctmp="$(dirname "$_ccf")/.shellcrash.cfg.new.$$"
    _CK="$_ckey" _CV="$_cval" awk '
        BEGIN { k = ENVIRON["_CK"]; v = ENVIRON["_CV"] }
        index($0, k "=") == 1 { print k "=" v; f = 1; next }
        { print }
        END { if (!f) print k "=" v; print "#WAN2ADMIN_TMP_EOF" }
    ' "$_ccf" > "$_cctmp" 2>/dev/null || { rm -f "$_cctmp" 2>/dev/null; return 1; }
    _tmp_commit "$_cctmp" "$_ccf"
    case $? in 0|2) return 0 ;; *) return 1 ;; esac
}

# 取 ShellCrash db_port（白名单校验，失败返回 "0"）
_crash_db_port() {
    _crash_dir_into
    PORT=$(awk -F'=' '$1=="db_port"{v=$2; gsub(/['\''"\r\t ]/,"",v); print v; exit}' "$_CDIR/configs/ShellCrash.cfg" 2>/dev/null)
    [ -z "$PORT" ] && PORT=9999
    { _is_num "$PORT" && [ "${#PORT}" -le 5 ] && [ "$PORT" -gt 0 ] && [ "$PORT" -le 65535 ]; } || PORT=0
    echo "$PORT"
}

_crash_capi() {
    _CT=$1; shift
    _crash_dir_into
    _CSEC=$(awk '
        /^[[:space:]]*secret=/ {
            v = $0; sub(/^[[:space:]]*secret=/, "", v)
            gsub(/['\''"\r\t ]/, "", v); s = v
        }
        END { if (s != "") print s }
    ' "$_CDIR/configs/ShellCrash.cfg" 2>/dev/null)
    case "$_CSEC" in *[!A-Za-z0-9_.+/=~:@-]*) _CSEC="" ;; esac
    [ "${#_CSEC}" -le 128 ] || _CSEC=""
    if [ -n "$_CSEC" ]; then
        curl -s -m "$_CT" -H "Authorization: Bearer $_CSEC" "$@" 2>/dev/null
    else
        curl -s -m "$_CT" "$@" 2>/dev/null
    fi
}

# 从 urlencoded body 取参数（纯 shell 提取，无 %/+ 时零 fork）
P() {
    [ -z "$POST_DATA" ] && return
    _pd="&${POST_DATA}"
    case "$_pd" in
        *"&$1="*) ;;
        *) return ;;
    esac
    raw=${_pd#*"&$1="}
    raw=${raw%%\&*}
    [ -z "$raw" ] && return
    case "$raw" in
        *%*|*+*) ;;
        *) printf '%s' "$raw"; return ;;
    esac
    decoded=$(printf '%s' "$raw" | sed 's/+/ /g; s/\\/\\\\/g; s/%\([0-9A-Fa-f][0-9A-Fa-f]\)/\\x\1/g')
    # shellcheck disable=SC2059
    printf '%b' "$decoded"
}

# 零 fork 版 P：结果写入全局 _PV，需要 URL 解码时退回 P
P_into() {
    _PV=""
    [ -z "$POST_DATA" ] && return
    _pin="&${POST_DATA}"
    case "$_pin" in
        *"&$1="*) ;;
        *) return ;;
    esac
    _PV=${_pin#*"&$1="}
    _PV=${_PV%%\&*}
    case "$_PV" in
        *%*|*+*) _PV=$(P "$1") ;;
    esac
}

# 输出 JSON 头（idempotent）
out_json() {
    [ "$_JSON_HEADER_SENT" = "1" ] && return
    _JSON_HEADER_SENT=1
    printf 'Content-Type: application/json; charset=utf-8\r\n\r\n'
}

# 输出错误并退出
err() {
    out_json
    MSG_ESC=$(printf '%s' "$1" | jesc)
    printf '{"ok":false,"error":"%s"}' "$MSG_ESC"
    exit 0
}

# 输出 ok 简短响应
ok() {
    out_json
    if [ -n "$1" ]; then
        MSG_ESC=$(printf '%s' "$1" | jesc)
        printf '{"ok":true,"msg":"%s"}' "$MSG_ESC"
    else
        printf '{"ok":true}'
    fi
}

# 确保 /etc/firewall.user 包含 wan2 分流初始化与 ShellCrash 旁路块（失败时回滚并返回 1）
ensure_wan2_firewall_user_block() {
    [ -f /etc/firewall.user ] || {
        cat > /etc/firewall.user <<'EOF' 2>/dev/null || { rm -f /etc/firewall.user 2>/dev/null; return 1; }
#!/bin/sh
# This file is interpreted as shell script.
# Put your custom iptables rules here.
EOF
    }
    if ! grep -q "^# ===MWAN3_WAN2_BEGIN===" /etc/firewall.user 2>/dev/null; then
        _apw_snap /etc/firewall.user
        cat >> /etc/firewall.user <<'EOF' 2>/dev/null || { _apw_undo; return 1; }

# ===MWAN3_WAN2_BEGIN===
# 自动恢复 wan_2 设备/域名分流状态（开机 / firewall reload 时执行）
ipset create wan2_homepods hash:mac 2>/dev/null
ipset create wan2_baidu hash:ip family inet 2>/dev/null
# ===MWAN3_MACS===

# ShellCrash 旁路：被 mwan3 指定走 WAN2 的设备/域名不再进入代理透明转发
iptables -t nat -C shellcrash -m set --match-set wan2_homepods src -j RETURN 2>/dev/null || \
  iptables -t nat -I shellcrash -m set --match-set wan2_homepods src -j RETURN 2>/dev/null
iptables -t nat -C shellcrash -m set --match-set wan2_baidu dst -j RETURN 2>/dev/null || \
  iptables -t nat -I shellcrash -m set --match-set wan2_baidu dst -j RETURN 2>/dev/null
iptables -t nat -C shellcrash_dns -m set --match-set wan2_homepods src -j RETURN 2>/dev/null || \
  iptables -t nat -I shellcrash_dns -m set --match-set wan2_homepods src -j RETURN 2>/dev/null
# ===MWAN3_WAN2_END===
EOF
        chmod +x /etc/firewall.user 2>/dev/null || true
    fi
    return 0
}

# SWR 后台异步刷新：单飞锁防堆积，cat 管道落盘检测 ENOSPC，失败删缓存并记录错误日志
swr_refresh() {
    _CF=$1; _FN=$2; _LBL=$3
    ( exec 9>>"${_CF}.lock" 2>/dev/null
      flock -n 9 || exit 0
      { "$_FN" 2>>/tmp/wan2admin_errors.log; echo $? > "${_CF}.tmp.$$.rc"; } \
        | cat > "${_CF}.tmp.$$" 2>/dev/null \
        && [ "$(cat "${_CF}.tmp.$$.rc" 2>/dev/null)" = "0" ] \
        && mv "${_CF}.tmp.$$" "$_CF" \
        || { rm -f "$_CF" "${_CF}.tmp.$$"; echo "[$(date '+%F %T')] SWR $_LBL async refresh failed" >> /tmp/wan2admin_errors.log; }
      rm -f "${_CF}.tmp.$$.rc"
    ) >/dev/null 2>&1 &
}

# SWR 同步写缓存：PID 临时文件写盘校验后原子 mv，并输出给当前客户端
swr_sync_pipe() {
    _SC=$1
    if ! cat > "${_SC}.tmp.$$" 2>/dev/null; then
        rm -f "${_SC}.tmp.$$" 2>/dev/null
        echo "[$(date '+%F %T')] SWR sync write failed (disk full?): $_SC" >> /tmp/wan2admin_errors.log 2>/dev/null
        return 0
    fi
    if [ -s "${_SC}.tmp.$$" ]; then
        mv "${_SC}.tmp.$$" "$_SC" 2>/dev/null && cat "$_SC" || { rm -f "${_SC}.tmp.$$"; }
    else
        rm -f "${_SC}.tmp.$$"
    fi
}

# SWR 统一响应入口：命中未过期直接返缓存，过期触发后台刷新，未命中或 _force=1 同步计算
swr_serve() {
    _SS_F="$CACHE_DIR/$1"; _SS_TTL=$2; _SS_FN=$3; _SS_LBL=$4
    out_json
    P_into _force
    if [ -f "$_SS_F" ] && [ "$_PV" != "1" ]; then
        _SS_AGE=$((_NOW - $(date -r "$_SS_F" +%s 2>/dev/null || echo 0)))
        cat "$_SS_F"
        if [ "$_SS_AGE" -gt "$_SS_TTL" ]; then
            swr_refresh "$_SS_F" "$_SS_FN" "$_SS_LBL"
        fi
        exit 0
    fi
    "$_SS_FN" | swr_sync_pipe "$_SS_F"
}

# 连接表快照（最多每 2 秒刷新一次到 tmpfs，使用非阻塞 flock 单飞）
_ct_snap_path() {
    _snap="$CACHE_DIR/nf_conntrack.snap"
    _ct_age=9999
    if [ -s "$_snap" ]; then
        _ct_mt=$(date -r "$_snap" +%s 2>/dev/null || echo 0)
        _ct_age=$((_NOW - ${_ct_mt:-0}))
    fi
    if [ -s "$_snap" ] && [ "$_ct_age" -ge 0 ] && [ "$_ct_age" -lt 2 ]; then
        echo "$_snap"
        return
    fi
    exec 8>>/tmp/wan2admin_ct.lock 2>/dev/null
    if ! flock -n 8 2>/dev/null; then
        if [ -s "$_snap" ]; then echo "$_snap"; else echo /dev/null; fi
        return
    fi
    if [ -s "$_snap" ]; then
        _ct_mt=$(date -r "$_snap" +%s 2>/dev/null || echo 0)
        _ct_age=$((_NOW - ${_ct_mt:-0}))
        if [ "$_ct_age" -ge 0 ] && [ "$_ct_age" -lt 2 ]; then
            flock -u 8 2>/dev/null
            echo "$_snap"
            return
        fi
    fi
    if [ -r /proc/net/nf_conntrack ]; then
        cat /proc/net/nf_conntrack > "${_snap}.tmp.$$" 2>/dev/null \
            && mv "${_snap}.tmp.$$" "$_snap" \
            || rm -f "${_snap}.tmp.$$"
    fi
    flock -u 8 2>/dev/null
    if [ -s "$_snap" ]; then echo "$_snap"; else echo /dev/null; fi
}

# ---------- 并发锁与镜像回写 helpers ----------
wg_lock() {
    exec 8>>/tmp/wan2admin_wg0.lock 2>/dev/null
    flock -w 5 8 2>/dev/null || err "WG 配置正被其他操作修改，请稍后重试"
}

ddns_lock() {
    exec 7>>/tmp/wan2admin_ddns.lock 2>/dev/null
    flock -w 5 7 2>/dev/null || err "DDNS 配置正被其他操作修改，请稍后重试"
}

fwuser_lock() {
    exec 6>>/tmp/wan2admin_fwuser.lock 2>/dev/null
    flock -w 5 6 2>/dev/null || err "分流持久化配置正被其他操作修改，请稍后重试"
}

# 原子镜像回写（cmp 相同跳过写盘；同目录 tmp+mv 保证断电原子）
_sync_mirror() {
    cmp -s "$1" "$2" 2>/dev/null && return 0
    cat "$1" > "${2}.tmp.$$" 2>/dev/null && \
        mv "${2}.tmp.$$" "$2" 2>/dev/null || rm -f "${2}.tmp.$$" 2>/dev/null
    return 0
}

# 将 /etc/firewall.user 同步回 /data 快照真身（仅当快照存在时）
_fwuser_persist_sync() {
    _PFW=/data/usr/optimize/firewall.user.remote-priority
    [ -f "$_PFW" ] || return 0
    _sync_mirror /etc/firewall.user "$_PFW"
}

# ---------- 读取请求 ----------

# 先从 QUERY_STRING 提取 action，再按需读取 POST body（0 fork）
ACTION=""
_qs="&${QUERY_STRING}&"
case "$_qs" in
    *"&action="*)
        ACTION=${_qs#*"&action="}
        ACTION=${ACTION%%&*}
        ;;
esac

POST_DATA=""
if [ "$REQUEST_METHOD" = "POST" ] && [ "${CONTENT_LENGTH:-0}" -gt 0 ]; then
    # 上限 256KB 防未鉴权超大 POST OOM
    [ "$CONTENT_LENGTH" -gt 262144 ] && err "body 过大"
    POST_DATA=$(head -c "$CONTENT_LENGTH" 2>/dev/null)
    # 校验截断 POST（纯可打印 ASCII 下字节数等于字符数）
    if [ "${#POST_DATA}" -ne "$CONTENT_LENGTH" ]; then
        case "$POST_DATA" in
            *[!" "-"~"]*) ;;
            *) err "POST body 不完整（收到 ${#POST_DATA}/${CONTENT_LENGTH} 字节，连接中断？）— 未应用任何改动" ;;
        esac
    fi
    # POST body 中的 action 优先于 QUERY_STRING
    case "&$POST_DATA" in
        *"&action="*)
            _post_action="&$POST_DATA"
            _post_action=${_post_action#*"&action="}
            _post_action=${_post_action%%\&*}
            [ -n "$_post_action" ] && ACTION="$_post_action"
            ;;
    esac
fi

ACTION="${ACTION:-_none}"

# ---------- 鉴权 ----------

TOKEN_DIR="/tmp/wan2admin_tokens"
if [ "$ACTION" = "login" ] && [ ! -d "$TOKEN_DIR" ]; then
    mkdir -p "$TOKEN_DIR"
    chmod 700 "$TOKEN_DIR"
fi

# 仅本机 cron 以 --shellcrash-provider-refresh 调用时置 1（CGI 环境变量下不可触发）
_CRASH_REFRESH_CLI=0
if [ "${1:-}" = --shellcrash-provider-refresh ] && [ -z "${REQUEST_METHOD:-}${GATEWAY_INTERFACE:-}" ]; then
    _CRASH_REFRESH_CLI=1
fi

case "$ACTION" in
    login|ping) ;;
    *)
        if [ "$_CRASH_REFRESH_CLI" = 1 ]; then :; else
        TOKEN=""
        case "${HTTP_AUTHORIZATION:-}" in
            "Bearer "*) TOKEN=${HTTP_AUTHORIZATION#"Bearer "} ;;
        esac
        if [ -z "$TOKEN" ] || ! _is_hex_token "$TOKEN"; then
            out_json
            printf '{"ok":false,"error":"未登录","code":401}'
            exit 0
        fi
        if [ ! -f "$TOKEN_DIR/$TOKEN" ]; then
            out_json
            printf '{"ok":false,"error":"会话过期","code":401}'
            exit 0
        fi
        # 零 fork 续期 mtime
        : > "$TOKEN_DIR/$TOKEN"
        fi
        ;;
esac

# ---------- 系统信息收集（带缓存）----------

CACHE_DIR="/tmp/wan2admin_cache"
[ -d "$CACHE_DIR" ] || mkdir -p "$CACHE_DIR"

_NOW=$(date +%s)

# ---------- 热路径快速分发 ----------
# 分段顶层 case：命中轮询热路径即刻 exit，避免 ash 解析后续主 case。
_FAST_HIT=1
case "$ACTION" in

ping)
    out_json
    # 返回 token 实际有效性（只读不续期）
    _PT=""
    case "${HTTP_AUTHORIZATION:-}" in "Bearer "*) _PT=${HTTP_AUTHORIZATION#"Bearer "} ;; esac
    if [ -n "$_PT" ] && _is_hex_token "$_PT" && [ -f "$TOKEN_DIR/$_PT" ]; then
        printf '{"ok":true,"authed":true}'
    else
        printf '{"ok":true,"authed":false}'
    fi
    ;;

*) _FAST_HIT=0 ;;
esac; _FAST_RC=$?; [ "$_FAST_HIT" = 1 ] && exit "$_FAST_RC"
_FAST_HIT=1
case "$ACTION" in

# ============ 日志 ============
# 源预过滤、环形 tail、字面过滤与 JSON 转义合并为单次 awk 流式输出
logs)
    P_into src;  SRC=$_PV
    P_into grep; GREP=$_PV
    out_json
    PRE=""; N=100; FILE=""
    case "$SRC" in
        syslog)  N=200 ;;
        # 用户态守护日志写入 /tmp/messages 或 /tmp/wg-up.log，不可读时回落 dmesg
        mwan3)   PRE="mwan3";     [ -r /tmp/messages ] && FILE=/tmp/messages ;;
        pppoe)   PRE="ppp|pppoe"; [ -r /tmp/messages ] && FILE=/tmp/messages ;;
        wg)      PRE="wireguard"; [ -r /tmp/wg-up.log ] && { FILE=/tmp/wg-up.log; PRE=""; } ;;
        panel-err)
            FILE=/tmp/wan2admin_errors.log; N=200
            if [ ! -f "$FILE" ]; then
                printf '{"log":"(暂无面板错误日志 — cron 跑顺利就不会写)"}'
                exit 0
            fi
            ;;
        panel-alert)
            FILE=/tmp/wan2admin_alerts.log; N=100
            if [ ! -f "$FILE" ]; then
                printf '{"log":"(暂无告警 — 第一次设备介入 / WAN IP 变化 / 高连接数 才会写)"}'
                exit 0
            fi
            ;;
        *)
            printf '{"log":"未知日志源"}'
            exit 0
            ;;
    esac
    _LOGFLT="$GREP"; export _LOGFLT
    _LOG_AWK='
        BEGIN { flt = tolower(ENVIRON["_LOGFLT"]) }
        {
            if (pre != "" && tolower($0) !~ pre) next
            ring[c % n] = $0; c++
        }
        END {
            start = (c > n) ? c - n : 0
            for (i = start; i < c; i++) {
                line = ring[i % n]
                if (flt != "" && index(tolower(line), flt) == 0) continue
                gsub(/\\/, "\\\\", line); gsub(/"/, "\\\"", line)
                gsub(/\r/, "\\r", line); gsub(/\t/, "\\t", line)
                gsub(/[\001-\010\013\014\016-\037]/, "?", line)
                if (out) printf "\\n"
                printf "%s", line
                out = 1
            }
        }'
    printf '{"log":"'
    if [ -n "$FILE" ]; then
        awk -v pre="$PRE" -v n="$N" "$_LOG_AWK" "$FILE" 2>/dev/null
    else
        dmesg 2>/dev/null | awk -v pre="$PRE" -v n="$N" "$_LOG_AWK"
    fi
    printf '"}'
    ;;

*) _FAST_HIT=0 ;;
esac; _FAST_RC=$?; [ "$_FAST_HIT" = 1 ] && exit "$_FAST_RC"

# 动态解析 WAN 逻辑口对应的 L3 网卡（兼容 PPPoE / DHCP / Static IP）
_wan_l3_dev_into() {
    _WDEV=""; _WUPTIME=0
    local _w="$1" _cands="$1" _ub _n _k _d=""
    [ "$_w" = "wan_2" ] && _cands="wan_2 wan2"
    for _n in $_cands; do
        _ub=$(ubus call "network.interface.${_n}" status 2>/dev/null || true)
        if [ -n "$_ub" ]; then
            set -- $(printf '%s' "$_ub" | awk -F'"' '
                /"l3_device"/ && !l3 { l3=$4 }
                /"device"/    && !dv { dv=$4 }
                /"uptime":/   && !up { if (match($0, /[0-9]+/)) up=substr($0, RSTART, RLENGTH) }
                END { print (l3 != "" ? l3 : (dv != "" ? dv : "-")), up+0 }
            ')
            if [ "${1:-}" != "-" ] && [ -n "${1:-}" ] && [ -d "/sys/class/net/$1" ]; then
                _WDEV="$1"; _WUPTIME=${2:-0}; return 0
            fi
        fi
        if [ -d "/sys/class/net/pppoe-${_n}" ]; then
            _WDEV="pppoe-${_n}"; return 0
        fi
        for _k in device ifname; do
            _d=$(uci -q get "network.${_n}.${_k}" 2>/dev/null || true)
            _d=${_d%% *}
            if [ -n "$_d" ] && [ -d "/sys/class/net/$_d" ]; then
                _WDEV="$_d"; return 0
            fi
        done
    done
    if [ "$_w" = "wan" ]; then
        _d=$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev"){d=$(i+1); if(d !~ /^(wg|tun|utun|lo)/){print d; exit}}}')
        if [ -n "$_d" ] && [ -d "/sys/class/net/$_d" ]; then
            _WDEV="$_d"; return 0
        fi
    fi
    return 1
}

_wan_configured() {
    local _w="$1" _cands="$1" _n
    [ "$_w" = "wan_2" ] && _cands="wan_2 wan2"
    for _n in $_cands; do
        uci -q get "network.${_n}" >/dev/null 2>&1 && return 0
        [ -d "/sys/class/net/pppoe-${_n}" ] && return 0
    done
    [ "$_w" = "wan" ] && return 0
    return 1
}

# 缓存解析后的 WAN 网卡名（TTL 30s），避免高频轮询重复调用 ubus/uci
_wan_devs_cached() {
    _W1DEV=""; _W2DEV=""
    local _cf=/tmp/wan2admin_wan_devs _age=999999 _mt _line=""
    if [ -f "$_cf" ]; then
        _mt=$(stat -c %Y "$_cf" 2>/dev/null || echo 0)
        _age=$((_NOW - _mt))
    fi
    if [ "$_age" -le 30 ]; then
        read -r _line < "$_cf" 2>/dev/null || _line=""
        _W1DEV=${_line%%|*}; _W2DEV=${_line#*|}
        if { [ -z "$_W1DEV" ] || [ -d "/sys/class/net/$_W1DEV" ]; } && \
           { [ -z "$_W2DEV" ] || [ -d "/sys/class/net/$_W2DEV" ]; }; then
            return 0
        fi
    fi
    _wan_l3_dev_into wan || true; _W1DEV="$_WDEV"
    _wan_configured wan_2 && { _wan_l3_dev_into wan_2 || true; _W2DEV="$_WDEV"; } || _W2DEV=""
    printf '%s|%s\n' "$_W1DEV" "$_W2DEV" > "${_cf}.tmp.$$" 2>/dev/null && mv -f "${_cf}.tmp.$$" "$_cf" 2>/dev/null || true
}

_FAST_HIT=1
case "$ACTION" in

traffic_snapshot)
    out_json
    HISTORY_DIR=/tmp/wan2admin_traffic
    P_into record; RECORD=$_PV
    [ "$RECORD" = "1" ] && [ ! -d "$HISTORY_DIR" ] && mkdir -p "$HISTORY_DIR"
    _wan_devs_cached
    _SPEC="wan=$_W1DEV"
    [ -n "$_W2DEV" ] && _SPEC="$_SPEC wan_2=$_W2DEV"
    _SPEC="$_SPEC br-lan=br-lan wg0=wg0"
    # 单次 awk 读取全部接口统计并按需追加历史 CSV（历史文件截断由 cron GC 负责）
    awk -v now="$_NOW" -v record="$RECORD" -v hdir="$HISTORY_DIR" -v spec="$_SPEC" '
        BEGIN {
            n = split(spec, pairs, " ")
            first = 1
            printf "{\"ts\":%d,\"ifaces\":[", now
        }
        END {
            for (i = 1; i <= n; i++) {
                eq = index(pairs[i], "=")
                lname = substr(pairs[i], 1, eq - 1)
                dev = substr(pairs[i], eq + 1)
                if (dev == "") continue
                base = "/sys/class/net/" dev
                rx_f = base "/statistics/rx_bytes"
                tx_f = base "/statistics/tx_bytes"
                if ((getline rx < rx_f) <= 0) { close(rx_f); continue }
                close(rx_f)
                if ((getline tx < tx_f) <= 0) { close(tx_f); continue }
                close(tx_f)
                if (!first) printf ","
                first = 0
                printf "{\"name\":\"%s\",\"dev\":\"%s\",\"rx\":%s,\"tx\":%s}", lname, dev, rx, tx
                if (record == "1") {
                    csv = hdir "/" lname ".csv"
                    printf "%d %s %s\n", now, rx, tx >> csv
                    close(csv)
                }
            }
            printf "]}"
        }
    ' /dev/null
    ;;

*) _FAST_HIT=0 ;;
esac; _FAST_RC=$?; [ "$_FAST_HIT" = 1 ] && exit "$_FAST_RC"
_FAST_HIT=1
case "$ACTION" in

traffic_history)
    out_json
    P_into iface; IFACE=$_PV
    [ -z "$IFACE" ] && IFACE="wan"
    HISTORY_DIR=/tmp/wan2admin_traffic
    FILE=""
    case "$IFACE" in
        wan|pppoe-wan)
            IFACE="wan"
            [ -f "$HISTORY_DIR/wan.csv" ] && FILE="$HISTORY_DIR/wan.csv" || FILE="$HISTORY_DIR/pppoe-wan.csv"
            ;;
        wan_2|wan2|pppoe-wan_2)
            IFACE="wan_2"
            [ -f "$HISTORY_DIR/wan_2.csv" ] && FILE="$HISTORY_DIR/wan_2.csv" || FILE="$HISTORY_DIR/pppoe-wan_2.csv"
            ;;
        br-lan|wg0)
            FILE="$HISTORY_DIR/${IFACE}.csv"
            ;;
        *)
            IFACE="wan"
            [ -f "$HISTORY_DIR/wan.csv" ] && FILE="$HISTORY_DIR/wan.csv" || FILE="$HISTORY_DIR/pppoe-wan.csv"
            ;;
    esac
    POINTS=""
    if [ -f "$FILE" ]; then
        # 跳过字段数异常或 ts 粘连的坏行，速率越界（<0 或 ≥2^31）归零，%.0f 避免 32 位整型溢出
        POINTS=$(awk '
        NF != 3 || length($1) > 10 || $1 ~ /[^0-9]/ || $2 ~ /[^0-9]/ || $3 ~ /[^0-9]/ { next }
        prev_ts != "" {
            dt=$1-prev_ts
            if (dt>0) {
                rxr=int(($2-prev_rx)/dt); if(rxr<0 || rxr>2147483647) rxr=0
                txr=int(($3-prev_tx)/dt); if(txr<0 || txr>2147483647) txr=0
                if (out++) printf ","
                printf "{\"ts\":%.0f,\"rx_bps\":%.0f,\"tx_bps\":%.0f}", $1, rxr, txr
            }
        }
        { prev_ts=$1; prev_rx=$2; prev_tx=$3 }' "$FILE")
    fi
    printf '{"iface":"%s","points":[%s]}' "$IFACE" "$POINTS"
    ;;

*) _FAST_HIT=0 ;;
esac; _FAST_RC=$?; [ "$_FAST_HIT" = 1 ] && exit "$_FAST_RC"
_FAST_HIT=1
case "$ACTION" in

traffic_by_device)
    _tbd_compute() {
        _LEASES=/tmp/dhcp.leases; [ -r "$_LEASES" ] || _LEASES=/dev/null
        _CTF=$(_ct_snap_path)
        awk '
        FILENAME ~ /dhcp\.leases$/ {
            ip = $3; mac = $2; host = $4
            if (host == "*") host = ""
            if (mac !~ /^[0-9a-fA-F]{2}(:[0-9a-fA-F]{2}){5}$/) mac = ""
            gsub(/[^a-zA-Z0-9._-]/, "", host)
            if (length(host) > 63) host = substr(host, 1, 63)
            macs[ip] = mac
            hosts[ip] = host
            next
        }
        /ESTABLISHED|SYN_SENT/ {
            ip = ""; bytes = 0
            for (i = 1; i <= NF; i++) {
                if ($i ~ /^src=(192\.168\.|10\.|172\.(1[6-9]|2[0-9]|3[01])\.)/) { split($i, a, "="); ip = a[2] }
                else if ($i ~ /^bytes=/) { split($i, a, "="); bytes += a[2] }
            }
            if (ip) { n[ip]++; b[ip] += bytes }
        }
        END {
            for (ip in n) printf "%.0f %s %d %s %s\n", b[ip], ip, n[ip], \
                (macs[ip] == "" ? "-" : macs[ip]), (hosts[ip] == "" ? "-" : hosts[ip])
        }
    ' "$_LEASES" "$_CTF" 2>/dev/null \
    | sort -rn | head -20 \
    | awk '
        BEGIN { ORS=""; printf "{\"devices\":[" }
        {
            if (NR > 1) printf ","
            bytes = $1 + 0; ip = $2; conn = $3; mac = ($4 == "-" ? "" : $4); host = ($5 == "-" ? "" : $5)
            printf "{\"ip\":\"%s\",\"mac\":\"%s\",\"hostname\":\"%s\",\"connections\":%d,\"bytes\":%.0f}", \
                ip, mac, host, conn, bytes
        }
        END { print "]}" }
    '
    }
    swr_serve traffic_by_device.json 10 _tbd_compute "traffic_by_device"
    ;;

*) _FAST_HIT=0 ;;
esac; _FAST_RC=$?; [ "$_FAST_HIT" = 1 ] && exit "$_FAST_RC"
_FAST_HIT=1
case "$ACTION" in

traffic_top_ports)
    _ports_compute() {
    # 只取每行首个 dport=（原始方向目标端口）
    awk '
        /ESTABLISHED/ {
            if (split($0, fields, "dport=") >= 2) {
                split(fields[2], a, " ")
                port = a[1] + 0
                if (port > 0 && port <= 65535) p[port]++
            }
        }
        END {
            for (port in p) printf "%d %d\n", p[port], port
        }
    ' "$(_ct_snap_path)" 2>/dev/null | sort -rn | head -15 | awk '
        BEGIN { ORS=""; printf "{\"ports\":[" }
        {
            count = $1; port = $2
            svc = ""
            if (port == 80) svc = "HTTP"
            else if (port == 443) svc = "HTTPS"
            else if (port == 22) svc = "SSH"
            else if (port == 53) svc = "DNS"
            else if (port == 5223) svc = "iCloud Push"
            else if (port == 5228) svc = "GCM/Google"
            else if (port >= 3478 && port <= 3482) svc = "STUN/HKSV"
            else if (port >= 6881 && port <= 6889) svc = "BitTorrent"
            else if (port >= 30000 && port <= 30009) svc = "P2P预留"
            if (NR > 1) printf ","
            printf "{\"port\":%d,\"count\":%d,\"service\":\"%s\"}", port, count, svc
        }
        END { printf "]}" }
    '
    }
    swr_serve traffic_top_ports.json 10 _ports_compute "traffic_top_ports"
    ;;

*) _FAST_HIT=0 ;;
esac; _FAST_RC=$?; [ "$_FAST_HIT" = 1 ] && exit "$_FAST_RC"
_FAST_HIT=1
case "$ACTION" in

traffic_alerts)
    _alerts_compute() {
    ALERT_LOG=/tmp/wan2admin_alerts.log
    THRESHOLD_MBPS=$(uci -q get wan2admin.alert.mbps_threshold 2>/dev/null)
    THRESHOLD_CONN=$(uci -q get wan2admin.alert.conn_threshold 2>/dev/null)
    case "$THRESHOLD_MBPS" in ''|*[!0-9]*|0?*) THRESHOLD_MBPS=50 ;; esac
    case "$THRESHOLD_CONN" in ''|*[!0-9]*|0?*) THRESHOLD_CONN=200 ;; esac
    [ ${#THRESHOLD_MBPS} -le 6 ] || THRESHOLD_MBPS=50
    [ ${#THRESHOLD_CONN} -le 6 ] || THRESHOLD_CONN=200

    # 单 awk 完成 conntrack 聚合、dhcp.leases 主机名关联与 1 小时去重告警追加（日志截断由 cron GC 负责）
    ALERTS=$(awk -F'src=' -v t="$THRESHOLD_CONN" -v now="$_NOW" \
                 -v leases=/tmp/dhcp.leases -v alog="$ALERT_LOG" '
        BEGIN {
            while ((getline l < leases) > 0) {
                split(l, f, " ")
                h = f[4]; if (h == "*") h = ""
                gsub(/[^a-zA-Z0-9._-]/, "", h)
                host[f[3]] = substr(h, 1, 32)
            }
            close(leases)
            while ((getline l < alog) > 0) {
                split(l, f, "|")
                if (f[2] ~ /^conn:/ && f[1] ~ /^[0-9]{1,10}$/) last[substr(f[2], 6)] = f[1] + 0
            }
            close(alog)
        }
        /ESTABLISHED|SYN_SENT/ {
            for (i = 1; i <= NF; i++)
                if ($i ~ /^(192\.168\.|10\.|172\.(1[6-9]|2[0-9]|3[01])\.)/) { split($i, a, " "); n[a[1]]++ }
        }
        END {
            out = ""
            for (ip in n) {
                if (n[ip] <= t + 0) continue
                if (ip !~ /^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$/) continue
                h = host[ip]
                msg = "设备 " ip
                if (h != "") msg = msg " (" h ")"
                msg = msg " 连接数 " n[ip] " 异常高（阈值 " t "）"
                if (out != "") out = out ","
                out = out "{\"level\":\"warn\",\"type\":\"conn\",\"msg\":\"" msg "\"}"
                if (!(ip in last) || now - last[ip] > 3600)
                    print now "|conn:" ip "|warn|" msg >> alog
            }
            printf "%s", out
        }
    ' "$(_ct_snap_path)" 2>/dev/null)

    printf '{"alerts":[%s],"threshold":{"mbps":%d,"conn":%d}}' "$ALERTS" "$THRESHOLD_MBPS" "$THRESHOLD_CONN"
    }
    swr_serve traffic_alerts.json 10 _alerts_compute "traffic_alerts"
    ;;

*) _FAST_HIT=0 ;;
esac; _FAST_RC=$?; [ "$_FAST_HIT" = 1 ] && exit "$_FAST_RC"
_FAST_HIT=1
case "$ACTION" in

proc_list)
    out_json
    P_into sort;  SORT=$_PV
    P_into limit; LIMIT=$_PV
    _is_num "$LIMIT" || LIMIT=30
    _psn_ztrim "$LIMIT"; LIMIT=$_PZ
    [ "$LIMIT" -gt 100 ] 2>/dev/null && LIMIT=100
    [ "$LIMIT" -lt 5 ] 2>/dev/null && LIMIT=5
    case "$SORT" in cpu|mem|pid) ;; *) SORT=mem ;; esac

    # 单 awk 读取 meminfo + loadavg + cpuinfo + stat
    SUMMARY=$(awk '
        FILENAME ~ /meminfo$/ {
            if ($1 == "MemTotal:")    mt = $2
            else if ($1 == "MemFree:")     mf = $2
            else if ($1 == "MemAvailable:") ma = $2
            next
        }
        FILENAME ~ /loadavg$/ {
            la = $1 "/" $2 "/" $3
            next
        }
        FILENAME ~ /cpuinfo$/ && $1 == "processor" {
            cores++
            next
        }
        FILENAME ~ /\/stat$/ && $1 == "cpu" {
            tot = $2+$3+$4+$5+$6+$7+$8
            idle = (tot > 0) ? $5*100/tot : 0
            cpu_tot = tot
            cpu_idle = $5
            nextfile
        }
        END {
            if (ma == "") ma = mf
            used = mt - ma
            if (cores < 1) cores = 1
            printf "%d %d %d %d %.1f %s %.0f %.0f %d", mt+0, mf+0, ma+0, used, idle+0, la, cpu_tot+0, cpu_idle+0, cores
        }
    ' /proc/meminfo /proc/loadavg /proc/cpuinfo /proc/stat)
    set -- $SUMMARY
    MEM_TOTAL=$1; MEM_FREE=$2; MEM_USED=$4; CPU_IDLE_PCT=$5; LOAD=$6; CPU_TOTAL_JIFFIES=$7; CPU_IDLE_JIFFIES=$8; NUM_CORES=$9
    set -- /proc/[0-9]*
    PROC_COUNT=$#

    # 读取上次 CPU 快照用于计算区间 CPU%
    SNAP_F=/tmp/wan2admin_proc_snap
    SNAP_AGE=999
    SNAP_PREV_TOTAL=0
    SNAP_PREV_IDLE=""
    if [ -f "$SNAP_F" ]; then
        HEAD=""
        read -r HEAD < "$SNAP_F" 2>/dev/null || true
        case "$HEAD" in
            "TS:"*)
                SNAP_TS=${HEAD#TS:}
                SNAP_TS=${SNAP_TS%% *}
                SNAP_PREV_TOTAL=${HEAD#*TOT:}
                SNAP_PREV_TOTAL=${SNAP_PREV_TOTAL%% *}
                case "$HEAD" in
                    *" IDLE:"*) SNAP_PREV_IDLE=${HEAD#*IDLE:}; SNAP_PREV_IDLE=${SNAP_PREV_IDLE%% *} ;;
                esac
                _is_num "$SNAP_TS" || SNAP_TS=$_NOW
                _is_num "$SNAP_PREV_TOTAL" || SNAP_PREV_TOTAL=0
                _is_num "$SNAP_PREV_IDLE" || SNAP_PREV_IDLE=""
                SNAP_AGE=$((_NOW - SNAP_TS))
                [ "$SNAP_AGE" -lt 0 ] && SNAP_AGE=999
                [ "$SNAP_AGE" -gt 300 ] && SNAP_PREV_TOTAL=0
                ;;
        esac
    fi

    SELF_PATTERNS="wan2admin|uhttpd.*7777|api\\.sh"

    # sort=mem 时读 /proc/<pid>/status 取精确 VmRSS，否则按 stat 的 rss_pages * 4 估算
    NEED_RSS=0
    [ "$SORT" = "mem" ] && NEED_RSS=1
    DELTA_TOTAL=0
    [ "$SNAP_PREV_TOTAL" -gt 0 ] 2>/dev/null && [ "$CPU_TOTAL_JIFFIES" -gt "$SNAP_PREV_TOTAL" ] 2>/dev/null && \
        DELTA_TOTAL=$((CPU_TOTAL_JIFFIES - SNAP_PREV_TOTAL))
    CPU_WIN_SEC=-1
    if [ "$DELTA_TOTAL" -gt 0 ] && [ -n "$SNAP_PREV_IDLE" ] && [ "$CPU_IDLE_JIFFIES" -ge "$SNAP_PREV_IDLE" ] 2>/dev/null; then
        _IDLE_PM=$(( (CPU_IDLE_JIFFIES - SNAP_PREV_IDLE) * 1000 / DELTA_TOTAL ))
        CPU_IDLE_PCT="$((_IDLE_PM / 10)).$((_IDLE_PM % 10))"
        CPU_WIN_SEC=$SNAP_AGE
    fi
    case "$SORT" in
        mem) SORT_FIELD=2 ;;
        cpu) SORT_FIELD=7 ;;
        pid) SORT_FIELD=1 ;;
        *)   SORT_FIELD=2 ;;
    esac
    SNAP_TMP="${SNAP_F}.tmp.$$"
    TOP=$(printf '%s\n' /proc/[0-9]* | awk \
        -v need_rss="$NEED_RSS" \
        -v snap_f="$SNAP_F" \
        -v snap_tmp="$SNAP_TMP" \
        -v snap_hdr="TS:$_NOW TOT:$CPU_TOTAL_JIFFIES IDLE:$CPU_IDLE_JIFFIES" \
        -v delta_total="$DELTA_TOTAL" \
        -v cores="$NUM_CORES" \
        -v sf="$SORT_FIELD" -v lim="$LIMIT" '
        BEGIN {
            print snap_hdr > snap_tmp
            if (delta_total > 0) {
                while ((getline ln < snap_f) > 0) {
                    if (substr(ln, 1, 3) == "TS:") continue
                    p = ln
                    sub(/:.*/, "", p)
                    j = ln; sub(/^[^:]+:/, "", j)
                    if (p ~ /^[0-9]+$/ && j ~ /^[0-9]+$/) prev[p+0] = j+0
                }
                close(snap_f)
            }
        }
        {
            pid = $0; sub(/\/proc\//, "", pid)
            stat_f = "/proc/" pid "/stat"

            if ((getline stat_line < stat_f) <= 0) { close(stat_f); next }
            close(stat_f)

            n = length(stat_line); i = n
            while (i > 0 && substr(stat_line, i, 1) != ")") i--
            if (i == 0) next
            comm_only = stat_line
            sub(/^[0-9]+ \(/, "", comm_only)
            comm_only = substr(comm_only, 1, i - index(stat_line, "(") - 1)
            rest = substr(stat_line, i+2)
            split(rest, f, " ")
            state = f[1]; ppid = f[2]
            utime = f[12]+0; stime = f[13]+0
            rss_pages = f[22]+0
            jiffies = utime + stime

            cpu_pct = 0
            if (delta_total > 0 && (pid+0) in prev) {
                dj = jiffies - prev[pid+0]
                if (dj > 0) {
                    cpu_pct = dj * 100 * cores / delta_total
                    if (cpu_pct < 0) cpu_pct = 0
                    if (cpu_pct > 100 * cores) cpu_pct = 100 * cores
                }
            }

            if (need_rss) {
                statu_f = "/proc/" pid "/status"
                rss_kb = 0
                while ((getline ll < statu_f) > 0) {
                    if (ll ~ /^VmRSS:/) { split(ll, a, /[ \t]+/); rss_kb = a[2]+0; break }
                }
                close(statu_f)
            } else {
                rss_kb = rss_pages * 4
            }

            gsub(/\|/, "_", comm_only)
            print pid ":" jiffies > snap_tmp
            nl++
            lines[nl] = sprintf("%s|%s|%s|%s|%s|%s|%.1f|%s", pid, rss_kb, jiffies, state, ppid, comm_only, cpu_pct, jiffies)
            if (sf == 1)      keys[nl] = pid + 0
            else if (sf == 2) keys[nl] = rss_kb + 0
            else              keys[nl] = sprintf("%.1f", cpu_pct) + 0
        }
        END {
            print "#WAN2ADMIN_TMP_EOF" > snap_tmp
            close(snap_tmp)
            for (r = 0; r < lim && r < nl; r++) {
                best = ""; bi = 0
                for (i = 1; i <= nl; i++)
                    if (!(i in done) && (bi == 0 || keys[i] > best || (keys[i] == best && lines[i] > lines[bi]))) { best = keys[i]; bi = i }
                if (bi == 0) break
                done[bi] = 1
                print lines[bi]
            }
        }
    ')
    if tmp_ok "$SNAP_TMP"; then
        mv "$SNAP_TMP" "$SNAP_F" 2>/dev/null || rm -f "$SNAP_TMP" 2>/dev/null
    else
        rm -f "$SNAP_TMP" 2>/dev/null
        echo "[$(date '+%F %T')] proc_list snapshot write failed (disk full?)" >> /tmp/wan2admin_errors.log 2>/dev/null
    fi

    # 一次 ps w 关联 top-N 进程 cmdline 并输出 JSON
    PROCS_JSON=$( { printf '%s\n===PS===\n' "$TOP"; ps w 2>/dev/null; } | awk -F'|' -v pat="$SELF_PATTERNS" '
        function jesc(s,   r) {
            r = s
            gsub(/\\/, "\\\\", r)
            gsub(/"/, "\\\"", r)
            gsub(/\r/, "\\r", r)
            gsub(/\t/, " ", r)
            gsub(/[\001-\010\013\014\016-\037]/, "?", r)
            return r
        }
        $0 == "===PS===" { psmode = 1; next }
        psmode {
            nw = split($0, w, /[ \t]+/)
            o = (w[1] == "") ? 1 : 0
            if (!cmdcol) {
                for (i = 1 + o; i <= nw; i++)
                    if (w[i] == "COMMAND") { cmdcol = i - o; break }
                next
            }
            p = w[1 + o]
            if (!(p in want)) next
            c = ""
            for (i = cmdcol + o; i <= nw; i++) { if (i > cmdcol + o) c = c " "; c = c w[i] }
            cmd[p] = c
            next
        }
        NF >= 7 {
            order[++cnt] = $1
            want[$1] = 1
            rss[$1] = $2; jiff[$1] = $3; st[$1] = $4
            ppid[$1] = $5; comm[$1] = $6; cpu[$1] = $7
        }
        END {
            for (i = 1; i <= cnt; i++) {
                p = order[i]
                c = (p in cmd && cmd[p] != "") ? cmd[p] : "[" comm[p] "]"
                if (length(c) > 140) c = substr(c, 1, 137) "..."
                c = jesc(c); cm = jesc(comm[p])
                self = (c ~ pat) ? "true" : "false"
                printf "%s{\"pid\":%s,\"rss_kb\":%s,\"jiffies\":%s,\"state\":\"%s\",\"ppid\":%s,\"comm\":\"%s\",\"cpu_pct\":%s,\"cmd\":\"%s\",\"self\":%s}", \
                    (i > 1 ? "," : ""), p, rss[p], jiff[p], st[p], ppid[p], cm, cpu[p]+0, c, self
            }
        }
    ')

    SNAP_AGE_OUT=-1
    [ "$DELTA_TOTAL" -gt 0 ] 2>/dev/null && SNAP_AGE_OUT=$SNAP_AGE
    printf '{"summary":{"proc_count":%s,"mem_total_kb":%s,"mem_used_kb":%s,"mem_free_kb":%s,"cpu_idle_pct":%s,"loadavg":"%s","cores":%s,"snapshot_age_sec":%s,"cpu_win_sec":%s},"sort":"%s","limit":%s,"procs":[%s]}' \
        "$PROC_COUNT" "${MEM_TOTAL:-0}" "${MEM_USED:-0}" "${MEM_FREE:-0}" "${CPU_IDLE_PCT:-0}" "$LOAD" \
        "$NUM_CORES" "$SNAP_AGE_OUT" "$CPU_WIN_SEC" \
        "$SORT" "$LIMIT" "$PROCS_JSON"
    ;;

*)
    _FAST_HIT=0
    ;;

esac
_FAST_RC=$?
[ "$_FAST_HIT" = 1 ] && exit "$_FAST_RC"

# ---------- 主 case 专用的工具函数 ----------
# 下方函数仅服务主 case（及彼此）；快速分发命中的热路径在此先 exit，避免每次轮询解析。

# ---------- dual-ddns.sh 后端辅助函数 ----------
# 面板 DDNS 后端为 dual-ddns.sh，通过修改脚本中的 MAIN_DOMAINS 并触发执行生效。
DUAL_DDNS=/data/usr/optimize/dual-ddns.sh

dual_ddns_cron_on() {
    grep -q '/data/usr/optimize/dual-ddns.sh' /etc/crontabs/root 2>/dev/null
}

dual_ddns_zone() {
    sed -n '/^ZONE_NAME="[^"]*"$/{s/^ZONE_NAME="\([^"]*\)"$/\1/p;q;}' "$DUAL_DDNS" 2>/dev/null
}

dual_ddns_mains() {
    sed -n '/^MAIN_DOMAINS="[^"]*"$/{s/^MAIN_DOMAINS="\([^"]*\)"$/\1/p;q;}' "$DUAL_DDNS" 2>/dev/null
}

# www:example.com → www.example.com。成功时打印规范名，失败返回 1。
dual_norm_domain() {
    D="$1"
    case "$D" in
        *:*)
            LEFT=${D%%:*}
            RIGHT=${D#*:}
            case "$LEFT" in ''|*.*|*[!A-Za-z0-9-]*) return 1 ;; esac
            case "$RIGHT" in ''|*:*|*.*) ;; *) return 1 ;; esac
            D="${LEFT}.${RIGHT}"
            ;;
    esac
    # 总长 <=253：正则 {0,61} 已约束每标签 <=63，但没有整串上限；补齐
    # ddns-go 侧 {3,253} 的总长门（超长域名 provider 侧必拒），在写
    # MAIN_DOMAINS 前拦下，保持 err-before-write / 零写。
    [ "${#D}" -le 253 ] || return 1
    echo "$D" | grep -qE '^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$' || return 1
    printf '%s' "$D"
}

dual_ddns_write_mains() {
    LIST="$1"
    [ -w "$DUAL_DDNS" ] || err "dual-ddns.sh 不可写"
    TMP="/data/usr/optimize/.dual-ddns.new.$$"
    awk -v list="$LIST" '
        /^MAIN_DOMAINS="/ {
            if (seen++) { print; next }
            print "MAIN_DOMAINS=\"" list "\""
            next
        }
        { print }
        END { if (!seen) exit 1 }
    ' "$DUAL_DDNS" > "$TMP" || {
        rm -f "$TMP"
        err "脚本里没有 MAIN_DOMAINS 行，未改"
    }
    if cmp -s "$TMP" "$DUAL_DDNS" 2>/dev/null; then
        rm -f "$TMP"
        return 0
    fi
    cp "$DUAL_DDNS" "${DUAL_DDNS}.bak" 2>/dev/null
    mv "$TMP" "$DUAL_DDNS" || {
        rm -f "$TMP"
        err "脚本落盘失败，未改"
    }
    chmod +x "$DUAL_DDNS" 2>/dev/null
}

dual_ddns_run() {
    [ -x "$DUAL_DDNS" ] || return 1
    mkdir -p /tmp/dual-ddns
    : > /tmp/dual-ddns/force
    "$DUAL_DDNS" >/dev/null 2>&1 || true
}

# 性能：jesc 带行数上限版 — 等价 `head -n N | jesc`（NR 超限即 exit，与 head 同为
# 流式提前退出），每处省 1 个 head fork；诊断/运维只读路径共 ~10 处调用
jesc_n() {
    awk -v n="$1" 'BEGIN{ORS=""} NR>n{exit} {
        gsub(/\\/, "\\\\");
        gsub(/"/, "\\\"");
        gsub(/\r/, "\\r");
        gsub(/\t/, "\\t");
        gsub(/[\001-\010\013\014\016-\037]/, "?");
        if (NR>1) print "\\n";
        print
    }'
}

# 单行短字符串 JSON 转义：无反斜杠/引号/控制字符时直出（0 fork）；
# [![:print:]] 捕获 Tab/CR/LF 等控制字符（UTF-8 中文也会转回 jesc 安全处理）。
_jesc_inline() {
    _s=$1
    case "$_s" in
        *\\*|*\"*|*[![:print:]]*) printf '%s' "$_s" | jesc ;;
        *) printf '%s' "$_s" ;;
    esac
}

# 性能：shell 内建 MAC 校验（替代 echo X | grep -qE 正则）
_is_mac() { case "$1" in [0-9A-F][0-9A-F]:[0-9A-F][0-9A-F]:[0-9A-F][0-9A-F]:[0-9A-F][0-9A-F]:[0-9A-F][0-9A-F]:[0-9A-F][0-9A-F]) return 0 ;; *) return 1 ;; esac; }

# 安全+性能：通用「字符集 + 长度」校验，等价 echo X | grep -qE '^[SET]{MIN,MAX}$'（0 fork）。
# $1=值 $2=字符集（case 括号内类，如 'a-zA-Z0-9_-'，'-' 须置末尾）$3=min $4=max。
# 关键：case 对「整串」匹配 —— 与 echo|grep 逐行匹配不同，值内嵌 \n（%0A 注入）
# 时 grep 只要某一行合法即放行、整值（含换行）继续流向 sed/awk/curl 造成注入；
# case 的 *[!SET]* 会因换行不在字符集而整串拒绝，天然堵住换行注入。
_charset_len() {
    case "$1" in *[!$2]*) return 1 ;; esac
    _csl=${#1}
    [ "$_csl" -ge "$3" ] && [ "$_csl" -le "$4" ]
}

# WireGuard/base64(32B) 密钥校验：精确匹配 wireguard-tools key_from_base64。
# 32 字节编码恒为 43 字符 + 1 个尾 '='，且第 43 字符低 2 bit 为 0（只能取规范 16 字符之一）。
_is_b64key() {
    case "$1" in
        *=) ;;                                    # 必须有恰一个尾 '='
        *) return 1 ;;
    esac
    _bk=${1%=}
    [ "${#_bk}" -eq 43 ] || return 1              # 去尾 '=' 后恰 43 字符（总长 44）
    case "$_bk" in *[!A-Za-z0-9+/]*) return 1 ;; esac
    # 第 43 字符（去 '=' 后末字符）低 2 bit 必为 0，否则 wg 判「不是正确格式」
    case "${_bk#"${_bk%?}"}" in
        [AEIMQUYcgkosw048]) ;;
        *) return 1 ;;
    esac
    return 0
}

# 严格 IPv4 校验（纯内建 0 fork）：4 段十进制、每段 0-255、禁前导零（防 inet_pton 拒绝或 ash 八进制解析）
_is_ip4() {
    _ipv=$1 _ipn=0
    case "$_ipv" in ''|*[!0-9.]*) return 1 ;; esac
    while :; do
        _ipo=${_ipv%%.*}
        case "$_ipo" in
            0|[1-9]|[1-9][0-9]|1[0-9][0-9]|2[0-4][0-9]|25[0-5]) ;;
            *) return 1 ;;
        esac
        _ipn=$((_ipn + 1))
        [ "$_ipv" = "$_ipo" ] && break
        _ipv=${_ipv#*.}
    done
    [ "$_ipn" -eq 4 ]
}

# 安全：Telegram bot token 校验，等价 grep -qE '^[0-9]+:[A-Za-z0-9_-]+$'。
# token/chat_id 后续拼进 api.telegram.org 的 curl URL，换行会造成 CRLF 注入 → 必须整串校验。
_is_tgtoken() {
    case "$1" in *:*) ;; *) return 1 ;; esac
    _ttl=${1%%:*}; _ttr=${1#*:}
    _is_num "$_ttl" || return 1
    [ -n "$_ttr" ] || return 1
    case "$_ttr" in *[!A-Za-z0-9_-]*) return 1 ;; esac
    return 0
}

# cron 字段前导零归一化（在 _cron_field 校验通过后调用）：
# busybox crond 按十进制读数字，归一化保证存储/防重/删除三方形态一致（结果放 _CZN，0 fork）。
_cron_zn() {
    _CZN=""; _cznr="$1,"
    while [ -n "$_cznr" ]; do
        _czne=${_cznr%%,*}; _cznr=${_cznr#*,}
        _czns=""
        case "$_czne" in */*) _czns=${_czne#*/}; _czne=${_czne%%/*} ;; esac
        case "$_czne" in
            '*') ;;
            *-*)
                _czna=${_czne%%-*}; _cznb=${_czne#*-}
                _psn_ztrim "$_czna"; _czna=$_PZ
                _psn_ztrim "$_cznb"; _cznb=$_PZ
                _czne="$_czna-$_cznb"
                ;;
            *) _psn_ztrim "$_czne"; _czne=$_PZ ;;
        esac
        if [ -n "$_czns" ]; then _psn_ztrim "$_czns"; _czne="$_czne/$_PZ"; fi
        _CZN="${_CZN:+$_CZN,}$_czne"
    done
}

# 安全：ShellCrash 配置文件名校验，等价 grep -qE '^[A-Za-z0-9_-]{1,64}\.(json|yaml|yml)$'。
_is_cfgfile() {
    case "$1" in
        *.json) _cff=${1%.json} ;;
        *.yaml) _cff=${1%.yaml} ;;
        *.yml)  _cff=${1%.yml} ;;
        *) return 1 ;;
    esac
    [ -n "$_cff" ] || return 1
    _cfl=${#_cff}
    [ "$_cfl" -ge 1 ] && [ "$_cfl" -le 64 ] || return 1
    case "$_cff" in *[!A-Za-z0-9_-]*) return 1 ;; esac
    return 0
}

# 追加前补尾换行：目标文件非空且末字节非 \n 时先补换行，防止新行拼入旧末行。
_nl_guard() {
    [ -s "$1" ] && [ -n "$(tail -c 1 "$1" 2>/dev/null)" ] && echo >> "$1"
    return 0
}

# 带守卫的 uci commit：快照 -> 记提交前键行数 -> commit -> show 解析与键行数双校验。
# 返回非 0 表示未完整落盘，调用方回滚 _ucundo；成功路径由调用方清理 $_UCSNAP_T。
_uccommit() {
    _ucsnap "$1"
    _UCC_PRE=$(uci -q show "$1" 2>/dev/null | grep -c "^$1\.")
    uci commit "$1" 2>/dev/null
    _UCC_POST=$(uci -q show "$1" 2>/dev/null) || return 1
    [ "$(printf '%s\n' "$_UCC_POST" | grep -c "^$1\.")" = "$_UCC_PRE" ]
}

# 安全：clash group/node 名清洗校验 — 防 curl URL / CRLF 注入。
# 节点名可含中文 / 空格 / -_ . @ [] 等，但绝不能含控制字符或 " ' \ < >
# 注意：不能用 grep -E '[\r\n]' —— BusyBox/POSIX grep 把方括号里的 \r\n 当字面 r/n，
#   既误拒含 r/n 的正常名字（几乎所有英文节点名），又漏过真正的 CRLF。
# 改用 tr 删危险字节后比长度：长度变了 = 含危险字符。多字节中文不受影响（只删目标 ASCII 字节）。
_node_clean() {
    _nc=$(printf '%s' "$1" | tr -d '\001-\037\177"'"'"'\\<>')
    [ "${#_nc}" = "${#1}" ]
}

# URL-encode（用于 path 拼 — clash group/node 名常含中文/空格）
# 用 awk + percent-encode 表，纯字符串操作，0 fork
_url_enc() {
    printf '%s' "$1" | awk '
        BEGIN { for (i=0;i<256;i++) h[sprintf("%c",i)] = sprintf("%%%02X",i) }
        {
            s = $0; r = ""; n = length(s)
            for (i = 1; i <= n; i++) {
                c = substr(s, i, 1)
                if (c ~ /[A-Za-z0-9_.~-]/) r = r c
                else r = r h[c]
            }
            print r
        }
    '
}

# ---------- ShellCrash 订阅刷新（cron CLI 子系统）----------
# 置于快速分发 exit 之后，仅由下方 cron CLI 分支调用。控制器连接走 _crash_capi
# 携带 external-controller secret，控制器端对齐由 /data/usr/bin/shellcrash-align.sh 完成。
# 面板侧订阅更新入口（crash_sub_update / crash_run_task 105）仍走 task.sh 105，
# 此子系统供 cron 通过 `api.sh --shellcrash-provider-refresh` 直接触发刷新。

# 刷新运行中 Mihomo 的 HTTP 提供商。日志只写来源名和结果，避免暴露订阅链接。
_crash_refresh_providers() {
    local port base names name encoded reply code ok fail reason body
    port=$(_crash_db_port)
    printf '[%s] 开始刷新运行中的代理订阅\n' "$(date '+%F %T')"
    [ "$port" != 0 ] || { echo "控制器端口配置无效"; return 1; }
    /data/usr/bin/shellcrash-align.sh "$port" || return 1
    base="http://127.0.0.1:$port/providers/proxies"
    body=$(mktemp /tmp/_crash_provider_list.XXXXXX) ||
        { echo "无法创建临时文件"; return 1; }
    # 通过 _crash_capi 携带 external-controller secret，按 http_code 判读结果
    code=$(_crash_capi 8 -o "$body" -w '%{http_code}' "$base") || code=000
    case "$code" in
        200) ;;
        000) rm -f "$body"; echo "读取 Mihomo 提供商失败，请确认 ShellCrash 正在运行"; return 1 ;;
        401) rm -f "$body"; echo "Clash API 鉴权失败 — cfg 的 secret 与运行中核心不一致？重启内核后重试"; return 1 ;;
        *)   rm -f "$body"; echo "读取 Mihomo 提供商失败（HTTP $code）"; return 1 ;;
    esac
    if command -v jsonfilter >/dev/null 2>&1; then
        names=$(jsonfilter -e '@.providers[@.vehicleType="HTTP"].name' < "$body" 2>/dev/null)
    elif command -v jq >/dev/null 2>&1; then
        names=$(jq -r '.providers[] | select(.vehicleType == "HTTP") | .name' < "$body" 2>/dev/null)
    else
        rm -f "$body"
        echo "缺少读取提供商列表所需的 jsonfilter 或 jq"
        return 1
    fi
    rm -f "$body"
    [ -n "$names" ] || { echo "没有需要下载的在线订阅"; return 0; }
    reply=$(mktemp /tmp/_crash_provider_reply.XXXXXX) ||
        { echo "无法创建临时文件"; return 1; }
    ok=0
    fail=0
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        if ! _node_clean "$name"; then
            echo "跳过含非法字符的提供商名称"
            fail=$((fail + 1))
            continue
        fi
        encoded=$(_url_enc "$name")
        : > "$reply"
        code=$(_crash_capi 25 -o "$reply" -w '%{http_code}' -X PUT "$base/$encoded") || code=000
        case "$code" in
            200|204) printf '%s：已刷新\n' "$name"; ok=$((ok + 1)); continue ;;
            000) reason="控制器请求失败或超时" ;;
            401) reason="Clash API 鉴权失败" ;;
            *) reason="Mihomo HTTP $code"
               if grep -qiE '403|Forbidden' "$reply"; then
                   reason="$reason，上游拒绝订阅请求"
               fi ;;
        esac
        printf '%s：失败（%s）\n' "$name" "$reason"
        fail=$((fail + 1))
    done <<EOF
$names
EOF
    rm -f "$reply"
    printf '刷新完成：%s 成功，%s 失败。\n' "$ok" "$fail"
    [ "$fail" -eq 0 ]
}

# 任务 105 单飞锁：与面板 crash_sub_update / crash_run_task 105 共用同一锁文件，
# 保证 cron 的 api.sh 刷新与面板的 task.sh 刷新永不并发互踩订阅配置。
_crash_lock_provider_refresh() {
    exec 9>>/tmp/_crash_task_105.lock 2>/dev/null
    flock -n 9 || return 1
    printf '%s\n' "$$" >&9
}

# 任务 105 的 cron CLI 执行块。走到这里说明 _CRASH_REFRESH_CLI 已在鉴权前置位
# （仅本机 cron 以 `api.sh --shellcrash-provider-refresh` 触发时为 1，HTTP 不可伪造）。
# 热路径已在快速分发 exit，不会解析/执行本块；普通 CGI 请求 _CRASH_REFRESH_CLI=0 跳过。
if [ "${_CRASH_REFRESH_CLI:-0}" = 1 ]; then
    _crash_lock_provider_refresh || exit 0
    _crash_refresh_providers > /tmp/_crash_update.log 2>&1
    exit $?
fi

# 写入 /data 持久启动器。小米 snapshot 重启后可能清掉 /etc/init.d，
# 所以自恢复入口必须放在 /data，并通过 firewall include / cron / auto_start 触发。
write_wan2admin_persist_script() {
    mkdir -p /data
    TMP_PERSIST=/tmp/wan2admin_init.sh.$$
    # 守卫 cat 退出码防 /tmp 满导致空壳替换；保持行尾以 <<'WAN2ADMINEOF' 结尾供 deploy.sh 提取
    if ! cat > "$TMP_PERSIST" 2>/dev/null <<'WAN2ADMINEOF'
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
    pkill -f "uhttpd.*(0\.0\.0\.0:7777|127\.0\.0\.1:17777)" 2>/dev/null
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
    _rc_enabled=0
    for _s in /etc/rc.d/S*wan2admin; do
        [ -e "$_s" ] || [ -L "$_s" ] && { _rc_enabled=1; break; }
    done
    [ "$_rc_enabled" = 1 ] || "$INIT" enable >/dev/null 2>&1 || true
}

safe_append_line() {
    _SAF="$1"
    _SAL="$2"
    _SAC="$3"
    _SZ=""
    [ -f "$_SAF" ] && {
        _SZ=$(wc -c < "$_SAF" 2>/dev/null)
        case "$_SZ" in ""|*[!0-9]*) _SZ="?" ;; esac
    }
    [ -s "$_SAF" ] && [ -n "$(tail -c 1 "$_SAF" 2>/dev/null)" ] && echo >> "$_SAF"
    if printf '%s\n' "$_SAL" >> "$_SAF"; then
        return 0
    fi
    case "$_SZ" in
        "") rm -f "$_SAF" 2>/dev/null ;;
        *[!0-9]*) ;;
        *) dd if=/dev/null of="$_SAF" bs=1 seek="$_SZ" 2>/dev/null ;;
    esac
    log "$_SAC: append failed (disk full?), rolled back"
    return 1
}

ensure_cron() {
    mkdir -p /etc/crontabs
    if ! grep -q "wan2admin-cron" /etc/crontabs/root 2>/dev/null; then
        if safe_append_line /etc/crontabs/root "* * * * * $CRON_SCRIPT >/dev/null 2>&1" "ensure_cron"; then
            /etc/init.d/cron restart >/dev/null 2>&1 || true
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
    : > "$_FWS" 2>/dev/null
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
        safe_append_line /data/auto_start.sh "/data/wan2admin_init.sh check >/dev/null 2>&1 & # wan2admin" "ensure_auto_start" || true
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
    install|start|check|"")
        if [ "$1" != "install" ] && [ -f /data/usr/wan2admin_persist.off ]; then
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
WAN2ADMINEOF
    then
        rm -f "$TMP_PERSIST"
        return 1
    fi
    if [ ! -f /data/wan2admin_init.sh ] || ! cmp -s "$TMP_PERSIST" /data/wan2admin_init.sh 2>/dev/null; then
        # 同目录 tmp+mv 原子替换，校验逐字节完整并在 mv 前设可执行位
        cp "$TMP_PERSIST" "/data/wan2admin_init.sh.tmp.$$" 2>/dev/null && \
            cmp -s "$TMP_PERSIST" "/data/wan2admin_init.sh.tmp.$$" 2>/dev/null && \
            chmod +x "/data/wan2admin_init.sh.tmp.$$" && \
            mv "/data/wan2admin_init.sh.tmp.$$" /data/wan2admin_init.sh || {
            rm -f "/data/wan2admin_init.sh.tmp.$$" "$TMP_PERSIST"
            return 1
        }
    fi
    rm -f "$TMP_PERSIST"
    [ -x /data/wan2admin_init.sh ] || chmod +x /data/wan2admin_init.sh
}

apply_wan2_shellcrash_bypass() {
    ipset create wan2_homepods hash:mac 2>/dev/null
    ipset create wan2_baidu hash:ip family inet 2>/dev/null
    iptables -t nat -C shellcrash -m set --match-set wan2_homepods src -j RETURN 2>/dev/null || \
      iptables -t nat -I shellcrash -m set --match-set wan2_homepods src -j RETURN 2>/dev/null
    iptables -t nat -C shellcrash -m set --match-set wan2_baidu dst -j RETURN 2>/dev/null || \
      iptables -t nat -I shellcrash -m set --match-set wan2_baidu dst -j RETURN 2>/dev/null
    iptables -t nat -C shellcrash_dns -m set --match-set wan2_homepods src -j RETURN 2>/dev/null || \
      iptables -t nat -I shellcrash_dns -m set --match-set wan2_homepods src -j RETURN 2>/dev/null
}

# 写端点变更后清除对应 SWR 缓存，使下次读取同步现算
swr_invalidate() { rm -f "$CACHE_DIR/$1" 2>/dev/null; }

# 将 /etc/dnsmasq.d/wan2_baidu.conf 镜像回 /data 持久副本（调用方须持 fwuser_lock）
_baidu_persist_sync() {
    [ -f /etc/dnsmasq.d/wan2_baidu.conf ] || return 0
    _sync_mirror /etc/dnsmasq.d/wan2_baidu.conf /data/usr/wan2admin_baidu.conf
}

# 已知设备清单写锁
kdf_lock() {
    exec 5>>/tmp/wan2admin_kdf.lock 2>/dev/null
    flock -w 5 5 2>/dev/null || err "设备清单正被其他操作修改，请稍后重试"
}

# WG IP 占用检查（调用方须持 wg_lock；$1=裸 IPv4，无 CIDR）
_wg_ip_taken() {
    awk -v ip="$1" '
        /^(AllowedIPs|Address)[ \t]*=/ {
            line = $0; sub(/^[^=]*=[ \t]*/, "", line)
            n = split(line, arr, ",")
            for (i = 1; i <= n; i++) {
                a = arr[i]; gsub(/[ \t]/, "", a); sub(/\/.*$/, "", a)
                if (a == ip) { found = 1; exit }
            }
        }
        END { exit !found }
    ' /data/other/wg/wg0.conf 2>/dev/null
}

# 简单 TTL 文件缓存（tmp+mv 原子替换）
cached() {
    local file="$CACHE_DIR/$1" ttl="$2"; shift 2
    if [ -f "$file" ]; then
        local age=$((_NOW - $(date -r "$file" +%s 2>/dev/null || echo 0)))
        [ "$age" -lt "$ttl" ] && cat "$file" && return
    fi
    "$@" > "${file}.tmp.$$" 2>/dev/null
    mv "${file}.tmp.$$" "$file" 2>/dev/null || rm -f "${file}.tmp.$$" 2>/dev/null
    cat "$file" 2>/dev/null
}

wan_status_raw_into() {
    _WS_UP=0; _WS_IP=""; _WS_MTU=""; _WS_UPT=0; _WS_DEV=""; _WS_CFG=0
    _wan_configured "$1" && _WS_CFG=1 || _WS_CFG=0
    _wan_l3_dev_into "$1" || true
    _WS_DEV="$_WDEV"
    if [ -n "$_WS_DEV" ] && [ -d "/sys/class/net/$_WS_DEV" ]; then
        _WS_IP=$(ip -4 addr show dev "$_WS_DEV" 2>/dev/null | awk '/inet /{sub(/\/.*/, "", $2); print $2; exit}')
        if [ -z "$_WS_IP" ]; then
            _WS_IP=$(ifconfig "$_WS_DEV" 2>/dev/null | awk '/inet addr:/{sub(/.*inet addr:/, ""); sub(/ .*/, ""); print; exit}')
        fi
        read -r _WS_MTU < "/sys/class/net/$_WS_DEV/mtu" 2>/dev/null || _WS_MTU=""
        if [ "${_WUPTIME:-0}" -gt 0 ] 2>/dev/null; then
            _WS_UPT=$_WUPTIME
        elif [ -f "/sys/class/net/$_WS_DEV/uptime" ]; then
            read -r _WS_UPT < "/sys/class/net/$_WS_DEV/uptime" 2>/dev/null || _WS_UPT=0
        else
            local _age=$(stat -c %Y "/sys/class/net/$_WS_DEV" 2>/dev/null)
            [ -n "$_age" ] && [ "$_age" -gt 0 ] && _WS_UPT=$((_NOW - _age))
        fi
        if [ -n "$_WS_IP" ]; then
            _WS_UP=1
            return
        fi
    fi
    _WS_UP=0; _WS_MTU=""; _WS_UPT=0
}

wan_status_raw() {
    wan_status_raw_into "$1"
    printf '%s|%s|%s|%s\n' "$_WS_UP" "$_WS_IP" "$_WS_MTU" "$_WS_UPT"
}

fmt_uptime() {
    local s=$1
    [ "$s" -lt 60 ] && echo "${s}s" && return
    local d=$((s / 86400))
    local h=$(((s % 86400) / 3600))
    local m=$(((s % 3600) / 60))
    if [ $d -gt 0 ]; then echo "${d}d ${h}h"
    elif [ $h -gt 0 ]; then echo "${h}h ${m}m"
    else echo "${m}m"
    fi
}

# 已知设备清单路径初始化（位于 uhttpd docroot 之外；首次访问按需迁移遗留位置）
_kdf_init() {
    KNOWN_DEVICES_FILE=/data/usr/wan2admin_known_devices
    if [ ! -f "$KNOWN_DEVICES_FILE" ] && [ -f /data/usr/www/.known_devices ]; then
        mv /data/usr/www/.known_devices "$KNOWN_DEVICES_FILE" 2>/dev/null
    fi
}

# 后台单飞锁 + 日志预创建（fd 9；后台子壳需 exec 9>&- 或 9>&- 防锁句柄泄漏）
# $1=lock_file $2=busy_msg $3=log_file $4=log_err_msg
_bg_task_lock() {
    exec 9>>"$1" 2>/dev/null
    flock -n 9 || err "$2"
    echo "$$" >&9 2>/dev/null
    touch "$3" 2>/dev/null
    [ -f "$3" ] || err "$4"
}

# 查询后台任务锁运行态与日志尾部: {"log":"...","running":bool}
# $1=lock_file $2=log_file $3=tail_lines $4=empty_msg
_serve_task_log() {
    local _run=false _log
    if [ -f "$1" ]; then
        ( exec 9>>"$1" 2>/dev/null; flock -n 9 ) || _run=true
    fi
    if [ -f "$2" ]; then
        _log=$(tail -n "$3" "$2" 2>/dev/null | jesc)
    else
        _log="$4"
    fi
    out_json
    printf '{"log":"%s","running":%s}' "$_log" "$_run"
}

# 读取 ShellCrash.cfg 并脱敏敏感字段（密码/secret/authentication/push_*/token 参数）后 jesc 输出
_crash_cfg_redacted() {
    sed -E -e "s/^([[:space:]]*mi_autoSSH_pwd=).*/\1[REDACTED]/" \
           -e "s/^([[:space:]]*secret=).*/\1[REDACTED]/" \
           -e "s/^([[:space:]]*authentication=).*/\1[REDACTED]/" \
           -e "s/^([[:space:]]*push_[A-Za-z0-9_]*=).*/\1[REDACTED]/" \
           -e "s|(token=)[^&'\"\\\\ ]+|\1[REDACTED]|g" \
           "$1" 2>/dev/null | jesc
}

# 确保 /etc/config/wan2admin 存在（0600，uci 不会自建缺失配置文件）
_ensure_wan2admin_cfg() {
    [ -f /etc/config/wan2admin ] || { true > /etc/config/wan2admin; chmod 600 /etc/config/wan2admin; } 2>/dev/null
    [ -f /etc/config/wan2admin ] || err "无法创建 /etc/config/wan2admin（磁盘满或 /etc 只读？）"
}

# 单次 awk 从 wg0.conf 读取服务端 PrivateKey（SVR_PRIV）与 ListenPort（LISTEN）
_wg_read_svr_cfg() {
    local _wgl
    _wgl=$(awk '
        { sub(/\r$/, ""); low = tolower($0) }
        low ~ /privatekey/ && p == "" { p = $NF }
        low ~ /listenport/ && l == "" { l = $NF }
        END { printf "%s|%s", p, l }
    ' /data/other/wg/wg0.conf 2>/dev/null)
    SVR_PRIV=${_wgl%%|*}
    LISTEN=${_wgl#*|}
    case "$LISTEN" in *[!0-9]*) LISTEN="" ;; esac
}

# ---------- Action 分发 ----------
# 按模块分段切开顶层 case：命中当前段直接 exit，后续段不参与解析。
_SEG_HIT=1
case "$ACTION" in

# ============ 基础 ============
login)
    P_into password; PW=$_PV
    if [ -z "$PW" ]; then
        out_json
        printf '{"ok":false,"error":"请输入密码"}'
        exit 0
    fi

    # 限速：每个客户端 IP 每分钟最多 5 次 + 全局每分钟最多 30 次（flock 串行化）
    CLIENT_IP="${REMOTE_ADDR:-unknown}"
    CLIENT_IP_SAFE=$(printf '%s' "$CLIENT_IP" | tr -cd '0-9A-Za-z' | cut -c1-40)
    [ -z "$CLIENT_IP_SAFE" ] && CLIENT_IP_SAFE="unknown"
    LIMIT_DIR=/tmp/wan2admin_ratelimit
    mkdir -p "$LIMIT_DIR"
    LIMIT_F="$LIMIT_DIR/login_${CLIENT_IP_SAFE}"
    GLOBAL_F="$LIMIT_DIR/login_global"
    NOW=$_NOW
    exec 4>>/tmp/wan2admin_login.lock 2>/dev/null
    if ! flock -w 5 4 2>/dev/null; then
        out_json
        printf '{"ok":false,"error":"登录尝试过多，请稍后再试（1 分钟限 5 次）"}'
        exit 0
    fi
    [ -f "$LIMIT_F" ] && awk -v cutoff=$((NOW - 60)) '$1 > cutoff' "$LIMIT_F" > "${LIMIT_F}.tmp.$$" 2>/dev/null && mv "${LIMIT_F}.tmp.$$" "$LIMIT_F"
    [ -f "$GLOBAL_F" ] && awk -v cutoff=$((NOW - 60)) '$1 > cutoff' "$GLOBAL_F" > "${GLOBAL_F}.tmp.$$" 2>/dev/null && mv "${GLOBAL_F}.tmp.$$" "$GLOBAL_F"
    set -- $(wc -l 2>/dev/null < "$LIMIT_F")
    COUNT=${1:-0}
    set -- $(wc -l 2>/dev/null < "$GLOBAL_F")
    GLOBAL_COUNT=${1:-0}
    _is_num "$COUNT" || COUNT=0
    _is_num "$GLOBAL_COUNT" || GLOBAL_COUNT=0
    if [ "$COUNT" -ge 5 ]; then
        flock -u 4 2>/dev/null
        sleep 3
        out_json
        printf '{"ok":false,"error":"登录尝试过多，请稍后再试（1 分钟限 5 次）"}'
        exit 0
    fi
    if [ "$GLOBAL_COUNT" -ge 30 ]; then
        flock -u 4 2>/dev/null
        sleep 10
        out_json
        printf '{"ok":false,"error":"全局登录尝试过多，10 秒后重试"}'
        exit 0
    fi
    echo "$NOW" >> "$LIMIT_F"
    echo "$NOW $CLIENT_IP_SAFE" >> "$GLOBAL_F"
    flock -u 4 2>/dev/null

    STORED=$(awk -F: '$1=="root"{print $2}' /etc/shadow)
    if [ -z "$STORED" ] || [ "${STORED#\$}" = "$STORED" ]; then
        out_json
        printf '{"ok":false,"error":"系统未启用密码登录"}'
        exit 0
    fi

    _ST=${STORED#\$}
    ALGO=${_ST%%\$*}
    _ST=${_ST#*\$}
    SALT=${_ST%%\$*}

    # 优先使用 -stdin 传入密码，避免命令行参数解析与 /proc cmdline 暴露
    TEST=$(printf '%s\n' "$PW" | openssl passwd -"$ALGO" -salt "$SALT" -stdin 2>/dev/null)
    [ -n "$TEST" ] || TEST=$(openssl passwd -"$ALGO" -salt "$SALT" "$PW" 2>/dev/null)
    if [ "$TEST" != "$STORED" ]; then
        sleep 1
        out_json
        printf '{"ok":false,"error":"密码错误"}'
        exit 0
    fi

    TOKEN=$(head -c 32 /dev/urandom | sha256sum | cut -c1-40)
    touch "$TOKEN_DIR/$TOKEN" 2>/dev/null
    [ -f "$TOKEN_DIR/$TOKEN" ] || err "登录失败：会话 token 写入失败（/tmp 满或只读？）— 请释放 /tmp 空间后重试"

    out_json
    printf '{"ok":true,"token":"%s"}' "$TOKEN"
    ;;

logout)
    rm -f "$TOKEN_DIR/$TOKEN" 2>/dev/null
    ok
    ;;

# ============ 仪表盘（5 秒缓存）============
dashboard)
    _dash_compute() {
        SUM=$(awk '
            FILENAME ~ /meminfo$/   { if($1=="MemTotal:")t=$2; else if($1=="MemAvailable:")a=$2; next }
            FILENAME ~ /loadavg$/   { la=$1; next }
            FILENAME ~ /uptime$/    { up=int($1); upd=int(up/86400); uph=int((up%86400)/3600); next }
            FILENAME ~ /cpuinfo$/ && /^processor/ { cores++; next }
            END {
                printf "%d %d %d %d %d %s %dd %dh", int(la*100/cores), cores, int((t-a)/1024), int(t/1024), int((t-a)*100/t), la, upd, uph
            }
        ' /proc/meminfo /proc/loadavg /proc/uptime /proc/cpuinfo)
        set -- $SUM
        CPU=$1; CORES=$2; MEM_USED=$3; MEM_TOTAL=$4; MEM_PCT=$5
        UPTIME="$7 $8"

        wan_status_raw_into wan
        W1_UP=$_WS_UP; W1_IP=$_WS_IP; W1_UPT=$_WS_UPT; W1_DEV=$_WS_DEV
        wan_status_raw_into wan_2
        W2_UP=$_WS_UP; W2_IP=$_WS_IP; W2_UPT=$_WS_UPT; W2_DEV=$_WS_DEV; W2_CFG=$_WS_CFG
        W1_UPTIME=$(fmt_uptime "${W1_UPT:-0}")
        W2_UPTIME=$(fmt_uptime "${W2_UPT:-0}")
        read -r CONN < /proc/sys/net/netfilter/nf_conntrack_count 2>/dev/null || CONN=0
        set -- $(wc -l 2>/dev/null < /tmp/dhcp.leases)
        DEV=${1:-0}

        SVC=$(ps w 2>/dev/null | awk '
            /mwan3track/ && !/awk/   { m=1 }
            /wireguard-go/ && !/awk/ { w=1 }
            /CrashCore/ && !/awk/    { c=1 }
            END { printf "%d %d %d", m+0, w+0, c+0 }
        ')
        set -- $SVC
        SM=$1; SW=$2; SC=$3
        dual_ddns_cron_on && SD_B=true || SD_B=false
        MW_INST=false; [ -f /etc/config/mwan3 ] && command -v mwan3 >/dev/null 2>&1 && MW_INST=true
        WG_INST=false; [ -x /data/other/wg/wireguard-go ] && [ -f /data/other/wg/wg0.conf ] && WG_INST=true
        DD_INST=false; [ -x /data/usr/optimize/dual-ddns.sh ] && DD_INST=true
        _crash_dir_into
        SC_INST=false; [ -n "$_CDIR" ] && [ -x "$_CDIR/start.sh" ] && SC_INST=true
        MIHUB_RUNC=false
        if [ -x /data/docker/runc ] && [ -d /tmp/runc_state/miot_central ]; then
            /data/docker/runc --root /tmp/runc_state state miot_central 2>/dev/null | grep -q '"running"' && MIHUB_RUNC=true
        fi
        [ "$W1_UP" = 1 ] && W1_B=true || W1_B=false
        [ "$W2_UP" = 1 ] && W2_B=true || W2_B=false
        [ "$W2_CFG" = 1 ] && W2_CFG_B=true || W2_CFG_B=false
        [ "$SM" = 1 ] && SM_B=true || SM_B=false
        [ "$SW" = 1 ] && SW_B=true || SW_B=false
        [ "$SC" = 1 ] && SC_B=true || SC_B=false

        MWAN3_STATUS=""
        [ "$MW_INST" = true ] && MWAN3_STATUS=$(cached mwan3_status_dash 15 mwan3 status | jesc_n 30)

        printf '{"wan":{"up":%s,"ip":"%s","uptime":"%s","iface":"%s","configured":true},"wan2":{"up":%s,"ip":"%s","uptime":"%s","iface":"%s","configured":%s},"sys":{"cpu":%d,"cores":%d,"mem_used":%d,"mem_total":%d,"mem_pct":%d,"conntrack":%d,"devices":%d,"uptime":"%s"},"svc":{"mwan3":%s,"mwan3_installed":%s,"wg":%s,"wg_installed":%s,"ddns":%s,"ddns_installed":%s,"crash":%s,"crash_installed":%s,"mihub_runc":%s},"mwan3_status":"%s"}' \
            "$W1_B" "$W1_IP" "$W1_UPTIME" "$W1_DEV" \
            "$W2_B" "$W2_IP" "$W2_UPTIME" "$W2_DEV" "$W2_CFG_B" \
            "$CPU" "$CORES" "$MEM_USED" "$MEM_TOTAL" "$MEM_PCT" \
            "$CONN" "$DEV" "$UPTIME" \
            "$SM_B" "$MW_INST" "$SW_B" "$WG_INST" "$SD_B" "$DD_INST" "$SC_B" "$SC_INST" "$MIHUB_RUNC" \
            "$MWAN3_STATUS"
    }
    swr_serve dashboard.json 5 _dash_compute "dashboard"
    ;;

*) _SEG_HIT=0 ;;
esac; _SEG_RC=$?; [ "$_SEG_HIT" = 1 ] && exit "$_SEG_RC"
_SEG_HIT=1
case "$ACTION" in

# ============ mwan3 ============
mwan3_get)
    out_json
    _MW_INST=false
    [ -f /etc/config/mwan3 ] && command -v mwan3 >/dev/null 2>&1 && _MW_INST=true
    [ "$_MW_INST" = true ] && apply_wan2_shellcrash_bypass

    # 单次 ipset + awk 完成已绑 MAC 列表与 dhcp.leases 关联
    _LEASES=/tmp/dhcp.leases; [ -r "$_LEASES" ] || _LEASES=/dev/null
    MACS_JSON=$(
        ipset list wan2_homepods 2>/dev/null | awk '/^[0-9A-Fa-f]/{print tolower($1)}' | \
        awk -v lf="$_LEASES" '
            FILENAME == lf {
                mac_lower = tolower($2)
                ips[mac_lower] = $3
                hosts[mac_lower] = ($4 == "*" ? "" : $4)
                next
            }
            {
                mac = $1
                ip = ips[mac]
                host = hosts[mac]
                gsub(/[^0-9.]/, "", ip)
                gsub(/[^a-zA-Z0-9._-]/, "", host)
                if (length(ip) > 15) ip = substr(ip, 1, 15)
                if (length(host) > 63) host = substr(host, 1, 63)
                if (n++ > 0) printf ","
                printf "{\"mac\":\"%s\",\"ip\":\"%s\",\"hostname\":\"%s\"}", mac, ip, host
            }
        ' "$_LEASES" - 2>/dev/null
    )

    DOMS_JSON=""
    if [ -f /etc/dnsmasq.d/wan2_baidu.conf ]; then
        BAIDU_COUNT=$(ipset list wan2_baidu 2>/dev/null | grep -c '^[0-9]\{1,3\}\.')
        DOMS_JSON=$(awk -F/ -v cnt="$BAIDU_COUNT" '
            /ipset=\// {
                d = $2
                if (d == "" || d ~ /[^a-zA-Z0-9.-]/) next
                printf "%s{\"domain\":\"%s\",\"ip_count\":%d}", (n++ ? "," : ""), d, cnt
            }' /etc/dnsmasq.d/wan2_baidu.conf 2>/dev/null)
    fi

    _BP_OUT=$(iptables -t nat -L shellcrash -n 2>/dev/null)
    case "$_BP_OUT" in *wan2_homepods*) BP_HP=true ;; *) BP_HP=false ;; esac
    BP_BD=false
    [ -n "$DOMS_JSON" ] && case "$_BP_OUT" in *wan2_baidu*) BP_BD=true ;; esac

    POL=$(uci -q get mwan3.default_rule.use_policy)
    case "$POL" in *[!a-zA-Z0-9_-]*) POL='?' ;; esac
    STICKY=$(uci -q get mwan3.default_rule.sticky)
    TIMEOUT=$(uci -q get mwan3.default_rule.timeout)
    case "$TIMEOUT" in ''|*[!0-9]*|0?*) TIMEOUT=0 ;; esac
    [ "$STICKY" = "1" ] && STICKY=true || STICKY=false

    printf '{"installed":%s,"mac_devices":[%s],"domains":[%s],"bypass":{"homepod":%s,"baidu":%s},"default_policy":"%s","sticky":%s,"sticky_timeout":%d,"p2p_ports":"30000-30009 TCP+UDP"}' \
        "$_MW_INST" "$MACS_JSON" "$DOMS_JSON" "$BP_HP" "$BP_BD" "${POL:-未设}" "$STICKY" "${TIMEOUT:-0}"
    ;;

mwan3_add_mac)
    MAC=$(P mac | tr 'a-f' 'A-F')
    P_into save; SAVE=$_PV
    _is_mac "$MAC" || err "MAC 格式错（需 XX:XX:XX:XX:XX:XX）"
    ipset create wan2_homepods hash:mac 2>/dev/null
    ipset add wan2_homepods "$MAC" 2>/dev/null
    apply_wan2_shellcrash_bypass
    [ "$SAVE" = "1" ] && {
        fwuser_lock
        ensure_wan2_firewall_user_block || \
            err "firewall.user 分流块写入失败（磁盘满？）— 文件未动，运行时绑定已生效但重启会丢"
        if ! grep -q "^ipset add wan2_homepods $MAC\\( 2>/dev/null\\)\\{0,1\\}$" /etc/firewall.user 2>/dev/null; then
            grep -q "^# ===MWAN3_MACS===" /etc/firewall.user 2>/dev/null || \
                err "持久化失败：/etc/firewall.user 分流块缺 # ===MWAN3_MACS=== 锚点行，无法写入持久化绑定（运行时已生效，重启会丢）— 恢复锚点行或删除整个 MWAN3_WAN2 块后重试（会自动重建）"
            awk -v m="$MAC" '{ print; if (index($0, "# ===MWAN3_MACS===") == 1) print "ipset add wan2_homepods " m " 2>/dev/null" }
                END { print "#WAN2ADMIN_TMP_EOF" }' \
                /etc/firewall.user > "/etc/firewall.user.tmp.$$" 2>/dev/null || {
                rm -f "/etc/firewall.user.tmp.$$" 2>/dev/null
                err "持久化重写失败（读写异常）— 运行时绑定已生效但重启会丢，firewall.user 未动"
            }
            _tmp_commit "/etc/firewall.user.tmp.$$" /etc/firewall.user +x
            case $? in
                0|2) ;;
                1) err "持久化写入不完整（磁盘满？）— 运行时绑定已生效但重启会丢，firewall.user 未动" ;;
                *) err "持久化落盘失败 — 运行时绑定已生效但重启会丢，firewall.user 未动" ;;
            esac
        fi
        _fwuser_persist_sync
    }
    out_json
    printf '{"ok":true,"saved":%s}' "$([ "$SAVE" = "1" ] && echo true || echo false)"
    ;;

mwan3_del_mac)
    MAC=$(P mac | tr 'a-f' 'A-F')
    _is_mac "$MAC" || err "MAC 格式错"
    ipset del wan2_homepods "$MAC" 2>/dev/null
    fwuser_lock
    if grep -q "^ipset add wan2_homepods $MAC\\( 2>/dev/null\\)\\{0,1\\}$" /etc/firewall.user 2>/dev/null; then
        awk -v a="ipset add wan2_homepods $MAC" -v b="ipset add wan2_homepods $MAC 2>/dev/null" \
            '$0 == a || $0 == b { next } { print } END { print "#WAN2ADMIN_TMP_EOF" }' \
            /etc/firewall.user > "/etc/firewall.user.tmp.$$" 2>/dev/null || {
            rm -f "/etc/firewall.user.tmp.$$" 2>/dev/null
            err "持久化重写失败（读写异常）— firewall.user 未动，重启后绑定会复活（运行时已解绑）"
        }
        _tmp_commit "/etc/firewall.user.tmp.$$" /etc/firewall.user +x
        case $? in
            0|2) ;;
            1) err "持久化写入不完整（磁盘满？）— firewall.user 未动，重启后绑定会复活（运行时已解绑）" ;;
            *) err "持久化落盘失败 — firewall.user 未动，重启后绑定会复活（运行时已解绑）" ;;
        esac
    fi
    _fwuser_persist_sync
    ok
    ;;

mwan3_add_domain)
    P_into domain; DOM=$_PV
    P_into save;   SAVE=$_PV
    case "$DOM" in ''|*[!a-zA-Z0-9.-]*) err "域名格式错" ;; esac
    # 校验总长 <=253 与单标签 <=63（防 dnsmasq 解析中止）
    [ "${#DOM}" -le 253 ] || err "域名超长（>253 字符，DNS 协议上限，规则永不会匹配）"
    _dr="${DOM%.}."
    while [ -n "$_dr" ]; do
        _dl=${_dr%%.*}; _dr=${_dr#*.}
        [ "${#_dl}" -le 63 ] || err "域名单个标签超 63 字符（DNS 上限；dnsmasq 会拒绝启动 → 全网 DNS/DHCP 中断）"
    done
    # 统一折叠小写并剥除尾点，禁止纯点匹配全部域名
    DOM=$(printf '%s' "$DOM" | tr 'A-Z' 'a-z')
    while :; do case "$DOM" in ?*.) DOM=${DOM%.} ;; *) break ;; esac; done
    [ "$DOM" = "." ] && err "域名不能为纯点 — dnsmasq 把 ipset=/./ 当作匹配所有域名（全网都会被分流）"
    if [ "$SAVE" = "1" ]; then
        fwuser_lock
        ensure_wan2_firewall_user_block || \
            err "firewall.user 分流块写入失败（磁盘满？）— 配置未动，域名未添加"
        DOM_CHANGED=0
        grep -qiF "ipset=/$DOM/wan2_baidu" /etc/dnsmasq.d/wan2_baidu.conf 2>/dev/null || \
        grep -qiF "ipset=/$DOM./wan2_baidu" /etc/dnsmasq.d/wan2_baidu.conf 2>/dev/null || {
            _apw_snap /etc/dnsmasq.d/wan2_baidu.conf
            _nl_guard /etc/dnsmasq.d/wan2_baidu.conf
            echo "ipset=/$DOM/wan2_baidu" >> /etc/dnsmasq.d/wan2_baidu.conf || {
                _apw_undo
                err "分流规则写入失败（磁盘满？）— 配置未动，域名未添加"
            }
            DOM_CHANGED=1
        }
        _baidu_persist_sync
        _fwuser_persist_sync
        apply_wan2_shellcrash_bypass
        if [ "$DOM_CHANGED" = "1" ]; then
            /etc/init.d/dnsmasq restart >/dev/null 2>&1 &
        fi
    fi
    ok
    ;;

mwan3_del_domain)
    P_into domain; DOM=$_PV
    case "$DOM" in ''|*[!a-zA-Z0-9.-]*) err "域名格式错" ;; esac
    fwuser_lock
    DOMC=$DOM
    while :; do case "$DOMC" in ?*.) DOMC=${DOMC%.} ;; *) break ;; esac; done
    DOM_CHANGED=0
    if grep -qiF "ipset=/$DOMC/" /etc/dnsmasq.d/wan2_baidu.conf 2>/dev/null || \
       grep -qiF "ipset=/$DOMC./" /etc/dnsmasq.d/wan2_baidu.conf 2>/dev/null || \
       grep -qiF "ipset=/$DOM/" /etc/dnsmasq.d/wan2_baidu.conf 2>/dev/null; then
        awk -v d="$DOM" -v c="$DOMC" 'BEGIN{
                p1 = "ipset=/" tolower(c) "/"
                p2 = "ipset=/" tolower(c) "./"
                pr = "ipset=/" tolower(d) "/"
            }
            index(tolower($0), p1) == 0 && index(tolower($0), p2) == 0 && index(tolower($0), pr) == 0
            END { print "#WAN2ADMIN_TMP_EOF" }' \
            /etc/dnsmasq.d/wan2_baidu.conf > "/etc/dnsmasq.d/wan2_baidu.conf.tmp.$$" 2>/dev/null && \
            _tmp_commit "/etc/dnsmasq.d/wan2_baidu.conf.tmp.$$" /etc/dnsmasq.d/wan2_baidu.conf
        case $? in
            0|2) ;;
            *) rm -f "/etc/dnsmasq.d/wan2_baidu.conf.tmp.$$" 2>/dev/null
               err "dnsmasq 配置写入失败，域名未删除" ;;
        esac
        DOM_CHANGED=1
    fi
    _baidu_persist_sync
    if [ "$DOM_CHANGED" = "1" ]; then
        { /etc/init.d/dnsmasq restart; ipset flush wan2_baidu; } >/dev/null 2>&1 &
    fi
    ok
    ;;

mwan3_restart)
    OUT=$(mwan3 restart 2>&1)
    RC=$?
    out_json
    if [ "$RC" -eq 0 ]; then
        printf '{"ok":true,"output":"%s"}' "$(printf '%s' "$OUT" | jesc)"
    else
        printf '{"ok":false,"error":"mwan3 restart 失败（exit %d）：%s","output":"%s"}' \
            "$RC" "$(printf '%s\n' "$OUT" | tail -3 | jesc)" "$(printf '%s' "$OUT" | jesc)"
    fi
    ;;

# 列出带端口的自定义/系统 mwan3 分流规则
mwan3_get_ports)
    out_json
    PORTS=$(uci show mwan3 2>/dev/null | awk -F'[.=]' '
        {
            rule=$2; key=$3
            val=$0; sub(/^[^=]+=/, "", val); gsub(/'"'"'/, "", val)
            gsub(/\\/, "\\\\", val); gsub(/"/, "\\\"", val)
            gsub(/\t/, " ", val); gsub(/\r/, "", val)
            gsub(/[\001-\037]/, "?", val)
            if (key == "rule") { order[++n]=rule; isrule[rule]=1 }
            else if (key == "proto") proto[rule]=val
            else if (key == "src_port") srcp[rule]=val
            else if (key == "dest_port") dstp[rule]=val
            else if (key == "use_policy") policy[rule]=val
            else if (key == "enabled") enabled[rule]=val
        }
        END {
            first=1
            for (i=1; i<=n; i++) {
                r=order[i]
                if (srcp[r] == "" && dstp[r] == "") continue
                if (!first) printf ","
                first=0
                e=(enabled[r] == "0") ? "false" : "true"
                p=proto[r]; if (p == "") p="all"
                pol=policy[r]; if (pol == "") pol="-"
                protected=(r ~ /^(wg_|wg51821_|obfs844[45]_)/) ? "true" : "false"
                printf "{\"name\":\"%s\",\"proto\":\"%s\",\"src_port\":\"%s\",\"dest_port\":\"%s\",\"policy\":\"%s\",\"enabled\":%s,\"protected\":%s}", \
                    r, p, srcp[r], dstp[r], pol, e, protected
            }
        }
    ')
    printf '{"rules":[%s]}' "$PORTS"
    ;;

mwan3_add_port)
    NAME=$(P name | tr -cd 'a-zA-Z0-9_' | tr 'A-Z' 'a-z')
    P_into proto;     PROTO=$_PV
    P_into src_port;  SRCP=$_PV
    P_into dest_port; DSTP=$_PV
    P_into policy;    POLICY=$_PV
    P_into save;      SAVE=$_PV
    [ -z "$NAME" ] && err "规则名不能为空"
    case "$PROTO" in tcp|udp|all) ;; *) err "proto 须为 tcp/udp/all" ;; esac
    case "$POLICY" in wanb_only|wanb_wan|wan_only|wan_wanb|balanced) ;; *) err "policy 取值非法（wanb_only/wanb_wan/wan_only/wan_wanb/balanced）" ;; esac
    [ -z "$SRCP" ] && [ -z "$DSTP" ] && err "至少填一个端口字段"
    if [ -n "$SRCP" ]; then
        _ports_norm "$SRCP" || err "src_port 格式错（形如 80 / 30000:30009 / 80,443；端口 0-65535、范围左≤右、合计 ≤15 槽）"
        SRCP=$_PSN
    fi
    if [ -n "$DSTP" ]; then
        _ports_norm "$DSTP" || err "dest_port 格式错（形如 80 / 30000:30009 / 80,443；端口 0-65535、范围左≤右、合计 ≤15 槽）"
        DSTP=$_PSN
    fi

    NAME="${NAME}_to_wanb"
    case "$NAME" in wg_*|wg51821_*|obfs8444_*|obfs8445_*) err "规则名与系统保留前缀冲突（wg/obfs 开头不可用）" ;; esac
    # mwan3 规则名上限 15 字符
    [ ${#NAME} -gt 15 ] && err "规则名过长：${NAME} 共 ${#NAME} 字符，超过 mwan3 的 15 字符上限（前缀最多 7 字符）"
    if [ "$SAVE" = "1" ]; then
        if [ "$(uci -q get mwan3.$NAME)" = "rule" ] && \
           [ "$(uci -q get mwan3.$NAME.family)" = "ipv4" ] && \
           [ "$(uci -q get mwan3.$NAME.proto)" = "$PROTO" ] && \
           [ "$(uci -q get mwan3.$NAME.use_policy)" = "$POLICY" ] && \
           [ "$(uci -q get mwan3.$NAME.enabled)" = "1" ] && \
           { [ -z "$SRCP" ] || [ "$(uci -q get mwan3.$NAME.src_port)" = "$SRCP" ]; } && \
           { [ -z "$DSTP" ] || [ "$(uci -q get mwan3.$NAME.dest_port)" = "$DSTP" ]; }; then
            _IDX=$(uci show mwan3 2>/dev/null | awk -F'[.=]' -v r="$NAME" '
                /^mwan3\.[^.=]*=/ { if ($2=="default_rule") d=idx; else if ($2==r) m=idx; idx++ }
                END { print d " " m }')
            DEF_IDX=${_IDX% *}; MY_IDX=${_IDX#* }
            if ! { [ -n "$DEF_IDX" ] && [ -n "$MY_IDX" ] && [ "$MY_IDX" -gt "$DEF_IDX" ] 2>/dev/null; }; then
                out_json
                printf '{"ok":true,"saved":true}'
                exit 0
            fi
        fi
        uci set mwan3.${NAME}=rule
        uci set mwan3.${NAME}.family='ipv4'
        uci set mwan3.${NAME}.proto="$PROTO"
        [ -n "$SRCP" ] && uci set mwan3.${NAME}.src_port="$SRCP"
        [ -n "$DSTP" ] && uci set mwan3.${NAME}.dest_port="$DSTP"
        uci set mwan3.${NAME}.use_policy="$POLICY"
        uci set mwan3.${NAME}.enabled='1'
        # 新建规则需排在 default_rule 前面，避免被 0.0.0.0/0 兜底截断
        _IDX=$(uci show mwan3 2>/dev/null | awk -F'[.=]' -v r="$NAME" '
            /^mwan3\.[^.=]*=/ { if ($2=="default_rule") d=idx; else if ($2==r) m=idx; idx++ }
            END { print d " " m }')
        DEF_IDX=${_IDX% *}; MY_IDX=${_IDX#* }
        if [ -n "$DEF_IDX" ] && [ -n "$MY_IDX" ] && [ "$MY_IDX" -gt "$DEF_IDX" ] 2>/dev/null; then
            uci reorder mwan3.${NAME}="$DEF_IDX"
        fi
        if ! _uccommit mwan3 || [ "$(uci -q get mwan3.$NAME.use_policy 2>/dev/null)" != "$POLICY" ]; then
            _ucundo mwan3
            err "保存失败：/etc/config/mwan3 提交未落盘（磁盘满或 /etc 只读？）— 已回滚原配置且未重启 mwan3，请释放空间后重试"
        fi
        rm -f "$_UCSNAP_T" 2>/dev/null
        mwan3 restart >/dev/null 2>&1 &
    else
        uci revert mwan3 2>/dev/null
    fi
    out_json
    printf '{"ok":true,"saved":%s}' "$([ "$SAVE" = "1" ] && echo true || echo false)"
    ;;

mwan3_del_port)
    NAME=$(P name | tr -cd 'a-zA-Z0-9_')
    [ -z "$NAME" ] && err "规则名为空"
    case "$NAME" in wg_*|wg51821_*|obfs8444_*|obfs8445_*) err "系统规则不可删除" ;; esac
    [ "$(uci -q get mwan3.$NAME)" = "rule" ] || err "规则不存在或不是分流规则"
    [ -n "$(uci -q get mwan3.$NAME.src_port)$(uci -q get mwan3.$NAME.dest_port)" ] || err "该规则不带端口字段（default_rule 等核心/ipset 规则仅限 SSH 管理），禁止删除"
    uci -q delete mwan3.${NAME}
    if ! _uccommit mwan3 || [ -n "$(uci -q get mwan3.$NAME 2>/dev/null)" ]; then
        _ucundo mwan3
        err "删除失败：/etc/config/mwan3 提交未落盘（磁盘满或 /etc 只读？）— 已回滚原配置（规则未删除）且未重启 mwan3"
    fi
    rm -f "$_UCSNAP_T" 2>/dev/null
    mwan3 restart >/dev/null 2>&1 &
    ok
    ;;

mwan3_status_text)
    TXT=$(mwan3 status 2>&1)
    out_json
    printf '{"text":"%s"}' "$(printf '%s' "$TXT" | jesc)"
    ;;

# mwan3 当前 conntrack 按出口 WAN 分布
mwan3_conn_dist)
    _cd_compute() {
        W1=0; W2=0
        wan_status_raw_into wan; W1_IP=$_WS_IP
        wan_status_raw_into wan_2; W2_IP=$_WS_IP
        if [ -n "$W1_IP" ] || [ -n "$W2_IP" ]; then
            COUNTS=$(awk -v w1="$W1_IP" -v w2="$W2_IP" '
                BEGIN { c1=0; c2=0 }
                w1 != "" && (index($0,"src="w1" ") || index($0,"dst="w1" ")) { c1++; next }
                w2 != "" && (index($0,"src="w2" ") || index($0,"dst="w2" ")) { c2++ }
                END { printf "%d %d", c1, c2 }
            ' "$(_ct_snap_path)" 2>/dev/null)
            set -- $COUNTS
            W1=$1; W2=$2
        fi
        read -r TOTAL < /proc/sys/net/netfilter/nf_conntrack_count 2>/dev/null || TOTAL=0
        OTHER=$((TOTAL - W1 - W2))
        [ "$OTHER" -lt 0 ] && OTHER=0
        printf '{"wan1":%d,"wan2":%d,"other":%d,"total":%d,"wan1_ip":"%s","wan2_ip":"%s"}' "$W1" "$W2" "$OTHER" "$TOTAL" "$W1_IP" "$W2_IP"
    }
    swr_serve mwan3_conn_dist.json 4 _cd_compute "mwan3_conn_dist"
    ;;

# VLAN 模块 PPPoE 账号修改
vlan_set_pppoe)
    P_into wan;      WAN=$_PV
    P_into username; USER_NAME=$_PV
    P_into password; PASS=$_PV
    P_into save;     SAVE=$_PV
    case "$WAN" in wan|wan_2) ;; *) err "wan 仅支持 wan 或 wan_2" ;; esac
    [ -n "$USER_NAME" ] && ! _charset_len "$USER_NAME" 'a-zA-Z0-9._@-' 3 64 && err "用户名格式错"
    [ ${#PASS} -gt 128 ] && err "密码过长"
    if [ -n "$PASS" ]; then
        _has_nl "$PASS" && err "密码不可含换行"
        PASS_FILTERED=$(printf '%s' "$PASS" | LC_ALL=C tr -d 'a-zA-Z0-9!#%&()*+,./:;<=>?@[]^_{|}~ -')
        if [ -n "$PASS_FILTERED" ]; then
            err "密码含不允许字符（仅允许英数和常见标点，不可含 \\ \$ \` ' \" 或控制字符）"
        fi
    fi

    if [ "$SAVE" = "1" ]; then
        _PPP_CHANGED=0
        [ -n "$USER_NAME" ] && [ "$USER_NAME" != "$(uci -q get network.${WAN}.username)" ] && _PPP_CHANGED=1
        [ -n "$PASS" ] && [ "$PASS" != "$(uci -q get network.${WAN}.password)" ] && _PPP_CHANGED=1
        if [ "$_PPP_CHANGED" = "1" ]; then
            [ -n "$USER_NAME" ] && uci set network.${WAN}.username="$USER_NAME"
            [ -n "$PASS" ] && uci set network.${WAN}.password="$PASS"
            if ! _uccommit network || \
               { [ -n "$USER_NAME" ] && [ "$(uci -q get network.${WAN}.username 2>/dev/null)" != "$USER_NAME" ]; } || \
               { [ -n "$PASS" ] && [ "$(uci -q get network.${WAN}.password 2>/dev/null)" != "$PASS" ]; }; then
                _ucundo network
                err "保存失败：/etc/config/network 提交未落盘（磁盘满或 /etc 只读？）— 已回滚原配置且未重连，请释放空间后重试"
            fi
            rm -f "$_UCSNAP_T" 2>/dev/null
            LOG="已保存并重连"
        else
            LOG="无变更（与现有配置一致，未重写配置）— 已发起重连"
        fi
        { ifdown $WAN; sleep 1; ifup $WAN; } >/dev/null 2>&1 &
    else
        uci revert network 2>/dev/null
        DESC=""
        [ -n "$USER_NAME" ] && DESC="${DESC:+$DESC, }账号 → $USER_NAME"
        [ -n "$PASS" ] && DESC="${DESC:+$DESC, }密码 → (已隐藏)"
        LOG="试运行通过（${DESC:-无变更}）— 点【保存】才会真正写入"
    fi
    out_json
    printf '{"ok":true,"log":"%s"}' "$(printf '%s' "$LOG" | jesc)"
    ;;

*) _SEG_HIT=0 ;;
esac; _SEG_RC=$?; [ "$_SEG_HIT" = 1 ] && exit "$_SEG_RC"
_SEG_HIT=1
case "$ACTION" in

# ============ VLAN ============
vlan_get)
    out_json
    WANS=""
    for w in wan wan_2; do
        IF=$(uci -q get network.$w.ifname)
        USR=$(uci -q get network.$w.username)
        case "$IF" in *[!a-zA-Z0-9._-]*) IF='?' ;; esac
        [ "$w" = "wan" ] && _VIF1=$IF || _VIF2=$IF
        USR=$(_jesc_inline "$USR")
        VLAN=${IF##*.}
        STAT=$(wan_status_raw $w)
        UP=${STAT%%|*}; TMP=${STAT#*|}; IP=${TMP%%|*}
        [ "$UP" = "1" ] && UPJ=true || UPJ=false
        WANS="${WANS:+$WANS,}{\"name\":\"$w\",\"ifname\":\"$IF\",\"vlan\":\"$VLAN\",\"username\":\"$USR\",\"up\":$UPJ,\"ip\":\"$IP\"}"
    done
    # 单次 awk 扫描静态物理口及 UCI 中配置的两 WAN 实际接口
    IFACES=$(awk -v extra="$_VIF1 $_VIF2" '
        BEGIN {
            n = split("eth0 eth1 eth1.4 eth1.4.140 eth1.4.141 br-lan " extra, ifcs, " ")
            first = 1
        }
        END {
            for (i = 1; i <= n; i++) {
                ifc = ifcs[i]
                if (ifc == "?" || seen[ifc]) continue
                seen[ifc] = 1
                base = "/sys/class/net/" ifc
                rx = ""; tx = ""; state = ""; speed = ""
                f = base "/statistics/rx_bytes"
                if ((getline rx < f) <= 0) { close(f); continue }
                close(f)
                f = base "/statistics/tx_bytes"; getline tx < f; close(f)
                f = base "/operstate";           getline state < f; close(f)
                f = base "/speed";               getline speed < f; close(f)
                if (rx == "") rx = 0
                if (tx == "") tx = 0
                if (state == "") state = "unknown"
                if (speed == "" || speed+0 < 0) speed = "-"
                if (!first) printf ","
                first = 0
                printf "{\"name\":\"%s\",\"rx\":%s,\"tx\":%s,\"state\":\"%s\",\"speed\":\"%s\"}", ifc, rx, tx, state, speed
            }
        }
    ' /dev/null 2>/dev/null)
    printf '{"wans":[%s],"ifaces":[%s]}' "$WANS" "$IFACES"
    ;;

vlan_set)
    P_into wan1_vlan; V1=$_PV
    P_into wan2_vlan; V2=$_PV
    P_into save;      SAVE=$_PV
    LOG=""
    _VLAN_CHANGED=0
    _V1EXP=""
    _V2EXP=""

    # 先校验全部输入字段再写入 UCI（802.1Q VID 范围为 1-4094）
    if [ -n "$V1" ]; then
        _is_num "$V1" || err "WAN1 VLAN 须为 1-4094 的纯数字（收到 $V1）— 未写入任何改动"
        { [ "$V1" -ge 1 ] && [ "$V1" -le 4094 ]; } || err "WAN1 VLAN 须在 1-4094 之间（收到 $V1）— 未写入任何改动"
    fi
    if [ -n "$V2" ]; then
        _is_num "$V2" || err "WAN2 VLAN 须为 1-4094 的纯数字（收到 $V2）— 未写入任何改动"
        { [ "$V2" -ge 1 ] && [ "$V2" -le 4094 ]; } || err "WAN2 VLAN 须在 1-4094 之间（收到 $V2）— 未写入任何改动"
    fi

    if [ -n "$V1" ]; then
        OLD_IF=$(uci -q get network.wan.ifname)
        BASE=""
        case "$OLD_IF" in *.*) _rest=${OLD_IF#*.}; BASE="${OLD_IF%%.*}.${_rest%%.*}" ;; esac
        NEW_IF="$BASE.$V1"
        if [ -n "$BASE" ] && [ "$OLD_IF" != "$NEW_IF" ]; then
            if [ "$SAVE" = "1" ]; then
                uci set network.wan.ifname="$NEW_IF"
                _V1EXP="$NEW_IF"
                _VLAN_CHANGED=1
                LOG="${LOG}[已保存] WAN1: $OLD_IF -> $NEW_IF\n"
            else
                LOG="${LOG}[试运行] WAN1 将改为 $NEW_IF（未写入）\n"
            fi
        fi
    fi

    if [ -n "$V2" ]; then
        OLD_IF=$(uci -q get network.wan_2.ifname)
        BASE=""
        case "$OLD_IF" in *.*) _rest=${OLD_IF#*.}; BASE="${OLD_IF%%.*}.${_rest%%.*}" ;; esac
        NEW_IF="$BASE.$V2"
        if [ -n "$BASE" ] && [ "$OLD_IF" != "$NEW_IF" ]; then
            if [ "$SAVE" = "1" ]; then
                uci set network.wan_2.ifname="$NEW_IF"
                _V2EXP="$NEW_IF"
                _VLAN_CHANGED=1
                LOG="${LOG}[已保存] WAN2: $OLD_IF -> $NEW_IF\n"
            else
                LOG="${LOG}[试运行] WAN2 将改为 $NEW_IF（未写入）\n"
            fi
        fi
    fi

    if [ "$SAVE" = "1" ]; then
        if [ "$_VLAN_CHANGED" = "1" ]; then
            _UCVOK=1
            _uccommit network || _UCVOK=0
            [ -n "$_V1EXP" ] && [ "$(uci -q get network.wan.ifname 2>/dev/null)" != "$_V1EXP" ] && _UCVOK=0
            [ -n "$_V2EXP" ] && [ "$(uci -q get network.wan_2.ifname 2>/dev/null)" != "$_V2EXP" ] && _UCVOK=0
            if [ "$_UCVOK" != "1" ]; then
                _ucundo network
                err "保存失败：/etc/config/network 提交未落盘（磁盘满或 /etc 只读？）— 已回滚原配置、未写入任何改动、未 reload"
            fi
            rm -f "$_UCSNAP_T" 2>/dev/null
            /etc/init.d/network reload >/dev/null 2>&1 &
            LOG="${LOG}network reload 已发起"
        else
            LOG="${LOG}无变更（VLAN 与当前配置一致，未写入、未 reload）"
        fi
    else
        LOG="${LOG}试运行结束 — 点【保存】才会写入并 reload"
    fi

    out_json
    printf '{"ok":true,"log":"%s"}' "$(printf '%b' "$LOG" | jesc)"
    ;;

*) _SEG_HIT=0 ;;
esac; _SEG_RC=$?; [ "$_SEG_HIT" = 1 ] && exit "$_SEG_RC"
_SEG_HIT=1
case "$ACTION" in

# ============ WireGuard ============
wg_get)
    out_json
    WG_DIR="/data/other/wg"
    CONF="/data/other/wg/wg0.conf"
    # 单次 awk 提取 ListenPort / Address / PrivateKey（去行尾 CR，空值用 "-" 占位）
    set -- $(awk '
        BEGIN { l = "-"; a = "-"; p = "-" }
        { sub(/\r$/, ""); low = tolower($0) }
        low ~ /listenport/  && l == "-" { l = $NF }
        low ~ /^address/    && a == "-" { a = $NF }
        low ~ /privatekey/  && p == "-" { p = $NF }
        END { print l, a, p }
    ' "$CONF" 2>/dev/null || echo "- - -")
    LISTEN=$1; ADDR=$2; PRIV=$3
    [ "$LISTEN" = "-" ] && LISTEN=""
    [ "$ADDR" = "-" ] && ADDR=""
    [ "$PRIV" = "-" ] && PRIV=""
    case "$LISTEN" in *[!0-9]*) LISTEN="" ;; esac
    case "$ADDR" in *[!0-9a-fA-F:./,]*) ADDR="" ;; esac
    [ -n "$ADDR" ] || ADDR=$(ip -4 addr show dev wg0 2>/dev/null | awk '/inet /{print $2; exit}')
    pgrep -f wireguard-go >/dev/null && RUN=true || RUN=false
    read -r MTU < /sys/class/net/wg0/mtu 2>/dev/null || MTU=0
    read -r QLEN < /sys/class/net/wg0/tx_queue_len 2>/dev/null || QLEN=0

    WAN1_POLICY=$(uci -q get mwan3.wg_dport_to_wan.use_policy 2>/dev/null)
    [ "$WAN1_POLICY" = "wan_only" ] && WAN1_PINNED=true || WAN1_PINNED=false
    WAN2_FW_PORT=$(uci -q get firewall.wan8444rdr1.src_dport 2>/dev/null)
    WAN2_FW_TARGET=$(uci -q get firewall.wan8444rdr1.dest_ip 2>/dev/null)
    _wg_probe_wan2() {
        [ -n "$WAN2_FW_TARGET" ] && [ -n "$WAN2_FW_PORT" ] || { echo false; return; }
        if wget -S -O /dev/null -T 2 "http://${WAN2_FW_TARGET}:${WAN2_FW_PORT}/" 2>&1 | grep -q 'HTTP/1.1 400 Bad Request'; then
            echo true
        else
            echo false
        fi
    }
    WAN2_OBFS_RUN=$(cached wg_wan2_probe 30 _wg_probe_wan2)
    [ "$WAN2_OBFS_RUN" = "true" ] || WAN2_OBFS_RUN=false
    [ -n "$WAN2_FW_PORT" ] && [ -n "$WAN2_FW_TARGET" ] && WAN2_OBFS_FW=true || WAN2_OBFS_FW=false

    PUB=""
    [ -n "$PRIV" ] && [ -x /data/other/wg/wg ] && PUB=$(printf '%s' "$PRIV" | /data/other/wg/wg pubkey 2>/dev/null)

    # 单 awk 解析 wg show dump 的 peer 统计与 JSON 列表
    PEERS=""
    PEER_COUNT=0
    ACTIVE_COUNT=0
    STALE_COUNT=0
    KEEPALIVE_MISSING=0
    if [ -x "$WG_DIR/wg" ]; then
        WG_DUMP="/tmp/.wg_dump.$$"
        trap "rm -f $WG_DUMP" EXIT
        if command -v timeout >/dev/null 2>&1; then
            timeout 3 "$WG_DIR/wg" show wg0 dump > "$WG_DUMP" 2>/dev/null || true
        else
            "$WG_DIR/wg" show wg0 dump > "$WG_DUMP" 2>/dev/null || true
        fi
        set -- $(awk -F'\t' -v now="$_NOW" '
            function hb(n,   u) {
                u = "B"
                if (n > 1024) { n /= 1024; u = "K" }
                if (n > 1024) { n /= 1024; u = "M" }
                if (n > 1024) { n /= 1024; u = "G" }
                return sprintf("%.1f%s", n, u)
            }
            NR == 1 { next }
            $1 == "" { next }
            {
                pc++
                ka = $8
                if (ka == "off" || ka == "") { km++; ka = "off" }
                age = 0; act = "false"; stale = "false"
                if ($5 ~ /^[0-9]+$/ && $5 + 0 > 0) {
                    age = now - $5
                    if (age <= 180) { act = "true"; ac++ }
                    else if (age > 86400) { stale = "true"; sc++ }
                }
                peers = peers sprintf(",{\"pubkey\":\"%s\",\"endpoint\":\"%s\",\"allowed_ips\":\"%s\",\"last_handshake\":\"%s\",\"handshake_age\":%d,\"active\":%s,\"stale\":%s,\"keepalive\":\"%s\",\"tx_human\":\"%s\",\"rx_human\":\"%s\"}", \
                    $1, $3, $4, $5, age, act, stale, ka, hb($7 + 0), hb($6 + 0))
            }
            END { printf "%d %d %d %d %s", pc+0, ac+0, sc+0, km+0, substr(peers, 2) }
        ' "$WG_DUMP" 2>/dev/null)
        PEER_COUNT=${1:-0}; ACTIVE_COUNT=${2:-0}; STALE_COUNT=${3:-0}; KEEPALIVE_MISSING=${4:-0}; PEERS=${5:-}
        rm -f "$WG_DUMP"
        trap - EXIT
    fi

    WG_EP1=$(uci -q get wan2admin.wg.endpoint 2>/dev/null)
    [ -z "$WG_EP1" ] && WG_EP1="your-domain.example.com"
    WG_EP2=$(uci -q get wan2admin.wg.backup_endpoint 2>/dev/null)
    [ -z "$WG_EP2" ] && WG_EP2="backup.example.com"
    _WG_INST=false
    [ -x "$WG_DIR/wireguard-go" ] && [ -f "$CONF" ] && _WG_INST=true
    printf '{"ok":true,"installed":%s,"listen_port":"%s","public_key":"%s","address":"%s","running":%s,"mtu":%d,"tx_queue_len":%d,"primary":{"endpoint":"%s","port":51820,"transport":"WireGuard / UDP","mwan_pinned":%s},"backup":{"endpoint":"%s","port":8444,"transport":"wstunnel / TCP","target":"127.0.0.1:51821","running":%s,"forwarding":%s},"peer_count":%d,"active_count":%d,"stale_count":%d,"keepalive_missing":%d,"peers":[%s]}' \
        "$_WG_INST" "${LISTEN:-}" "$PUB" "${ADDR:-}" "$RUN" "${MTU:-0}" "${QLEN:-0}" "$(_jesc_inline "$WG_EP1")" "$WAN1_PINNED" "$(_jesc_inline "$WG_EP2")" "$WAN2_OBFS_RUN" "$WAN2_OBFS_FW" "$PEER_COUNT" "$ACTIVE_COUNT" "$STALE_COUNT" "$KEEPALIVE_MISSING" "$PEERS"
    ;;

wg_view_conf)
    out_json
    P_into reveal; REVEAL=$_PV
    if [ "$REVEAL" = "YES_SHOW_PRIVKEY" ]; then
        C=$(cat /data/other/wg/wg0.conf 2>/dev/null | jesc)
    else
        # 按 wireguard-tools 解析口径脱敏 PrivateKey 与 PresharedKey
        C=$(awk '{
                t = $0; gsub(/[[:space:]]/, "", t); t = tolower(t)
                if (t ~ /^privatekey=/ || t ~ /^presharedkey=/) sub(/=.*/, "= [REDACTED — 传 reveal=YES_SHOW_PRIVKEY 查看]")
                print
            }' /data/other/wg/wg0.conf 2>/dev/null | jesc)
    fi
    printf '{"conf":"%s","redacted":%s}' "$C" "$([ "$REVEAL" = "YES_SHOW_PRIVKEY" ] && echo false || echo true)"
    ;;

wg_view_status)
    out_json
    S=$(/data/other/wg/wg show 2>&1 | jesc)
    printf '{"status":"%s"}' "$S"
    ;;

wg_restart)
    { [ -x /data/other/wg/down.sh ] && /data/other/wg/down.sh; sleep 1
      [ -x /data/other/wg/up.sh ] && /data/other/wg/up.sh; } >/dev/null 2>&1 &
    ok
    ;;

wg_optimize)
    out_json
    WG_DIR=/data/other/wg
    CONF="$WG_DIR/wg0.conf"
    UP="$WG_DIR/up.sh"
    MTU=1280
    [ ! -d "$WG_DIR" ] && err "WireGuard 目录不存在"
    [ ! -f "$CONF" ] && err "wg0.conf 不存在"
    [ ! -x "$WG_DIR/wg" ] && err "wg 工具不存在"

    wg_lock
    TS=$(date +%Y%m%d-%H%M%S)
    cp "$CONF" "$CONF.bak-$TS" 2>/dev/null || true
    [ -f "$UP" ] && cp "$UP" "$UP.bak-$TS" 2>/dev/null || true

    # 同目录 tmp+mv 原子补齐 Peer PersistentKeepalive
    TMP_CONF="$WG_DIR/.wg0.conf.opt.$$"
    awk '
        function flush_peer() {
            if (in_peer && saw_pub && !has_keepalive) print "PersistentKeepalive = 25"
        }
        /^\[Peer\]/ {
            flush_peer()
            in_peer=1; saw_pub=0; has_keepalive=0
            print
            next
        }
        /^\[Interface\]/ {
            flush_peer()
            in_peer=0; saw_pub=0; has_keepalive=0
            print
            next
        }
        in_peer && /^PublicKey[[:space:]]*=/ { saw_pub=1; print; next }
        in_peer && /^PersistentKeepalive[[:space:]]*=/ {
            if (!has_keepalive) print "PersistentKeepalive = 25"
            has_keepalive=1
            next
        }
        { print }
        END { flush_peer(); print "#WAN2ADMIN_TMP_EOF" }
    ' "$CONF" > "$TMP_CONF" && _tmp_commit "$TMP_CONF" "$CONF" || rm -f "$TMP_CONF"

    # 同目录 tmp+mv 原子更新 up.sh（内容与 system/optimize/wg-up.sh 一致）
    TMP_UP="$WG_DIR/.up.sh.opt.$$"
    cat > "$TMP_UP" <<'WGUPEOF' && chmod +x "$TMP_UP" && mv "$TMP_UP" "$UP" || rm -f "$TMP_UP"
#!/bin/sh
WG=/data/other/wg
IF=wg0
CONF="$WG/wg0.conf"
ADDR=10.10.0.1/24
# 1280 是鲁棒值: PPPoE 重拨后路径 MTU 会变, 1412 曾在 2026-08-13 下午重拨后大包黑洞
MTU=1280
LOG=/tmp/wg-up.log

# 防止 hotplug / fw 重载 / 面板同时跑两份（拿不到锁的直接退出）
exec 7>>/tmp/wg-up.lock
flock -n 7 || exit 0

log() { echo "[$(date '+%F %T')] $*" >> "$LOG" 2>/dev/null; }

[ -x "$WG/wireguard-go" ] || { log "wireguard-go missing"; exit 1; }
[ -x "$WG/wg" ] || { log "wg missing"; exit 1; }
[ -f "$CONF" ] || { log "wg0.conf missing"; exit 1; }

if [ ! -d "/sys/class/net/$IF" ]; then
    # 8>&- 防继承面板 wg_lock 的 fd（否则常驻 daemon 把 flock 永久占住）；
    # 7 是本脚本的 wg-up.lock，其余为 fw3/procd 可能传下来的锁句柄，一并关掉。
    # GOGC/GOMEMLIMIT 压低 Go 堆，路由器内存只有 884 MB。
    GOGC=60 GOMEMLIMIT=64MiB "$WG/wireguard-go" "$IF" </dev/null >> "$LOG" 2>&1 \
        3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- 1000>&- &
    sleep 1
fi

ip link show "$IF" >/dev/null 2>&1 || { log "$IF not found"; exit 1; }
ip addr show dev "$IF" 2>/dev/null | grep -q "10.10.0.1/24" || ip addr add "$ADDR" dev "$IF" 2>/dev/null || true

if "$WG/wg" show "$IF" >/dev/null 2>&1; then
    "$WG/wg" syncconf "$IF" "$CONF" 2>/dev/null || "$WG/wg" setconf "$IF" "$CONF" 2>/dev/null || true
else
    "$WG/wg" setconf "$IF" "$CONF" 2>/dev/null || true
fi

ip link set "$IF" mtu "$MTU" 2>/dev/null || true
ip link set "$IF" txqueuelen 1000 2>/dev/null || true
tc qdisc replace dev "$IF" root fq_codel quantum "$MTU" 2>/dev/null || true
ip link set "$IF" up 2>/dev/null || true

sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
for f in /proc/sys/net/ipv4/conf/all/rp_filter /proc/sys/net/ipv4/conf/default/rp_filter /proc/sys/net/ipv4/conf/wg0/rp_filter; do
    [ -f "$f" ] && echo 0 > "$f" 2>/dev/null || true
done

# WG 客户端经域名访问对外服务的发夹(hairpin):
# wg0 来的、目标为当前 WAN IP 的流量并入 zone_wan_prerouting(全部端口转发自动生效),
# 回程走默认网关无需 SNAT。按 WAN IP 限定, 不影响直连 LAN IP 的流量。
# 性能: /prefix 剥离并进 awk(原 awk|cut, 每次 fw 重载省 2 fork; dual-ddns iface_ip 同款)
# 动态解析当前 WAN 出口 IP（兼容 PPPoE / DHCP / Static）更新 hairpin 规则
_wg_wan_ip() {
    _d=$(ubus call "network.interface.$1" status 2>/dev/null | sed -n 's/.*"l3_device": *"\([^"]*\)".*/\1/p')
    [ -n "$_d" ] && [ -d "/sys/class/net/$_d" ] || [ -d "/sys/class/net/pppoe-$1" ] && _d="${_d:-pppoe-$1}" || _d=""
    [ -z "$_d" ] && [ "$1" = "wan" ] && _d=$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev"){d=$(i+1); if(d !~ /^(wg|tun|utun|lo)/){print d; exit}}}')
    [ -n "$_d" ] && ip -4 addr show dev "$_d" 2>/dev/null | awk '/inet /{sub(/\/.*/, "", $2); print $2; exit}'
}
W1=$(_wg_wan_ip wan)
W2=$(_wg_wan_ip wan_2)
[ -z "$W2" ] && W2=$(_wg_wan_ip wan2)
iptables -t nat -S PREROUTING 2>/dev/null | awk -v w1="$W1" -v w2="$W2" '
    /-i wg0 / && /-j zone_wan_prerouting/ {
        ip=""
        for (i=1; i<=NF; i++) if ($i == "-d") { ip=$(i+1); sub(/\/32$/, "", ip) }
        if (ip != "" && ip != w1 && ip != w2) print ip
    }
' | while read -r old_wip; do
    [ -n "$old_wip" ] && iptables -t nat -D PREROUTING -i "$IF" -d "$old_wip" -j zone_wan_prerouting 2>/dev/null || true
done
for WIP in $W1 $W2; do
    [ -n "$WIP" ] || continue
    iptables -t nat -C PREROUTING -i "$IF" -d "$WIP" -j zone_wan_prerouting 2>/dev/null || \
      iptables -t nat -I PREROUTING 1 -i "$IF" -d "$WIP" -j zone_wan_prerouting 2>/dev/null || true
done

iptables -C FORWARD -i "$IF" -j ACCEPT 2>/dev/null || iptables -I FORWARD 1 -i "$IF" -j ACCEPT
iptables -C FORWARD -o "$IF" -j ACCEPT 2>/dev/null || iptables -I FORWARD 1 -o "$IF" -j ACCEPT
# 手机 full 隧道的 QUIC（UDP/443）没有进代理：假 IP 198.18 和国外真实 IP 都会从 WAN 丢出去。
# 拒绝后客户端改走 TCP，TCP 在 PREROUTING 已被转到 ShellCrash。国内地址（cn_ip）不动。
iptables -C FORWARD -d 198.18.0.0/15 -p udp --dport 443 -j REJECT --reject-with icmp-port-unreachable 2>/dev/null || \
  iptables -I FORWARD 1 -d 198.18.0.0/15 -p udp --dport 443 -j REJECT --reject-with icmp-port-unreachable 2>/dev/null || true
iptables -C FORWARD -i "$IF" -p udp --dport 443 -m set ! --match-set cn_ip dst -j REJECT --reject-with icmp-port-unreachable 2>/dev/null || \
  iptables -I FORWARD 1 -i "$IF" -p udp --dport 443 -m set ! --match-set cn_ip dst -j REJECT --reject-with icmp-port-unreachable 2>/dev/null || true
iptables -C INPUT -p udp --dport 51820 -j ACCEPT 2>/dev/null || iptables -I INPUT 1 -p udp --dport 51820 -j ACCEPT
iptables -t mangle -C FORWARD -i "$IF" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || \
  iptables -t mangle -I FORWARD 1 -i "$IF" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true
iptables -t mangle -C FORWARD -o "$IF" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || \
  iptables -t mangle -I FORWARD 1 -o "$IF" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true
# 51820 主隧道、51821 备用隧道；FORWARD 覆盖经路由器转发的 WG 包
for WPORT in 51820 51821; do
    iptables -t mangle -C OUTPUT -p udp --sport "$WPORT" -j DSCP --set-dscp-class AF41 2>/dev/null || \
      iptables -t mangle -I OUTPUT 1 -p udp --sport "$WPORT" -j DSCP --set-dscp-class AF41 2>/dev/null || true
    iptables -t mangle -C FORWARD -p udp --sport "$WPORT" -j DSCP --set-dscp-class AF41 2>/dev/null || \
      iptables -t mangle -I FORWARD 1 -p udp --sport "$WPORT" -j DSCP --set-dscp-class AF41 2>/dev/null || true
    iptables -t mangle -C PREROUTING -p udp --dport "$WPORT" -j DSCP --set-dscp-class AF41 2>/dev/null || \
      iptables -t mangle -I PREROUTING 1 -p udp --dport "$WPORT" -j DSCP --set-dscp-class AF41 2>/dev/null || true
done
iptables -t nat -C PREROUTING -p tcp --dport 51123 -j REDIRECT --to-port 80 2>/dev/null || \
  iptables -t nat -I PREROUTING -p tcp --dport 51123 -j REDIRECT --to-port 80 2>/dev/null || true

# --- WG 性能调优 (2026-08-13): 进程优先级 + 多核分流 + 缓冲上限 ---
# 注: performance governor 已于 2026-08-13 14:49 回滚(当日两次原因不明重启, 预防性排除)
# 开机历史记录(每次启动只记一行, /tmp 标记文件重启即失)
if [ ! -f /tmp/.boot-logged ]; then
    date -d @$(($(date +%s) - $(awk '{print int($1)}' /proc/uptime))) '+%F %T' >> /data/usr/optimize/boot-history.log 2>/dev/null || date >> /data/usr/optimize/boot-history.log
    touch /tmp/.boot-logged
    # 封顶(2026-08-14 闪存磨损审计原则: 日志不无界写闪存): 超 400 行截到 200,
    # 只在开机路径查一次, 稳态多年才触发一回, 追加的写放大可忽略
    BHL=/data/usr/optimize/boot-history.log
    if [ -f "$BHL" ] && [ "$(wc -l < "$BHL" 2>/dev/null || echo 0)" -gt 400 ] 2>/dev/null; then
        tail -200 "$BHL" > "${BHL}.tmp.$$" 2>/dev/null && mv "${BHL}.tmp.$$" "$BHL" 2>/dev/null || rm -f "${BHL}.tmp.$$"
    fi
fi
# wireguard-go 提优先级, 避免被 mihomo / docker 抢 CPU (绝对值, 幂等)
WGPID=$(pgrep -f "$WG/wireguard-go" | head -n1)
[ -n "$WGPID" ] && renice -10 -p "$WGPID" 2>/dev/null
# RPS 已于 2026-08-13 15:05 回滚(当日三次原因不明重启, 排除所有内核层改动)
echo 0 > "/sys/class/net/$IF/queues/rx-0/rps_cpus" 2>/dev/null || true
# 缓冲上限: wireguard-go 申请大 UDP socket buffer 时不再被 208KB 掐死(重启进程后生效)
sysctl -w net.core.netdev_max_backlog=2500 >/dev/null 2>&1 || true
sysctl -w net.core.rmem_max=8388608 >/dev/null 2>&1 || true
sysctl -w net.core.wmem_max=8388608 >/dev/null 2>&1 || true

# 重拨换 IP 后清掉指向旧公网 IP 的 51820/51821 conntrack 残留（7>&- 不把本脚本的锁传下去）
[ -x /data/usr/optimize/wg-conntrack-heal.sh ] && /data/usr/optimize/wg-conntrack-heal.sh 7>&- || true
log "optimized up: mtu=$MTU qlen=$(cat /sys/class/net/$IF/tx_queue_len 2>/dev/null) gov=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null) wgnice=$(awk '{print $19}' /proc/$WGPID/stat 2>/dev/null)"
WGUPEOF

    # 8>&- 切断 wg_lock fd 向 up.sh 常驻子进程继承
    "$UP" >/dev/null 2>&1 8>&- || true
    "$WG_DIR/wg" syncconf wg0 "$CONF" 2>/dev/null || true

    read -r CUR_MTU < /sys/class/net/wg0/mtu 2>/dev/null || CUR_MTU=0
    read -r CUR_QLEN < /sys/class/net/wg0/tx_queue_len 2>/dev/null || CUR_QLEN=0
    MISSING=$(awk '
        function flush(){ if(in_peer && saw_pub && !has) n++ }
        /^\[Peer\]/{ flush(); in_peer=1; saw_pub=0; has=0; next }
        /^\[Interface\]/{ flush(); in_peer=0; next }
        in_peer && /^PublicKey[[:space:]]*=/ { saw_pub=1; next }
        in_peer && /^PersistentKeepalive[[:space:]]*=/ { has=1; next }
        END{ flush(); print n+0 }
    ' "$CONF")
    printf '{"ok":true,"mtu":%d,"tx_queue_len":%d,"keepalive_missing":%d,"backup":"%s"}' \
        "${CUR_MTU:-0}" "${CUR_QLEN:-0}" "${MISSING:-0}" "$TS"
    ;;

wg_add_peer)
    P_into name; NAME=$_PV
    P_into ip;   IP=$_PV
    P_into mode; MODE=$_PV
    P_into psk;  USE_PSK=$_PV
    [ -z "$NAME" ] || [ -z "$IP" ] && err "name 和 ip 都要填"
    _charset_len "$NAME" 'a-zA-Z0-9_-' 1 32 || err "name 只允许字母数字-_（≤32 字符）"
    _is_ip4 "${IP%%/*}" || err "IP 格式错（段 0-255、禁前导零，如 10.10.0.5/32）"
    case "$IP" in
        */*) case "${IP#*/}" in
                0|[1-9]|[12][0-9]|3[0-2]) ;;
                *) err "CIDR 前缀需 0-32（如 10.10.0.5/32）" ;;
             esac ;;
    esac
    [ ! -x /data/other/wg/wg ] && err "wg 工具不存在"
    case "$MODE" in split|full|"") ;; *) err "mode 仅 split / full" ;; esac
    [ -z "$MODE" ] && MODE=split

    wg_lock

    _wg_ip_taken "${IP%%/*}" && err "IP ${IP%%/*} 已被现有 peer 或服务端占用"

    PRIV=$(/data/other/wg/wg genkey 2>/dev/null)
    PUB=$(printf '%s' "$PRIV" | /data/other/wg/wg pubkey 2>/dev/null)
    _is_b64key "$PUB" || err "wg genkey/pubkey 失败（wg 工具损坏或异常）— 未写入任何改动"
    _wg_read_svr_cfg
    SVR_PUB=$(printf '%s' "$SVR_PRIV" | /data/other/wg/wg pubkey 2>/dev/null)
    _is_b64key "$SVR_PUB" || err "wg0.conf 缺失或损坏 PrivateKey（无法派生服务端公钥）— 未写入任何改动"

    PSK_BLOCK_SERVER=""
    PSK_BLOCK_CLIENT=""
    PSK_VAL=""
    if [ "$USE_PSK" = "1" ]; then
        PSK_VAL=$(/data/other/wg/wg genpsk 2>/dev/null)
        _is_b64key "$PSK_VAL" || err "wg genpsk 失败（wg 工具损坏或异常）— 未写入任何改动"
        PSK_BLOCK_SERVER="
PresharedKey = $PSK_VAL"
        PSK_BLOCK_CLIENT="
PresharedKey = $PSK_VAL"
    fi

    _apw_snap /data/other/wg/wg0.conf
    cat >> /data/other/wg/wg0.conf <<EOF 2>/dev/null || { _apw_undo; err "wg0.conf 写入失败（磁盘满/只读？）— peer 未添加（半截已回滚），未发放客户端配置"; }

[Peer]
# Name: $NAME (mode: $MODE)
PublicKey = $PUB$PSK_BLOCK_SERVER
AllowedIPs = $IP
PersistentKeepalive = 25
EOF

    LAN_IP=$(uci -q get network.lan.ipaddr 2>/dev/null)
    LAN_IP=${LAN_IP%%/*}
    _is_ip4 "$LAN_IP" || LAN_IP="192.168.31.1"
    LAN_NET="${LAN_IP%.*}.0/24"
    WG_EP1=$(uci -q get wan2admin.wg.endpoint 2>/dev/null)
    [ -z "$WG_EP1" ] && WG_EP1="your-domain.example.com"

    if [ "$MODE" = "full" ]; then
        ALLOWED_CLIENT="0.0.0.0/0, ::/0"
    else
        ALLOWED_CLIENT="$LAN_NET, 10.10.0.0/24"
    fi

    CLIENT_CONF="[Interface]
PrivateKey = $PRIV
Address = $IP
DNS = $LAN_IP
MTU = 1280

[Peer]
PublicKey = $SVR_PUB$PSK_BLOCK_CLIENT
Endpoint = ${WG_EP1}:${LISTEN:-51820}
AllowedIPs = $ALLOWED_CLIENT
PersistentKeepalive = 25"

    /data/other/wg/wg syncconf wg0 /data/other/wg/wg0.conf 2>/dev/null

    out_json
    printf '{"ok":true,"client_conf":"%s","mode":"%s","psk":%s}' \
        "$(printf '%s' "$CLIENT_CONF" | jesc)" "$MODE" "$([ "$USE_PSK" = "1" ] && echo true || echo false)"
    ;;

wg_next_ip)
    out_json
    WGC=/data/other/wg/wg0.conf; [ -f "$WGC" ] || WGC=/dev/null
    OUT=$(awk '
        /^Address/ {
            if (match($0, /10\.10\.0\.[0-9]+/)) taken[substr($0, RSTART, RLENGTH)] = 1
            next
        }
        /AllowedIPs/ {
            if (match($0, /AllowedIPs[ =]*[0-9.]+/)) {
                s = substr($0, RSTART, RLENGTH)
                if (match(s, /10\.10\.0\.[0-9]+/)) {
                    taken[substr(s, RSTART, RLENGTH)] = 1
                    used++
                }
            }
        }
        END {
            next_ip = "-"
            for (i = 2; i <= 254; i++) {
                c = "10.10.0." i
                if (!(c in taken)) { next_ip = c; break }
            }
            printf "%s %d", next_ip, used + 0
        }
    ' "$WGC" 2>/dev/null)
    NEXT=${OUT% *}; USED_C=${OUT##* }
    if [ "$NEXT" = "-" ] || [ -z "$NEXT" ]; then
        printf '{"next_ip":"","used":%d}' "${USED_C:-0}"
    else
        printf '{"next_ip":"%s/32","used":%d}' "$NEXT" "${USED_C:-0}"
    fi
    ;;

wg_batch_add)
    P_into prefix;   PREFIX=$_PV
    P_into count;    COUNT=$_PV
    P_into start_ip; START_IP=$_PV
    [ -z "$PREFIX" ] || [ -z "$COUNT" ] && err "prefix 和 count 都要填"
    case "$PREFIX" in ''|*[!a-zA-Z0-9_-]*) err "prefix 只允许字母数字-_（≤24 字符）" ;; esac
    [ "${#PREFIX}" -le 24 ] || err "prefix 只允许字母数字-_（≤24 字符）"
    case "$COUNT" in [1-9]|10) ;; *) err "count 应在 1-10" ;; esac
    [ ! -x /data/other/wg/wg ] && err "wg 工具不存在"

    wg_lock

    _wg_read_svr_cfg
    SVR_PUB=$(printf '%s' "$SVR_PRIV" | /data/other/wg/wg pubkey 2>/dev/null)
    _is_b64key "$SVR_PUB" || err "wg0.conf 缺失或损坏 PrivateKey（无法派生服务端公钥）— 未写入任何改动"
    LISTEN=${LISTEN:-51820}

    if [ -z "$START_IP" ]; then
        USED=$(grep -oE 'AllowedIPs[ =]*[0-9.]+' /data/other/wg/wg0.conf 2>/dev/null | grep -oE '10\.10\.0\.[0-9]+$')
        MAX=1
        for u in $USED; do
            n=${u##*.}
            case "$n" in 0?*) continue ;; esac
            [ "$n" -gt "$MAX" ] 2>/dev/null && MAX=$n
        done
        START=$((MAX + 1))
    else
        _SI=${START_IP%%/*}
        case "$_SI" in
            10.10.0.[2-9]|10.10.0.[1-9][0-9]|10.10.0.1[0-9][0-9]|10.10.0.2[0-4][0-9]|10.10.0.25[0-4]) START=${_SI##*.} ;;
            *) err "start_ip 必须形如 10.10.0.X（X=2-254，禁前导零）" ;;
        esac
    fi

    END=$((START + COUNT - 1))
    [ "$END" -gt 254 ] && err "start_ip + count 超出 10.10.0.254"

    _CONFLICT=$(awk -v s="$START" -v e="$END" '
        /^(AllowedIPs|Address)[ \t]*=/ {
            line = $0; sub(/^[^=]*=[ \t]*/, "", line)
            n = split(line, arr, ",")
            for (i = 1; i <= n; i++) {
                a = arr[i]; gsub(/[ \t]/, "", a); sub(/\/.*$/, "", a)
                if (a ~ /^10\.10\.0\.[0-9]+$/) {
                    oct = substr(a, 9) + 0
                    if (oct >= s + 0 && oct <= e + 0) { print a; exit }
                }
            }
        }
    ' /data/other/wg/wg0.conf 2>/dev/null)
    [ -n "$_CONFLICT" ] && err "IP 区间 10.10.0.$START-10.10.0.$END 与现有 peer 冲突（$_CONFLICT 已占用）"

    PEERS_JSON=""
    LAN_IP=$(uci -q get network.lan.ipaddr 2>/dev/null)
    LAN_IP=${LAN_IP%%/*}
    _is_ip4 "$LAN_IP" || LAN_IP="192.168.31.1"
    LAN_NET="${LAN_IP%.*}.0/24"
    WG_EP1=$(uci -q get wan2admin.wg.endpoint 2>/dev/null)
    [ -z "$WG_EP1" ] && WG_EP1="your-domain.example.com"
    _WGB="/tmp/.wg_batch.$$"
    rm -f "$_WGB" 2>/dev/null
    i=0
    while [ "$i" -lt "$COUNT" ]; do
        IDX=$((START + i))
        NAME="${PREFIX}-$((i + 1))"
        IP="10.10.0.${IDX}/32"
        PRIV=$(/data/other/wg/wg genkey 2>/dev/null)
        PUB=$(printf '%s' "$PRIV" | /data/other/wg/wg pubkey 2>/dev/null)
        _is_b64key "$PUB" || { rm -f "$_WGB" 2>/dev/null; err "wg genkey/pubkey 失败（wg 工具损坏或异常）— 未创建任何 peer"; }

        cat >> "$_WGB" <<EOF 2>/dev/null || { rm -f "$_WGB" 2>/dev/null; err "临时文件写入失败（/tmp 异常）— 未创建任何 peer"; }

[Peer]
# Name: $NAME
PublicKey = $PUB
AllowedIPs = $IP
PersistentKeepalive = 25
EOF

        CONF="[Interface]
PrivateKey = $PRIV
Address = $IP
DNS = $LAN_IP
MTU = 1280

[Peer]
PublicKey = $SVR_PUB
Endpoint = ${WG_EP1}:${LISTEN}
AllowedIPs = $LAN_NET, 10.10.0.0/24
PersistentKeepalive = 25"
        PEERS_JSON="${PEERS_JSON:+$PEERS_JSON,}{\"name\":\"$NAME\",\"ip\":\"$IP\",\"pub\":\"$PUB\",\"conf\":\"$(printf '%s' "$CONF" | jesc)\"}"
        i=$((i + 1))
    done
    _apw_snap /data/other/wg/wg0.conf
    cat "$_WGB" >> /data/other/wg/wg0.conf 2>/dev/null || {
        _apw_undo
        rm -f "$_WGB" 2>/dev/null
        err "wg0.conf 写入失败（磁盘满/只读？）— 未创建任何 peer（半截已回滚），未发放客户端配置"
    }
    rm -f "$_WGB" 2>/dev/null

    /data/other/wg/wg syncconf wg0 /data/other/wg/wg0.conf 2>/dev/null
    out_json
    printf '{"ok":true,"created":%s,"peers":[%s]}' "$COUNT" "$PEERS_JSON"
    ;;

wg_export_all)
    out_json
    [ ! -f /data/other/wg/wg0.conf ] && { printf '{"ok":false,"error":"wg0.conf 不存在（WireGuard 尚未初始化）","peers":[]}'; exit 0; }
    PEERS=$(awk '
        BEGIN{ ORS=""; first=1 }
        function esc(s) {
            gsub(/[\001-\037]/, "", s)
            gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s)
            return s
        }
        function flush() {
            if (in_peer && pub) {
                if (!first) print ",";
                printf "{\"name\":\"%s\",\"ip\":\"%s\",\"pub\":\"%s\"}", esc(name), esc(ip), esc(pub);
                first=0;
            }
            in_peer=0; name=""; pub=""; ip="";
        }
        /^\[Peer\]/ { flush(); in_peer=1; next }
        in_peer && /^# Name:/ { name=$3; next }
        in_peer && /^PublicKey/ { pub=$3; next }
        in_peer && /^AllowedIPs/ { ip=$0; sub(/^[^=]*=[ \t]*/, "", ip); next }
        in_peer && /^\[/ { flush(); next }
        END { flush() }
    ' /data/other/wg/wg0.conf)
    printf '{"ok":true,"peers":[%s]}' "$PEERS"
    ;;

# ============ WG 健康检查（并发 ping 全部 peer）============
wg_ping_peers)
    out_json
    [ ! -f /data/other/wg/wg0.conf ] && { printf '{"ok":true,"peers":[]}'; exit 0; }
    TMPF="/tmp/_wg_peer_ips.$$"
    PDIR="/tmp/_wg_ping.$$"
    trap "rm -rf $TMPF $PDIR" EXIT
    mkdir -p "$PDIR" 2>/dev/null
    [ -d "$PDIR" ] || err "临时目录创建失败（/tmp 满或只读？）— 未执行 ping，请先释放 /tmp 空间"
    PEERS=""
    awk '
        BEGIN { name=""; ip="" }
        /^\[Peer\]/ { if (ip != "") print name "|" ip; name=""; ip=""; next }
        /^# Name:/ { name=$3; next }
        /^AllowedIPs/ {
            split($3, a, "/")
            split(a[1], b, ",")
            ip = b[1]
            next
        }
        END { if (ip != "") print name "|" ip; print "#WAN2ADMIN_TMP_EOF" }
    ' /data/other/wg/wg0.conf > "$TMPF" 2>/dev/null
    tmp_ok "$TMPF" || err "peer 清单暂存失败（/tmp 满？）— 未执行 ping，请先释放 /tmp 空间"
    # 分批并发 ping（每批最多 20 路），随后按原顺序聚合丢包与 RTT
    _NJOB=0
    while IFS='|' read -r NAME IP; do
        [ -z "$IP" ] && continue
        case "$IP" in
            10.10.0.[0-9]|10.10.0.[0-9][0-9]|10.10.0.[0-9][0-9][0-9]) ;;
            *) continue ;;
        esac
        ping -c 5 -W 1 "$IP" > "$PDIR/$IP" 2>/dev/null &
        _NJOB=$((_NJOB + 1))
        [ "$_NJOB" -ge 20 ] && { wait; _NJOB=0; }
    done < "$TMPF"
    wait
    while IFS='|' read -r NAME IP; do
        [ -z "$IP" ] && continue
        case "$IP" in
            10.10.0.[0-9]|10.10.0.[0-9][0-9]|10.10.0.[0-9][0-9][0-9]) ;;
            *) continue ;;
        esac
        set -- $(awk '
            /packet loss/ {
                for (i = 1; i <= NF; i++)
                    if ($i ~ /^[0-9]+%$/) { loss = $i; sub(/%/, "", loss) }
            }
            /round-trip|rtt/ {
                split($0, p, "= "); split(p[2], t, " "); split(t[1], q, "/")
                mn = q[1]; av = q[2]; mx = q[3]
            }
            END {
                if (loss !~ /^[0-9]+$/) loss = 100
                if (mn !~ /^[0-9.]+$/) mn = 0
                if (av !~ /^[0-9.]+$/) av = 0
                if (mx !~ /^[0-9.]+$/) mx = 0
                print loss, mn, av, mx
            }' "$PDIR/$IP" 2>/dev/null)
        LOSS=${1:-100}; RTT_MIN=${2:-0}; RTT_AVG=${3:-0}; RTT_MAX=${4:-0}
        if [ "$LOSS" -lt 100 ] 2>/dev/null; then
            ALIVE=true
        else
            ALIVE=false
        fi
        NAME_E=$(printf '%s' "${NAME:-unnamed}" | jesc)
        PEERS="${PEERS:+$PEERS,}{\"name\":\"$NAME_E\",\"ip\":\"$IP\",\"alive\":$ALIVE,\"loss_pct\":$LOSS,\"rtt_min_ms\":$RTT_MIN,\"rtt_ms\":$RTT_AVG,\"rtt_max_ms\":$RTT_MAX}"
    done < "$TMPF"
    rm -rf "$TMPF" "$PDIR"
    printf '{"ok":true,"peers":[%s]}' "$PEERS"
    ;;

# ============ WG 从已有 conf 导入 peer ============
wg_import_peer)
    P_into pubkey; PUB=$_PV
    P_into ip;     IP=$_PV
    P_into name;   NAME=$_PV
    P_into psk;    PSK=$_PV
    [ -z "$PUB" ] && err "缺 pubkey"
    _is_b64key "$PUB" || err "pubkey 格式错"
    [ -z "$IP" ] && err "缺 ip"
    _IPA=${IP%%/*}
    case "$IP" in "$_IPA"|"$_IPA/32") ;; *) err "ip 必须形如 10.10.0.X 或 10.10.0.X/32" ;; esac
    case "$_IPA" in 10.10.0.*) ;; *) err "ip 必须形如 10.10.0.X 或 10.10.0.X/32" ;; esac
    _is_ip4 "$_IPA" || err "ip 必须形如 10.10.0.X（X=0-255、禁前导零）"
    IP="${_IPA}/32"
    [ -z "$NAME" ] && NAME="imported"
    _charset_len "$NAME" 'a-zA-Z0-9_-' 1 32 || err "name 只允许字母数字-_（≤32 字符）"
    wg_lock
    grep -q "$PUB" /data/other/wg/wg0.conf 2>/dev/null && err "该 pubkey 已存在于 wg0.conf"
    if [ -x /data/other/wg/wg ]; then
        _SVRK=$(awk 'tolower($0) ~ /privatekey/ { print $NF; exit }' /data/other/wg/wg0.conf 2>/dev/null)
        [ -n "$_SVRK" ] && [ "$PUB" = "$(printf '%s' "$_SVRK" | /data/other/wg/wg pubkey 2>/dev/null)" ] && \
            err "这是服务端自己的公钥（客户端 conf 的 [Peer] 块）— 需要客户端公钥：用客户端 PrivateKey 执行 wg pubkey 得到"
    fi
    _wg_ip_taken "${IP%%/*}" && err "IP ${IP%%/*} 已被现有 peer 或服务端占用"

    PSK_BLOCK=""
    if [ -n "$PSK" ]; then
        _is_b64key "$PSK" || err "psk 格式错"
        PSK_BLOCK="
PresharedKey = $PSK"
    fi

    _apw_snap /data/other/wg/wg0.conf
    cat >> /data/other/wg/wg0.conf <<EOF 2>/dev/null || { _apw_undo; err "wg0.conf 写入失败（磁盘满/只读？）— peer 未导入（半截已回滚）"; }

[Peer]
# Name: $NAME (imported)
PublicKey = $PUB$PSK_BLOCK
AllowedIPs = $IP
PersistentKeepalive = 25
EOF

    /data/other/wg/wg syncconf wg0 /data/other/wg/wg0.conf 2>/dev/null
    out_json
    printf '{"ok":true,"name":"%s","ip":"%s"}' "$NAME" "$IP"
    ;;

# ============ WG 移除 / 添加 PSK ============
wg_toggle_psk)
    P_into pubkey; PUB=$_PV
    P_into op;     ACTION=$_PV
    [ -z "$PUB" ] && err "缺 pubkey"
    _is_b64key "$PUB" || err "pubkey 格式错"
    case "$ACTION" in add|remove) ;; *) err "op 必须 add 或 remove" ;; esac
    wg_lock
    grep -q "$PUB" /data/other/wg/wg0.conf 2>/dev/null || err "未找到该 peer"

    PSK_VAL=""
    if [ "$ACTION" = "add" ]; then
        PSK_VAL=$(/data/other/wg/wg genpsk 2>/dev/null)
        _is_b64key "$PSK_VAL" || err "wg genpsk 失败（wg 工具缺失或异常）— 未写入任何改动"
    fi

    awk -v target="$PUB" -v op="$ACTION" -v psk="$PSK_VAL" '
        BEGIN { in_match=0 }
        /^\[Peer\]/ { in_match=0; print; next }
        /^PublicKey/ {
            print
            if ($3 == target) {
                in_match = 1
                if (op == "add") print "PresharedKey = " psk
            }
            next
        }
        in_match && /^PresharedKey/ {
            in_match=0; next
        }
        { print }
        END { print "#WAN2ADMIN_TMP_EOF" }
    ' /data/other/wg/wg0.conf > "/data/other/wg/.wg0.new.$$" || {
        rm -f "/data/other/wg/.wg0.new.$$" 2>/dev/null
        err "wg0.conf 重写失败（读写异常）— 配置未动，PSK 未变更"
    }
    _tmp_commit "/data/other/wg/.wg0.new.$$" /data/other/wg/wg0.conf
    case $? in
        0) ;;
        1) err "wg0.conf 写入不完整（磁盘满？）— 配置未动，PSK 未变更" ;;
        2) [ "$ACTION" = "add" ] && err "未能定位该 peer 的 PublicKey 行（conf 或为手编异形）— 未写入任何改动" ;;
        *) err "wg0.conf 落盘失败 — 原配置未动，PSK 未变更" ;;
    esac

    /data/other/wg/wg syncconf wg0 /data/other/wg/wg0.conf 2>/dev/null
    out_json
    if [ "$ACTION" = "add" ]; then
        printf '{"ok":true,"op":"add","psk":"%s","msg":"客户端也需要在 [Peer] 块加 PresharedKey = ...，否则握手会失败"}' "$PSK_VAL"
    else
        printf '{"ok":true,"op":"remove"}'
    fi
    ;;

wg_del_peer)
    P_into pubkey; PUB=$_PV
    [ -z "$PUB" ] && err "缺 pubkey"
    _is_b64key "$PUB" || err "pubkey 格式错"
    wg_lock
    awk -v target="$PUB" '
        BEGIN{skip=0; buf=""}
        /^\[Peer\]/ {
            if (buf != "" && !skip) print buf
            buf=$0; skip=0; next
        }
        /^PublicKey/ && buf!="" {
            if ($3==target) skip=1
            buf=buf"\n"$0; next
        }
        buf != "" { buf=buf"\n"$0; next }
        { print }
        END { if (buf != "" && !skip) print buf; print "#WAN2ADMIN_TMP_EOF" }
    ' /data/other/wg/wg0.conf > "/data/other/wg/.wg0.new.$$" || {
        rm -f "/data/other/wg/.wg0.new.$$" 2>/dev/null
        err "wg0.conf 重写失败（读写异常）— 配置未动，peer 未删除"
    }
    _tmp_commit "/data/other/wg/.wg0.new.$$" /data/other/wg/wg0.conf
    case $? in
        0|2) ;;
        1) err "wg0.conf 写入不完整（磁盘满？）— 配置未动，peer 未删除" ;;
        *) err "wg0.conf 落盘失败 — 原配置未动，peer 未删除" ;;
    esac

    [ -x /data/other/wg/wg ] && /data/other/wg/wg syncconf wg0 /data/other/wg/wg0.conf 2>/dev/null
    ok
    ;;

*) _SEG_HIT=0 ;;
esac; _SEG_RC=$?; [ "$_SEG_HIT" = 1 ] && exit "$_SEG_RC"
_SEG_HIT=1
case "$ACTION" in

# ============ DDNS（dual-ddns.sh） ============
ddns_get)
    _ddns_compute() {
        dual_ddns_cron_on && RUN=true || RUN=false
        ZONE=$(dual_ddns_zone)
        MAINS=$(dual_ddns_mains)
        case "$ZONE" in *[!A-Za-z0-9.-]*|"") ZONE="" ;; esac
        W1=$(wan_status_raw wan);   W1=${W1#*|}; W1=${W1%%|*}
        W2=$(wan_status_raw wan_2); W2=${W2#*|}; W2=${W2%%|*}
        case "$W1" in *[!0-9.]*) W1="" ;; esac
        case "$W2" in *[!0-9.]*) W2="" ;; esac
        FAILOVER=false
        if [ -z "$W1" ] || ! mwan3 status 2>/dev/null | grep -q "interface wan is online"; then
            [ -n "$W2" ] && FAILOVER=true
        fi
        LAST=$(tail -n 1 /tmp/dual-ddns.log 2>/dev/null | jesc)
        DOMJSON=""
        _one() {
            NAME="$1"; ROLE="$2"
            CNAME=false
            IP=""
            if [ -f "/tmp/dual-ddns/cname.${NAME}" ]; then
                CNAME=true
            else
                case "$ROLE" in
                    wan1) _SF=/tmp/dual-ddns/if_wan.ip ;;
                    wan2) _SF=/tmp/dual-ddns/if_wan2.ip ;;
                    *)    _SF=/tmp/dual-ddns/main.ip ;;
                esac
                if [ -f "$_SF" ]; then
                    read -r IP < "$_SF" 2>/dev/null || IP=""
                else
                    read -r IP < "/tmp/dual-ddns/${NAME}.ip" 2>/dev/null || IP=""
                fi
                case "$IP" in *[!0-9.]*) IP="" ;; esac
            fi
            [ -n "$DOMJSON" ] && DOMJSON="$DOMJSON,"
            DOMJSON="$DOMJSON{\"name\":\"$NAME\",\"role\":\"$ROLE\",\"ip\":\"$IP\",\"cname\":$CNAME}"
        }
        if [ -n "$ZONE" ]; then
            _one "wan1.${ZONE}" wan1
            _one "wan2.${ZONE}" wan2
        fi
        for NAME in $MAINS; do
            printf '%s\n' "$NAME" | grep -qE '^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$' || continue
            _one "$NAME" main
        done
        _DD_INST=false
        [ -x /data/usr/optimize/dual-ddns.sh ] && _DD_INST=true
        printf '{"installed":%s,"running":%s,"cron":%s,"interval":60,"wan_ip":"%s","wan2_ip":"%s","provider":"cloudflare","failover":%s,"ipv4":true,"ipv6":false,"domains":[%s],"last_log":"%s","script":"/data/usr/optimize/dual-ddns.sh"}' \
            "$_DD_INST" "$RUN" "$RUN" "$W1" "$W2" "$FAILOVER" "$DOMJSON" "$LAST"
    }
    swr_serve ddns_get.json 15 _ddns_compute "ddns_get"
    ;;

# 添加跟随主线路的域名并触发更新
ddns_domain_add)
    P_into domain; DOM=$_PV
    [ -z "$DOM" ] && err "缺 domain"
    _has_nl "$DOM" && err "domain 格式错"
    NORM=$(dual_norm_domain "$DOM") || err "domain 格式错"
    [ -f "$DUAL_DDNS" ] || err "dual-ddns.sh 不存在"
    ddns_lock
    ZONE=$(dual_ddns_zone)
    MAINS=$(dual_ddns_mains)
    case "$NORM" in
        "wan1.${ZONE}"|"wan2.${ZONE}") err "这条由对应 WAN 口固定更新" ;;
    esac
    for n in $MAINS; do
        [ "$n" = "$NORM" ] && err "域名已在跟随列表"
    done
    set -- $MAINS
    [ "$#" -ge 20 ] && err "跟随域名最多 20 条"
    if [ -n "$MAINS" ]; then NEW="$MAINS $NORM"; else NEW="$NORM"; fi
    dual_ddns_write_mains "$NEW"
    dual_ddns_run
    swr_invalidate ddns_get.json
    out_json
    printf '{"ok":true,"domain":"%s"}' "$(printf '%s' "$NORM" | jesc)"
    ;;

# 从跟随列表移除（不删 Cloudflare 已有记录，wan1/wan2 固定保留）
ddns_domain_del)
    P_into domain; DOM=$_PV
    [ -z "$DOM" ] && err "缺 domain"
    _has_nl "$DOM" && err "domain 格式错"
    NORM=$(dual_norm_domain "$DOM") || err "domain 格式错"
    [ -f "$DUAL_DDNS" ] || err "dual-ddns.sh 不存在"
    ddns_lock
    ZONE=$(dual_ddns_zone)
    case "$NORM" in
        "wan1.${ZONE}"|"wan2.${ZONE}") err "WAN 口域名是固定的，不能从这里删" ;;
    esac
    MAINS=$(dual_ddns_mains)
    NEW=""
    FOUND=0
    for n in $MAINS; do
        if [ "$n" = "$NORM" ]; then
            FOUND=1
            continue
        fi
        NEW="$NEW $n"
    done
    NEW=${NEW# }
    [ "$FOUND" = 1 ] || err "不在跟随列表"
    [ -n "$NEW" ] || err "至少留一个跟随主线路的域名"
    dual_ddns_write_mains "$NEW"
    swr_invalidate ddns_get.json
    ok
    ;;

ddns_set_enable)
    err "dual-ddns 只更新 IPv4，没有这项开关"
    ;;

ddns_view_cfg)
    out_json
    # 脱敏 TOKEN/SECRET/PASSWORD/PASSWD/KEY/AUTH 变量赋值行
    C=$(awk '
        NR > 220 { exit }
        /^[A-Za-z_][A-Za-z0-9_]*=/ {
            name = $0; sub(/=.*/, "", name)
            if (toupper(name) ~ /TOKEN|SECRET|PASSWORD|PASSWD|KEY|AUTH/) {
                print name "=[REDACTED]"; next
            }
        }
        { print }
    ' "$DUAL_DDNS" 2>/dev/null | jesc)
    printf '{"conf":"%s","redacted":true}' "$C"
    ;;

ddns_restart)
    [ -x "$DUAL_DDNS" ] || err "dual-ddns.sh 不存在"
    dual_ddns_run
    swr_invalidate ddns_get.json
    ok
    ;;

*) _SEG_HIT=0 ;;
esac; _SEG_RC=$?; [ "$_SEG_HIT" = 1 ] && exit "$_SEG_RC"
_SEG_HIT=1
case "$ACTION" in

# ============ ShellCrash ============
crash_get)
    _crash_get_compute() {
    _crash_dir_into
    SHELLCRASH_DIR=$_CDIR
    SHELLCRASH_CFG=$SHELLCRASH_DIR/configs/ShellCrash.cfg
    SHELLCRASH_PROV=$SHELLCRASH_DIR/configs/providers.cfg
    INSTALLED=false
    [ -x "$SHELLCRASH_DIR/start.sh" ] && INSTALLED=true
    set -- $(pgrep -f CrashCore 2>/dev/null); PID=${1:-}
    [ -n "$PID" ] && RUN=true || RUN=false
    SUB_COUNT=0
    [ -f "$SHELLCRASH_PROV" ] && SUB_COUNT=$(grep -cE '^[^#].*[[:space:]]https?://' "$SHELLCRASH_PROV" 2>/dev/null)
    _is_num "$SUB_COUNT" || SUB_COUNT=0
    AUTOSTART=false
    [ "$(uci -q get firewall.ShellCrash.enabled 2>/dev/null)" = "1" ] && AUTOSTART=true
    NGX_PROXY=false
    [ -f /etc/nginx/conf.d/7777.conf ] && grep -q '/clash/' /etc/nginx/conf.d/7777.conf 2>/dev/null && NGX_PROXY=true
    CDIR_ESC=$(_jesc_inline "$SHELLCRASH_DIR")
    CFG="$SHELLCRASH_CFG"; [ -f "$CFG" ] || CFG=/dev/null
    awk -F'=' -v inst="$INSTALLED" -v cdir="$CDIR_ESC" -v run="$RUN" -v pid="$PID" -v subs="$SUB_COUNT" -v auto="$AUTOSTART" -v ngx="$NGX_PROXY" '
        function clean(s) {
            s = substr(s, index(s, "=") + 1)
            gsub(/['\''"]/, "", s)
            gsub(/\\/, "\\\\", s)
            gsub(/\r/, "", s); gsub(/\t/, "\\t", s)
            gsub(/[\001-\010\013\014\016-\037]/, "?", s)
            return s
        }
        $1 == "redir_mod"      { mode = clean($0) }
        $1 == "dns_mod"        { dns  = clean($0) }
        $1 == "rule_link"      { rule = clean($0) }
        ($1 == "provider_temp_singbox" || $1 == "provider_temp_clash") && prov == "" { prov = clean($0) }
        $1 == "hostdir"        { hp = clean($0) }
        $1 == "db_port"        { dbp = clean($0) }
        $1 == "mix_port"       { mp = clean($0) }
        $1 == "redir_port"     { rp = clean($0) }
        $1 == "dns_port"       { dp = clean($0) }
        $1 == "tproxy_port"    { tp = clean($0) }
        $1 == "ipv6_redir"     { v6 = clean($0) }
        $1 == "cn_ip_route"    { cn = clean($0) }
        $1 == "quic_rj"        { quic = clean($0) }
        $1 == "common_ports"   { cports = clean($0) }
        $1 == "skip_cert"      { scert = clean($0) }
        $1 == "macfilter_type" { mft = clean($0) }
        $1 == "dns_fallback"   { dfb = clean($0) }
        $1 == "crashcore"      { core = clean($0) }
        $1 == "release_type"   { rtype = clean($0) }
        $1 == "Url"            { suburl = clean($0) }
        END {
            printf "{\"installed\":%s,\"crash_dir\":\"%s\",\"running\":%s,\"pid\":\"%s\",\"mode\":\"%s\",\"dns_mode\":\"%s\",\"rule_link\":\"%s\",\"provider\":\"%s\",\"hostdir\":\"%s\",\"sub_count\":%d,\"db_port\":\"%s\",\"mix_port\":\"%s\",\"redir_port\":\"%s\",\"dns_port\":\"%s\",\"tproxy_port\":\"%s\",\"ipv6_redir\":\"%s\",\"cn_ip_route\":\"%s\",\"quic_rj\":\"%s\",\"common_ports\":\"%s\",\"skip_cert\":\"%s\",\"macfilter_type\":\"%s\",\"dns_fallback\":\"%s\",\"crashcore\":\"%s\",\"release_type\":\"%s\",\"sub_url\":\"%s\",\"autostart\":%s,\"nginx_proxy\":%s}", \
                inst, cdir, run, pid, mode, dns, rule, prov, hp, subs + 0, \
                dbp, mp, rp, dp, tp, v6, cn, quic, cports, scert, mft, dfb, core, rtype, suburl, auto, ngx
        }
    ' "$CFG" 2>/dev/null
    }
    swr_serve crash_get.json 10 _crash_get_compute "crash_get"
    ;;

crash_action)
    _crash_dir_into
    SHELLCRASH_DIR=$_CDIR
    P_into act; ACT=$_PV
    case "$ACT" in
        start|stop|restart) ;;
        *) err "未知操作" ;;
    esac
    OUT=""
    if [ -x "$SHELLCRASH_DIR/start.sh" ]; then
        OUT=$("$SHELLCRASH_DIR/start.sh" "$ACT" 2>&1)
    else
        OUT="ShellCrash start.sh 不存在"
    fi
    swr_invalidate crash_get.json
    swr_invalidate dashboard.json
    out_json
    printf '{"ok":true,"output":"%s"}' "$(printf '%s\n' "$OUT" | jesc_n 50)"
    ;;

# 订阅列表（providers.cfg 格式：<name> <url>）
crash_subs_list)
    _crash_dir_into
    SHELLCRASH_PROV="$_CDIR/configs/providers.cfg"
    out_json
    SUBS=""
    if [ -f "$SHELLCRASH_PROV" ]; then
        SUBS=$(awk '
            /^[[:space:]]*#/ { next }
            NF >= 2 && $2 ~ /^https?:\/\// {
                if (NR_REAL > 0) printf ","
                NR_REAL++
                name=$1; url=$2
                gsub(/[\001-\037]/, "", name); gsub(/[\001-\037]/, "", url)
                gsub(/\\/, "\\\\", name); gsub(/"/, "\\\"", name)
                gsub(/\\/, "\\\\", url);  gsub(/"/, "\\\"", url)
                printf "{\"name\":\"%s\",\"url\":\"%s\"}", name, url
            }
        ' "$SHELLCRASH_PROV" 2>/dev/null)
    fi
    printf '{"subs":[%s],"path":"%s"}' "$SUBS" "$(_jesc_inline "$SHELLCRASH_PROV")"
    ;;

crash_sub_add)
    _crash_dir_into
    SHELLCRASH_PROV="$_CDIR/configs/providers.cfg"
    P_into name; NAME=$_PV
    P_into url;  URL=$_PV
    [ -z "$NAME" ] || [ -z "$URL" ] && err "name 和 url 都要填"
    _charset_len "$NAME" 'a-zA-Z0-9_-' 1 32 || err "name 只允许字母数字-_（≤32 字符）"
    _has_nl "$URL" && err "url 格式错（仅 http/https，且不含空白或危险字符）"
    printf '%s\n' "$URL" | grep -qE '^https?://[a-zA-Z0-9._~:/?#@!$&'"'"'()*+,;=%-]+$' || err "url 格式错（仅 http/https，且不含空白或危险字符）"
    [ ! -d "$(dirname "$SHELLCRASH_PROV")" ] && err "ShellCrash 配置目录不存在"
    [ -f "$SHELLCRASH_PROV" ] && T_NAME="$NAME" awk 'BEGIN { t = ENVIRON["T_NAME"] } $1 == t { f = 1; exit } END { exit f ? 0 : 1 }' "$SHELLCRASH_PROV" && err "name 已存在，请换一个"
    _apw_snap "$SHELLCRASH_PROV"
    _nl_guard "$SHELLCRASH_PROV"
    echo "$NAME $URL" >> "$SHELLCRASH_PROV" || {
        _apw_undo
        err "providers.cfg 写入失败（磁盘满？）— 配置未动，订阅未添加"
    }
    swr_invalidate crash_get.json
    out_json
    printf '{"ok":true,"name":"%s"}' "$NAME"
    ;;

crash_sub_del)
    _crash_dir_into
    SHELLCRASH_CFG_DIR="$_CDIR/configs"
    SHELLCRASH_PROV="$SHELLCRASH_CFG_DIR/providers.cfg"
    P_into name; NAME=$_PV
    [ -z "$NAME" ] && err "缺 name"
    case "$NAME" in *[[:space:]]*|*[[:cntrl:]]*) err "name 格式错" ;; esac
    [ ${#NAME} -le 128 ] || err "name 过长"
    [ ! -f "$SHELLCRASH_PROV" ] && err "providers.cfg 不存在"
    _PVNEW="$SHELLCRASH_CFG_DIR/.providers.new.$$"
    T_NAME="$NAME" awk 'BEGIN { t = ENVIRON["T_NAME"] } $1 != t { print } END { print "#WAN2ADMIN_TMP_EOF" }' \
        "$SHELLCRASH_PROV" > "$_PVNEW" || {
        rm -f "$_PVNEW" 2>/dev/null
        err "providers.cfg 重写失败（读写异常）— 配置未动，订阅未删除"
    }
    _tmp_commit "$_PVNEW" "$SHELLCRASH_PROV"
    case $? in
        0|2) ;;
        1) err "providers.cfg 写入不完整（磁盘满？）— 配置未动，订阅未删除" ;;
        *) err "providers.cfg 落盘失败 — 原配置未动，订阅未删除" ;;
    esac
    swr_invalidate crash_get.json
    ok
    ;;

# 后台触发订阅更新（task 105 单飞锁 + 日志预创建）
crash_sub_update)
    _crash_dir_into
    SHELLCRASH_DIR=$_CDIR
    [ ! -x "$SHELLCRASH_DIR/task/task.sh" ] && err "task.sh 不存在"
    _bg_task_lock /tmp/_crash_task_105.lock \
        "订阅更新已在进行中，请稍候（可点【查看更新日志】跟进）" \
        /tmp/_crash_update.log \
        "更新日志创建失败（/tmp 满或只读？）— 更新未发起，请先释放 /tmp 空间"
    # 尾随 : 防止 ash 把单命令子壳尾调用优化为 exec（避免提前关闭 fd 9 释放锁）
    ( "$SHELLCRASH_DIR/task/task.sh" 105 9>&- </dev/null >/tmp/_crash_update.log 2>&1; : ) </dev/null >/dev/null 2>&1 &
    out_json
    printf '{"ok":true,"msg":"已发起后台更新，几十秒后生效。可在【日志】里查看","log":"/tmp/_crash_update.log"}'
    ;;

crash_sub_update_log)
    _serve_task_log /tmp/_crash_task_105.lock /tmp/_crash_update.log 50 "(无日志，先点【触发订阅更新】)"
    ;;

crash_mode_set)
    _crash_dir_into
    SHELLCRASH_CFG="$_CDIR/configs/ShellCrash.cfg"
    P_into mode; MODE=$_PV
    case "$MODE" in
        Redir) MODE="Redir模式" ;;
        Mix)   MODE="混合模式" ;;
        Tproxy) MODE="Tproxy模式" ;;
        Tun)   MODE="Tun模式" ;;
        "纯净模式"|"Redir模式"|"混合模式"|"增强模式"|"Tproxy模式"|"Tun模式") ;;
        *) err "mode 必须是 Redir/Mix/Tproxy/Tun 或 纯净模式/混合模式/增强模式/Tun模式" ;;
    esac
    [ ! -f "$SHELLCRASH_CFG" ] && err "ShellCrash.cfg 不存在"
    _crash_cfg_set "$SHELLCRASH_CFG" "redir_mod" "$MODE" || err "ShellCrash.cfg 写入失败（磁盘满或只读？）— 模式未修改"
    swr_invalidate crash_get.json
    out_json
    printf '{"ok":true,"mode":"%s","note":"重启 ShellCrash 后生效"}' "$(_jesc_inline "$MODE")"
    ;;

crash_ruleset_list)
    _crash_dir_into
    SHELLCRASH_CFG=$_CDIR/configs/ShellCrash.cfg
    SHELLCRASH_RULES=$_CDIR/configs/clash_providers.list
    out_json
    _CFG_F="$SHELLCRASH_CFG";   [ -f "$_CFG_F" ]   || _CFG_F=/dev/null
    _RULES_F="$SHELLCRASH_RULES"; [ -f "$_RULES_F" ] || _RULES_F=/dev/null
    awk '
        BEGIN { ORS=""; cur = ""; curdone = 0; list = ""; n = 0 }
        FILENAME == ARGV[1] {
            if (curdone) next
            split($0, kv, "=")
            if (kv[1] == "provider_temp_singbox" || kv[1] == "provider_temp_clash") {
                cur = kv[2]
                gsub(/['\''"]/, "", cur)
                curdone = 1
            }
            next
        }
        /^[[:space:]]*#/ { next }
        NF >= 2 {
            name = $1; file = $2
            gsub(/[\001-\037]/, "", name); gsub(/[\001-\037]/, "", file)
            gsub(/\\/, "\\\\", name); gsub(/"/, "\\\"", name)
            gsub(/\\/, "\\\\", file); gsub(/"/, "\\\"", file)
            if (n > 0) list = list ","
            list = list "{\"name\":\"" name "\",\"file\":\"" file "\"}"
            n++
        }
        END {
            gsub(/[\001-\037]/, "", cur)
            gsub(/\\/, "\\\\", cur); gsub(/"/, "\\\"", cur)
            printf "{\"current\":\"%s\",\"rulesets\":[%s]}", cur, list
        }
    ' "$_CFG_F" "$_RULES_F" 2>/dev/null
    ;;

crash_ruleset_set)
    _crash_dir_into
    SHELLCRASH_CFG=$_CDIR/configs/ShellCrash.cfg
    SHELLCRASH_RULES=$_CDIR/configs/clash_providers.list
    P_into file; FILE=$_PV
    [ -z "$FILE" ] && err "缺 file"
    _is_cfgfile "$FILE" || err "file 格式错"
    awk -v f="$FILE" '$2 == f { found=1 } END { exit !found }' "$SHELLCRASH_RULES" 2>/dev/null || err "该规则集不在列表里"
    [ ! -f "$SHELLCRASH_CFG" ] && err "ShellCrash.cfg 不存在"
    for key in provider_temp_singbox provider_temp_clash; do
        _crash_cfg_set "$SHELLCRASH_CFG" "$key" "$FILE" || err "配置落盘失败 — ${key} 未修改"
    done
    swr_invalidate crash_get.json
    out_json
    printf '{"ok":true,"file":"%s","note":"重启 ShellCrash 后生效"}' "$FILE"
    ;;

crash_versions)
    _crash_dir_into
    SHELLCRASH_CFG=$_CDIR/configs/ShellCrash.cfg
    out_json
    INFO=$(awk -F'=' '
        function val(   i, v) {
            i = index($0, "="); v = i ? substr($0, i + 1) : ""
            gsub(/['\''"]/, "", v)
            gsub(/[\001-\037]/, "", v)
            gsub(/\\/, "\\\\", v)
            return v
        }
        $1=="crashcore"        { core=val() }
        $1=="core_v"           { core_v=val() }
        $1=="cn_mini_v"        { cn_mini=val() }
        $1=="china_ip_list_v"  { cn_ip=val() }
        $1=="china_ipv6_list_v"{ cn_ip6=val() }
        $1=="geosite_v"        { gs=val() }
        $1=="geoip_cn_v"       { gi=val() }
        $1=="geosite_cn_v"     { gsc=val() }
        $1=="mix_port"         { mp=val() }
        $1=="dns_port"         { dp=val() }
        $1=="redir_port"       { rp=val() }
        $1=="tproxy_port"      { tp=val() }
        $1=="db_port"          { db=val() }
        $1=="task_push"        { tk=val() }
        $1=="external_ui_url"  { eui=val() }
        END {
            printf "%s\001%s\001%s\001%s\001%s\001%s\001%s\001%s\001%s\001%s\001%s\001%s\001%s\001%s\001%s",
                core, core_v, cn_mini, cn_ip, cn_ip6, gs, gi, gsc, mp, dp, rp, tp, db, tk, eui
        }
    ' "$SHELLCRASH_CFG" 2>/dev/null)
    oldIFS=$IFS; IFS=$(printf '\001')
    set -f; set -- $INFO; set +f
    IFS=$oldIFS
    CRASH_CORE=$1; CRASH_CORE_V=$2; CRASH_CN_MINI=$3; CRASH_CN_IP=$4; CRASH_CN_IP6=$5
    CRASH_GS=$6;   CRASH_GI=$7;     CRASH_GSC=$8;     CRASH_MP=$9;    CRASH_DP=${10}
    CRASH_RP=${11};CRASH_TP=${12};  CRASH_DB=${13};   CRASH_TK=${14}; CRASH_EUI=${15}

    ALL_CRON_TASKS=$(crontab -l 2>/dev/null | awk 'BEGIN{ORS=""}
        /ShellCrash.*task\.sh/ {
            if (++m > 1) print ","
            tid = "?"
            for (i=1; i<=NF; i++) {
                if ($i ~ /task\.sh$/ && i+1 <= NF && $(i+1) ~ /^[0-9]+$/) { tid = $(i+1); break }
            }
            cron = $1" "$2" "$3" "$4" "$5
            gsub(/\\/, "\\\\", cron); gsub(/"/, "\\\"", cron)
            gsub(/[\001-\037]/, "", cron)
            cmt = ""
            for (i=1; i<=NF; i++) {
                if (substr($i,1,1) == "#") {
                    cmt = substr($0, index($0,"#")+1)
                    break
                }
            }
            gsub(/\\/, "\\\\", cmt); gsub(/"/, "\\\"", cmt)
            gsub(/\t/, "\\t", cmt); gsub(/\r/, "\\r", cmt)
            gsub(/[\001-\037]/, "", cmt)
            printf "{\"task_id\":\"%s\",\"cron\":\"%s\",\"comment\":\"%s\"}", tid, cron, cmt
        }
    ')

    printf '{"core":"%s","core_v":"%s","db":{"cn_mini":"%s","cn_ip":"%s","cn_ipv6":"%s","geosite":"%s","geoip_cn":"%s","geosite_cn":"%s"},"ports":{"mix":"%s","dns":"%s","redir":"%s","tproxy":"%s","db":"%s"},"task_push":"%s","external_ui_url":"%s","cron_tasks":[%s]}' \
        "${CRASH_CORE:-?}" "${CRASH_CORE_V:-?}" \
        "${CRASH_CN_MINI:-}" "${CRASH_CN_IP:-}" "${CRASH_CN_IP6:-}" "${CRASH_GS:-}" "${CRASH_GI:-}" "${CRASH_GSC:-}" \
        "${CRASH_MP:-}" "${CRASH_DP:-}" "${CRASH_RP:-}" "${CRASH_TP:-}" "${CRASH_DB:-}" \
        "${CRASH_TK:-}" "${CRASH_EUI:-}" "$ALL_CRON_TASKS"
    ;;

# 后台执行 ShellCrash 预定义任务（白名单排除重启路由器的 122）
crash_run_task)
    _crash_dir_into
    SHELLCRASH_DIR=$_CDIR
    P_into task_id; TID=$_PV
    case "$TID" in
        104|105|107|111|112|113|121) ;;
        106) ;;
        *) err "task_id 不在允许列表（104/105/106/107/111/112/113/121）" ;;
    esac
    [ ! -x "$SHELLCRASH_DIR/task/task.sh" ] && err "task.sh 不存在"
    LOG=/tmp/_crash_task_${TID}.log
    _bg_task_lock "/tmp/_crash_task_${TID}.lock" \
        "任务 $TID 已在运行中，请等它跑完（可点【任务日志】跟进）" \
        "$LOG" \
        "任务日志创建失败（/tmp 满或只读？）— 任务未发起，请先释放 /tmp 空间"
    ( "$SHELLCRASH_DIR/task/task.sh" "$TID" 9>&- </dev/null >"$LOG" 2>&1; : ) </dev/null >/dev/null 2>&1 &
    out_json
    printf '{"ok":true,"task_id":"%s","log":"%s","msg":"已发起后台执行，可点【日志】查看"}' "$TID" "$LOG"
    ;;

crash_task_log)
    P_into task_id; TID=$_PV
    case "$TID" in
        104|105|106|107|111|112|113|121) ;;
        *) err "task_id 非法" ;;
    esac
    _serve_task_log "/tmp/_crash_task_${TID}.lock" "/tmp/_crash_task_${TID}.log" 50 "(无日志)"
    ;;

# 添加 cron 定时任务（校验 5 字段值域、归一化前导零并 flock 串行化写入）
crash_cron_add)
    P_into task_id; TID=$_PV
    P_into cron;    CRON=$_PV
    P_into desc;    DESC=$_PV
    case "$TID" in
        104|105|107|111|112|113) ;;
        *) err "task_id 不允许（仅 104/105/107/111/112/113）" ;;
    esac
    _has_nl "$CRON" && err "cron 格式错（如 0 6 * * *）"
    printf '%s\n' "$CRON" | grep -qE '^[0-9*/,-]{1,20}[[:space:]]+[0-9*/,-]{1,20}[[:space:]]+[0-9*/,-]{1,20}[[:space:]]+[0-9*/,-]{1,20}[[:space:]]+[0-9*/,-]{1,20}$' || err "cron 格式错（如 0 6 * * *）"
    set -f; set -- $CRON; set +f; CRON="$1 $2 $3 $4 $5"
    _cron_field "$1" 0 59 || err "cron 分钟字段非法（0-59；busybox 越界会回绕成每分钟执行）"
    _cron_field "$2" 0 23 || err "cron 小时字段非法（0-23）"
    _cron_field "$3" 1 31 || err "cron 日字段非法（1-31）"
    _cron_field "$4" 1 12 || err "cron 月字段非法（1-12）"
    _cron_field "$5" 0 6  || err "cron 周字段非法（0-6；busybox 不支持 7 作周日，请用 0）"
    _cron_zn "$1"; _CZ1=$_CZN
    _cron_zn "$2"; _CZ2=$_CZN
    _cron_zn "$3"; _CZ3=$_CZN
    _cron_zn "$4"; _CZ4=$_CZN
    _cron_zn "$5"; _CZ5=$_CZN
    CRON="$_CZ1 $_CZ2 $_CZ3 $_CZ4 $_CZ5"
    [ -n "$DESC" ] && ! _charset_len "$DESC" 'a-zA-Z0-9_ (),.:-' 1 80 && err "desc 仅允许英数 / 空格 / (),.:-（≤80）"
    DESC=$(printf '%s' "$DESC" | tr -d '\n\r%\\' | cut -c1-80)
    [ -z "$DESC" ] && DESC="task $TID"
    _crash_dir_into
    LINE="$CRON $_CDIR/task/task.sh $TID #$DESC"
    LOCK=/tmp/wan2admin_crontab.lock
    flock -w 5 "$LOCK" sh -c '
        set -e
        SNAP=$(mktemp /tmp/.cron.snap.XXXXXX) || exit 2
        if [ -f /etc/crontabs/root ]; then
            cat /etc/crontabs/root > "$SNAP" 2>/dev/null || { rm -f "$SNAP"; exit 5; }
        fi
        if awk -v cron="'"$CRON"'" -v tid="'"$TID"'" "
            function zn(s,  zo, zi, zc, zt) {
                zo = \"\"; zt = \"\"
                for (zi = 1; zi <= length(s); zi++) {
                    zc = substr(s, zi, 1)
                    if (zc >= \"0\" && zc <= \"9\") { zt = zt zc; continue }
                    if (zt != \"\") { sub(/^0+/, \"\", zt); if (zt == \"\") zt = \"0\"; zo = zo zt; zt = \"\" }
                    zo = zo zc
                }
                if (zt != \"\") { sub(/^0+/, \"\", zt); if (zt == \"\") zt = \"0\"; zo = zo zt }
                return zo
            }
            BEGIN { cn = zn(cron) }
            { c5 = zn(\$1) \" \" zn(\$2) \" \" zn(\$3) \" \" zn(\$4) \" \" zn(\$5)
              t=\"\"
              for (i=6; i<NF; i++) if (\$i ~ /task\.sh\$/) { t=\$(i+1); break }
              if (c5 == cn && t == tid) found=1 }
            END { exit !found }
        " "$SNAP"; then
            rm -f "$SNAP"
            echo DUPE >&2
            exit 3
        fi
        [ -s "$SNAP" ] && [ -n "$(tail -c 1 "$SNAP")" ] && echo >> "$SNAP" || :
        echo "'"$LINE"'" >> "$SNAP"
        _T=/etc/crontabs/.root.new.$$
        cat "$SNAP" > "$_T" 2>/dev/null || { rm -f "$SNAP" "$_T"; exit 5; }
        cmp -s "$SNAP" "$_T" || { rm -f "$SNAP" "$_T"; exit 5; }
        chmod 600 "$_T" 2>/dev/null || :
        mv "$_T" /etc/crontabs/root || { rm -f "$SNAP" "$_T"; exit 5; }
        rm -f "$SNAP"
    '
    case "$?" in
        0) ;;
        3) err "同 cron 同 task 已存在" ;;
        5) err "crontab 写入失败（磁盘满？）— 原表未动，任务未添加" ;;
        *) err "crontab 操作失败" ;;
    esac
    /etc/init.d/cron restart >/dev/null 2>&1 &
    out_json
    printf '{"ok":true,"line":"%s"}' "$(printf '%s' "$LINE" | jesc)"
    ;;

crash_cron_del)
    P_into task_id; TID=$_PV
    P_into cron;    CRON=$_PV
    case "$TID" in
        104|105|106|107|111|112|113|121) ;;
        *) err "task_id 不允许（仅 104/105/106/107/111/112/113/121）" ;;
    esac
    _has_nl "$CRON" && err "cron 格式错"
    printf '%s\n' "$CRON" | grep -qE '^[0-9*/,-]{1,20}[[:space:]]+[0-9*/,-]{1,20}[[:space:]]+[0-9*/,-]{1,20}[[:space:]]+[0-9*/,-]{1,20}[[:space:]]+[0-9*/,-]{1,20}$' || err "cron 格式错"
    set -f; set -- $CRON; set +f; CRON="$1 $2 $3 $4 $5"
    LOCK=/tmp/wan2admin_crontab.lock
    flock -w 5 "$LOCK" sh -c '
        set -e
        SNAP=$(mktemp /tmp/.cron.snap.XXXXXX) || exit 2
        ORIG=$(mktemp /tmp/.cron.snap.XXXXXX) || { rm -f "$SNAP"; exit 2; }
        if [ -f /etc/crontabs/root ]; then
            cat /etc/crontabs/root > "$ORIG" 2>/dev/null || { rm -f "$SNAP" "$ORIG"; exit 5; }
        fi
        awk -v cron="'"$CRON"'" -v tid="'"$TID"'" "
            function zn(s,  zo, zi, zc, zt) {
                zo = \"\"; zt = \"\"
                for (zi = 1; zi <= length(s); zi++) {
                    zc = substr(s, zi, 1)
                    if (zc >= \"0\" && zc <= \"9\") { zt = zt zc; continue }
                    if (zt != \"\") { sub(/^0+/, \"\", zt); if (zt == \"\") zt = \"0\"; zo = zo zt; zt = \"\" }
                    zo = zo zc
                }
                if (zt != \"\") { sub(/^0+/, \"\", zt); if (zt == \"\") zt = \"0\"; zo = zo zt }
                return zo
            }
            BEGIN { cn = zn(cron) }
            { c5 = zn(\$1) \" \" zn(\$2) \" \" zn(\$3) \" \" zn(\$4) \" \" zn(\$5)
              t=\"\"
              for (i=6; i<NF; i++) if (\$i ~ /task\.sh\$/) { t=\$(i+1); break }
              if (c5 == cn && t == tid) next
              print }
            END { print \"#WAN2ADMIN_TMP_EOF\" }
        " "$ORIG" > "$SNAP"
        _SNSZ=$(wc -c < "$SNAP" 2>/dev/null) || { rm -f "$SNAP" "$ORIG"; exit 5; }
        case "$_SNSZ" in ""|*[!0-9]*) rm -f "$SNAP" "$ORIG"; exit 5 ;; esac
        if [ "$_SNSZ" -eq 19 ]; then
            [ "$(cat "$SNAP" 2>/dev/null)" = "#WAN2ADMIN_TMP_EOF" ] || { rm -f "$SNAP" "$ORIG"; exit 5; }
        elif [ "$_SNSZ" -gt 19 ]; then
            [ "$(tail -c 20 "$SNAP" 2>/dev/null)" = "$(printf "\n%s" "#WAN2ADMIN_TMP_EOF")" ] || { rm -f "$SNAP" "$ORIG"; exit 5; }
        else
            rm -f "$SNAP" "$ORIG"; exit 5
        fi
        dd if=/dev/null of="$SNAP" bs=1 seek=$((_SNSZ - 19)) 2>/dev/null || { rm -f "$SNAP" "$ORIG"; exit 5; }
        if cmp -s "$SNAP" "$ORIG"; then rm -f "$SNAP" "$ORIG"; exit 4; fi
        _T=/etc/crontabs/.root.new.$$
        cat "$SNAP" > "$_T" 2>/dev/null || { rm -f "$SNAP" "$ORIG" "$_T"; exit 5; }
        cmp -s "$SNAP" "$_T" || { rm -f "$SNAP" "$ORIG" "$_T"; exit 5; }
        chmod 600 "$_T" 2>/dev/null || :
        mv "$_T" /etc/crontabs/root || { rm -f "$SNAP" "$ORIG" "$_T"; exit 5; }
        rm -f "$SNAP" "$ORIG"
    '
    case "$?" in
        0) /etc/init.d/cron restart >/dev/null 2>&1 & ;;
        4) ;;
        5) err "crontab 写入失败（磁盘满？）— 原表未动，任务未删除" ;;
        *) err "crontab 操作失败" ;;
    esac
    ok
    ;;

# 转发 ShellCrash 本地 Clash API（白名单 GET 路径）
crash_proxy_get)
    P_into path; PATH_=$_PV
    case "$PATH_" in
        /proxies|/traffic|/memory|/version|/connections|/providers/proxies) ;;
        *) err "path 不在白名单" ;;
    esac
    PORT=$(_crash_db_port)
    [ "$PORT" = "0" ] && err "db_port 格式/范围错"
    out_json
    case "$PATH_" in
        /memory|/traffic|/connections)
            _crash_capi 2 "http://127.0.0.1:${PORT}${PATH_}" | awk 'NR==1 { print; exit }'
            ;;
        *)
            _crash_capi 5 "http://127.0.0.1:${PORT}${PATH_}"
            ;;
    esac
    ;;

# 切换 Selector group 的当前节点
crash_proxy_select)
    P_into group; GROUP=$_PV
    P_into node;  NODE=$_PV
    [ -z "$GROUP" ] || [ -z "$NODE" ] && err "缺 group 或 node"
    _node_clean "$GROUP" || err "group 含非法字符"
    _node_clean "$NODE"  || err "node 含非法字符"
    [ "${#GROUP}" -gt 64 ] && err "group 名过长"
    [ "${#NODE}"  -gt 64 ] && err "node 名过长"
    PORT=$(_crash_db_port)
    [ "$PORT" = "0" ] && err "db_port 异常"
    GROUP_ENC=$(_url_enc "$GROUP")
    out_json
    NODE_ESC=$(printf '%s' "$NODE" | jesc)
    RESP=$(_crash_capi 5 -o /dev/null -w '%{http_code}' \
        -X PUT "http://127.0.0.1:${PORT}/proxies/${GROUP_ENC}" \
        -H 'Content-Type: application/json' \
        --data "{\"name\":\"${NODE_ESC}\"}")
    case "$RESP" in
        204|200) printf '{"ok":true,"group":"%s","node":"%s"}' "$(printf '%s' "$GROUP" | jesc)" "$NODE_ESC" ;;
        404)     err "group 或 node 不存在" ;;
        401)     err "Clash API 鉴权失败 — cfg 的 secret 与运行中核心不一致？重启内核后重试" ;;
        *)       err "切换失败 HTTP ${RESP:-0}" ;;
    esac
    ;;

# 单节点延迟测试（固定使用 gstatic generate_204）
crash_proxy_delay)
    P_into node; NODE=$_PV
    [ -z "$NODE" ] && err "缺 node"
    _node_clean "$NODE" || err "node 含非法字符"
    [ "${#NODE}" -gt 64 ] && err "node 名过长"
    PORT=$(_crash_db_port)
    [ "$PORT" = "0" ] && err "db_port 异常"
    NODE_ENC=$(_url_enc "$NODE")
    TEST_URL='http://www.gstatic.com/generate_204'
    out_json
    RAW=$(_crash_capi 8 "http://127.0.0.1:${PORT}/proxies/${NODE_ENC}/delay?timeout=5000&url=${TEST_URL}")
    [ -z "$RAW" ] && err "API 不可达"
    PARSED=$(printf '%s' "$RAW" | awk '
        !hit && match($0, /"delay":[ ]*[0-9]+/) {
            v = substr($0, RSTART, RLENGTH); sub(/.*:[ ]*/, "", v)
            print "D" v; hit = 1; exit
        }
        !m && match($0, /"message":"[^"]*"/) {
            m = substr($0, RSTART + 11, RLENGTH - 12)
        }
        END {
            if (!hit) {
                m = substr(m, 1, 100)
                gsub(/\\/, "\\\\", m); gsub(/"/, "\\\"", m)
                gsub(/\r/, "\\r", m); gsub(/\t/, "\\t", m)
                print "M" m
            }
        }')
    NODE_ESC=$(printf '%s' "$NODE" | jesc)
    case "$PARSED" in
        D*) printf '{"ok":true,"node":"%s","delay_ms":%s}' "$NODE_ESC" "${PARSED#D}" ;;
        *)  MSG=${PARSED#M}
            printf '{"ok":false,"node":"%s","error":"%s"}' "$NODE_ESC" "${MSG:-超时/不可达}" ;;
    esac
    ;;

crash_view_cfg)
    _crash_dir_into
    SHELLCRASH_CFG="$_CDIR/configs/ShellCrash.cfg"
    out_json
    P_into reveal; REVEAL=$_PV
    if [ "$REVEAL" = "YES_SHOW_SECRETS" ]; then
        C=$(cat "$SHELLCRASH_CFG" 2>/dev/null | jesc)
    else
        C=$(_crash_cfg_redacted "$SHELLCRASH_CFG")
    fi
    printf '{"conf":"%s","redacted":%s}' "$C" "$([ "$REVEAL" = "YES_SHOW_SECRETS" ] && echo false || echo true)"
    ;;

crash_install)
    P_into source;       SRC=$_PV
    P_into install_dir;  DIR=$_PV
    P_into release_type; RTYPE=$_PV
    case "$SRC" in
        jsdelivr|"") BASE_URL="https://testingcf.jsdelivr.net/gh/juewuy/ShellCrash" ;;
        ghproxy)     BASE_URL="https://gh-proxy.com/https://raw.githubusercontent.com/juewuy/ShellCrash" ;;
        github)      BASE_URL="https://raw.githubusercontent.com/juewuy/ShellCrash" ;;
        *) err "source 必须是 jsdelivr / ghproxy / github" ;;
    esac
    case "$RTYPE" in
        master|"") RTYPE="master" ;;
        stable|dev) ;;
        *) err "release_type 必须是 master / stable / dev" ;;
    esac
    if [ -z "$DIR" ]; then
        [ -d /data/other_vol ] && DIR="/data/other_vol/ShellCrash" || DIR="/data/ShellCrash"
    fi
    case "$DIR" in
        /data/other_vol/ShellCrash|/data/ShellCrash) ;;
        *) err "install_dir 仅允许 /data/other_vol/ShellCrash 或 /data/ShellCrash" ;;
    esac
    mkdir -p "$(dirname "$DIR")" 2>/dev/null || err "无法创建父目录"
    [ -w "$(dirname "$DIR")" ] || err "目标分区不可写: $(dirname "$DIR")"

    _bg_task_lock /tmp/_crash_install.lock \
        "ShellCrash 正在安装中，请等待完成" \
        /tmp/_crash_install.log \
        "无法创建安装日志（/tmp 满？）"

    URL_FULL="${BASE_URL}"
    case "$SRC" in
        jsdelivr|"") URL_FULL="${BASE_URL}@${RTYPE}" ;;
        *)           URL_FULL="${BASE_URL}/${RTYPE}" ;;
    esac
    (
        set -e
        exec 9>&-
        echo "[1/4] 下载 ShellCrash (${URL_FULL})..."
        rm -f /tmp/ShellCrash.tar.gz
        if command -v curl >/dev/null 2>&1; then
            curl -fsSL --connect-timeout 10 --max-time 60 -o /tmp/ShellCrash.tar.gz "${URL_FULL}/ShellCrash.tar.gz"
            VER_TXT=$(curl -fsSL --connect-timeout 5 --max-time 15 "${URL_FULL}/version" 2>/dev/null || true)
        else
            wget -q -T 30 -O /tmp/ShellCrash.tar.gz "${URL_FULL}/ShellCrash.tar.gz"
            VER_TXT=$(wget -q -T 10 -O - "${URL_FULL}/version" 2>/dev/null || true)
        fi
        echo "[2/4] 解压到 ${DIR}..."
        mkdir -p "$DIR"
        tar -zxf /tmp/ShellCrash.tar.gz -C "$DIR" || tar -zxf /tmp/ShellCrash.tar.gz --no-same-owner -C "$DIR"
        [ -s "$DIR/init.sh" ] || { echo "ERROR: 解压后缺少 init.sh"; exit 1; }
        echo "[3/4] 非交互初始化..."
        export CRASHDIR="$DIR"
        my_alias="crash"
        url="$URL_FULL"
        release_type="$RTYPE"
        language="chs"
        version="${VER_TXT:-unknown}"
        . "$DIR/init.sh"
        CFG="$DIR/configs/ShellCrash.cfg"
        for kv in "crashcore=meta" "redir_mod=混合模式" "dns_mod=mix" "db_port=9999" "mix_port=7890" "redir_port=7892" "dns_port=1053" "userguide=1"; do
            k=${kv%%=*}
            grep -q "^${k}=" "$CFG" 2>/dev/null || echo "$kv" >> "$CFG"
        done
        rm -f /tmp/ShellCrash.tar.gz
        echo "[4/4] 拉取默认 Meta 内核 (task 111)..."
        if [ -x "$DIR/task/task.sh" ]; then
            "$DIR/task/task.sh" 111 || echo "提示: 内核拉取未完成，安装后可在【更新与定时】点【更新内核】"
        fi
        echo "✅ ShellCrash 安装完成！目录: $DIR"
    ) </dev/null >/tmp/_crash_install.log 2>&1 &
    swr_invalidate crash_get.json
    swr_invalidate dashboard.json
    out_json
    printf '{"ok":true,"install_dir":"%s","msg":"已开始后台安装 ShellCrash"}' "$DIR"
    ;;

crash_install_log)
    _serve_task_log /tmp/_crash_install.lock /tmp/_crash_install.log 80 "(暂无安装日志)"
    ;;

crash_uninstall)
    P_into confirm; CONFIRM=$_PV
    [ "$CONFIRM" = "YES_UNINSTALL_CRASH" ] || err "缺少确认 token"
    _crash_dir_into
    SHELLCRASH_DIR=$_CDIR
    case "$SHELLCRASH_DIR" in
        /data/other_vol/ShellCrash|/data/ShellCrash|/etc/ShellCrash|/usr/share/ShellCrash) ;;
        *) err "拒绝卸载未知路径: $SHELLCRASH_DIR" ;;
    esac
    [ -x "$SHELLCRASH_DIR/start.sh" ] && "$SHELLCRASH_DIR/start.sh" stop >/dev/null 2>&1 || true
    if uci -q get firewall.ShellCrash.path >/dev/null 2>&1; then
        uci delete firewall.ShellCrash 2>/dev/null || true
        uci commit firewall >/dev/null 2>&1 || true
    fi
    rm -f /data/shellcrash_init.sh /etc/init.d/shellcrash 2>/dev/null || true
    if [ -f /etc/profile ] && grep -q "CRASHDIR=" /etc/profile 2>/dev/null; then
        awk '!/CRASHDIR=|alias crash=/' /etc/profile > /tmp/.profile.sc.$$ 2>/dev/null && \
            [ -s /tmp/.profile.sc.$$ ] && mv /tmp/.profile.sc.$$ /etc/profile || rm -f /tmp/.profile.sc.$$
    fi
    rm -rf "$SHELLCRASH_DIR"
    swr_invalidate crash_get.json
    swr_invalidate dashboard.json
    out_json
    printf '{"ok":true,"msg":"ShellCrash 已停止并卸载"}'
    ;;

crash_fw_set)
    _crash_dir_into
    SHELLCRASH_DIR=$_CDIR
    SHELLCRASH_CFG=$SHELLCRASH_DIR/configs/ShellCrash.cfg
    [ -f "$SHELLCRASH_CFG" ] || err "ShellCrash.cfg 不存在"

    _FW_UPDATES=""
    _fw_add() { _FW_UPDATES="${_FW_UPDATES}${_FW_UPDATES:+|}$1=$2"; }

    P_into redir_mod; V=$_PV
    if [ -n "$V" ]; then
        case "$V" in
            Redir) V="Redir模式" ;; Mix) V="混合模式" ;; Tproxy) V="Tproxy模式" ;; Tun) V="Tun模式" ;;
            "纯净模式"|"Redir模式"|"混合模式"|"增强模式"|"Tproxy模式"|"Tun模式") ;;
            *) err "redir_mod 非法" ;;
        esac
        _fw_add redir_mod "$V"
    fi

    P_into dns_mod; V=$_PV
    if [ -n "$V" ]; then
        case "$V" in redir_host|fake-ip|mix|route) ;; *) err "dns_mod 必须是 redir_host/fake-ip/mix/route" ;; esac
        _fw_add dns_mod "$V"
    fi

    for _bk in ipv6_redir cn_ip_route quic_rj common_ports skip_cert; do
        P_into "$_bk"; V=$_PV
        if [ -n "$V" ]; then
            case "$V" in ON|OFF|已开启|未开启) ;; *) err "$_bk 必须是 ON 或 OFF" ;; esac
            _fw_add "$_bk" "$V"
        fi
    done

    P_into macfilter_type; V=$_PV
    if [ -n "$V" ]; then
        case "$V" in "黑名单"|"白名单") ;; *) err "macfilter_type 必须是 黑名单 或 白名单" ;; esac
        _fw_add macfilter_type "$V"
    fi

    P_into crashcore; V=$_PV
    if [ -n "$V" ]; then
        case "$V" in meta|mihomo|singbox|singboxr|clash|clashpre) ;; *) err "crashcore 不受支持" ;; esac
        _fw_add crashcore "$V"
    fi

    P_into release_type; V=$_PV
    if [ -n "$V" ]; then
        case "$V" in master|stable|dev) ;; *) err "release_type 必须是 master/stable/dev" ;; esac
        _fw_add release_type "$V"
    fi

    for _pk in mix_port redir_port db_port dns_port tproxy_port; do
        P_into "$_pk"; V=$_PV
        if [ -n "$V" ]; then
            _is_num "$V" && [ "${#V}" -le 5 ] && [ "$V" -ge 1 ] && [ "$V" -le 65535 ] || err "$_pk 端口范围 1-65535"
            _psn_ztrim "$V"; V=$_PZ
            _fw_add "$_pk" "$V"
        fi
    done

    P_into dns_fallback; V=$_PV
    if [ -n "$V" ]; then
        _has_nl "$V" && err "dns_fallback 不能含换行"
        printf '%s\n' "$V" | grep -qE '^[a-zA-Z0-9._~:/?#&=+,; -]{3,256}$' || err "dns_fallback 含非法字符"
        _fw_add dns_fallback "'$V'"
    fi

    P_into secret; V=$_PV
    if [ -n "$V" ]; then
        [ "$V" = "__CLEAR__" ] && _fw_add secret "" || {
            case "$V" in *[!A-Za-z0-9_.+/=~:@-]*) err "secret 仅允许安全字符" ;; esac
            [ "${#V}" -le 128 ] || err "secret 过长"
            _fw_add secret "$V"
        }
    fi

    P_into hostdir; V=$_PV
    if [ -n "$V" ]; then
        _has_nl "$V" && err "hostdir 非法"
        printf '%s\n' "$V" | grep -qE '^:[0-9]{2,5}(/[A-Za-z0-9_./-]*)?$|^/[A-Za-z0-9_./-]+$' || err "hostdir 格式错（如 :9999/ui 或 /clash/ui）"
        _fw_add hostdir "$V"
    fi

    [ -n "$_FW_UPDATES" ] || err "未提交任何修改项"

    _oldIFS=$IFS; IFS='|'
    for _pair in $_FW_UPDATES; do
        _k=${_pair%%=*}; _v=${_pair#*=}
        _crash_cfg_set "$SHELLCRASH_CFG" "$_k" "$_v" || { IFS=$_oldIFS; err "写入 ${_k} 失败（磁盘满？）"; }
    done
    IFS=$_oldIFS

    P_into restart; RESTART=$_PV
    if [ "$RESTART" = "1" ] && [ -x "$SHELLCRASH_DIR/start.sh" ]; then
        ( "$SHELLCRASH_DIR/start.sh" restart >/dev/null 2>&1 ) </dev/null >/dev/null 2>&1 &
    fi
    swr_invalidate crash_get.json
    swr_invalidate dashboard.json
    out_json
    printf '{"ok":true,"restarted":%s,"msg":"配置已保存%s"}' \
        "$([ "$RESTART" = "1" ] && echo true || echo false)" \
        "$([ "$RESTART" = "1" ] && echo '，正在后台重启内核' || echo '，重启内核后生效')"
    ;;

crash_mac_get)
    _crash_dir_into
    MAC_F="$_CDIR/configs/mac"
    CFG_F="$_CDIR/configs/ShellCrash.cfg"
    out_json
    MFT=$(awk -F'=' '$1=="macfilter_type"{v=$2; gsub(/['\''"\r\t ]/,"",v); print v; exit}' "$CFG_F" 2>/dev/null)
    [ -z "$MFT" ] && MFT="黑名单"
    MACS=""
    if [ -f "$MAC_F" ]; then
        MACS=$(awk '
            /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
            { m = toupper($1); if (m ~ /^[0-9A-F]{2}(:[0-9A-F]{2}){5}$/) { if (c++) printf ","; printf "\"%s\"", m } }
        ' "$MAC_F" 2>/dev/null)
    fi
    printf '{"macfilter_type":"%s","macs":[%s]}' "$(_jesc_inline "$MFT")" "$MACS"
    ;;

crash_mac_set)
    _crash_dir_into
    SHELLCRASH_DIR=$_CDIR
    MAC_F="$SHELLCRASH_DIR/configs/mac"
    CFG_F="$SHELLCRASH_DIR/configs/ShellCrash.cfg"
    [ -d "$SHELLCRASH_DIR/configs" ] || err "ShellCrash 配置目录不存在"
    P_into macfilter_type; MFT=$_PV
    if [ -n "$MFT" ]; then
        case "$MFT" in "黑名单"|"白名单") ;; *) err "macfilter_type 必须是 黑名单 或 白名单" ;; esac
    fi
    P_into macs; RAW_MACS=$_PV
    _MACTMP="$SHELLCRASH_DIR/configs/.mac.new.$$"
    : > "$_MACTMP" 2>/dev/null || err "无法写 mac 临时文件"
    _oldIFS=$IFS; IFS=',
 '
    for _m in $RAW_MACS; do
        [ -z "$_m" ] && continue
        _mu=$(printf '%s' "$_m" | tr 'a-f' 'A-F')
        _is_mac "$_mu" || { IFS=$_oldIFS; rm -f "$_MACTMP"; err "MAC 格式错: $_m"; }
        printf '%s\n' "$_mu" >> "$_MACTMP"
    done
    IFS=$_oldIFS
    mv -f "$_MACTMP" "$MAC_F" || { rm -f "$_MACTMP"; err "mac 文件落盘失败"; }
    if [ -n "$MFT" ] && [ -f "$CFG_F" ]; then
        _crash_cfg_set "$CFG_F" "macfilter_type" "$MFT" || err "macfilter_type 写入失败"
    fi
    swr_invalidate crash_get.json
    out_json
    printf '{"ok":true,"msg":"MAC 过滤列表已保存，重启 ShellCrash 后生效"}'
    ;;

crash_file_get)
    _crash_dir_into
    SHELLCRASH_DIR=$_CDIR
    P_into target; TARGET=$_PV
    case "$TARGET" in
        rules)   FPATH="$SHELLCRASH_DIR/yamls/rules.yaml" ;;
        user)    FPATH="$SHELLCRASH_DIR/yamls/user.yaml" ;;
        proxies) FPATH="$SHELLCRASH_DIR/yamls/proxies.yaml" ;;
        cfg)     FPATH="$SHELLCRASH_DIR/configs/ShellCrash.cfg" ;;
        *) err "target 必须是 rules / user / proxies / cfg" ;;
    esac
    out_json
    if [ -f "$FPATH" ]; then
        if [ "$TARGET" = "cfg" ]; then
            C=$(_crash_cfg_redacted "$FPATH")
        else
            C=$(head -c 200000 "$FPATH" 2>/dev/null | jesc)
        fi
        SZ=$(wc -c < "$FPATH" 2>/dev/null || echo 0)
    else
        C=""; SZ=0
    fi
    printf '{"ok":true,"target":"%s","path":"%s","size":%d,"content":"%s"}' \
        "$TARGET" "$(_jesc_inline "$FPATH")" "${SZ:-0}" "$C"
    ;;

crash_file_save)
    _crash_dir_into
    SHELLCRASH_DIR=$_CDIR
    P_into target; TARGET=$_PV
    P_into preset; PRESET=$_PV
    case "$TARGET" in
        rules)   FPATH="$SHELLCRASH_DIR/yamls/rules.yaml" ;;
        user)    FPATH="$SHELLCRASH_DIR/yamls/user.yaml" ;;
        proxies) FPATH="$SHELLCRASH_DIR/yamls/proxies.yaml" ;;
        *) err "仅允许保存 rules / user / proxies（cfg 请通过参数表单修改）" ;;
    esac
    mkdir -p "$(dirname "$FPATH")" 2>/dev/null || err "目录创建失败"
    [ -f "$FPATH" ] && cp "$FPATH" "${FPATH}.bak" 2>/dev/null || true

    if [ "$PRESET" = "block_public_dns" ] && [ "$TARGET" = "rules" ]; then
        if grep -q "8\.8\.8\.8/32" "$FPATH" 2>/dev/null; then
            out_json
            printf '{"ok":true,"msg":"rules.yaml 已包含公共 DNS 屏蔽规则，无需重复添加"}'
            exit 0
        fi
        _FTMP="$(dirname "$FPATH")/.sc_file.tmp.$$"
        cat > "$_FTMP" <<'DNSEOF'
# 阻止客户端硬编码公共 DoH/DNS 超时回落到路由器 :53（保留 1.1.1.1 作上游回退）
- IP-CIDR,8.8.8.8/32,REJECT,no-resolve
- IP-CIDR,8.8.4.4/32,REJECT,no-resolve
- IP-CIDR,9.9.9.9/32,REJECT,no-resolve
- IP-CIDR,149.112.112.112/32,REJECT,no-resolve
- IP-CIDR,208.67.222.222/32,REJECT,no-resolve
- IP-CIDR,208.67.220.220/32,REJECT,no-resolve
- IP-CIDR,94.140.14.14/32,REJECT,no-resolve
- IP-CIDR,94.140.15.15/32,REJECT,no-resolve
DNSEOF
        [ -f "$FPATH" ] && cat "$FPATH" >> "$_FTMP" 2>/dev/null
        mv -f "$_FTMP" "$FPATH" || { rm -f "$_FTMP"; err "写入 rules.yaml 失败"; }
        out_json
        printf '{"ok":true,"msg":"已添加公共 DNS REJECT 规则（已备份原文件为 rules.yaml.bak），重启内核生效"}'
        exit 0
    fi

    P_into content; CONTENT=$_PV
    [ "${#CONTENT}" -le 240000 ] || err "内容超过 240KB 限制"
    _FTMP="$(dirname "$FPATH")/.sc_file.tmp.$$"
    printf '%s\n' "$CONTENT" > "$_FTMP" 2>/dev/null || { rm -f "$_FTMP"; err "临时文件写入失败（磁盘满？）"; }
    chmod 600 "$_FTMP" 2>/dev/null || true
    mv -f "$_FTMP" "$FPATH" || { rm -f "$_FTMP"; err "落盘失败"; }
    SZ=$(wc -c < "$FPATH" 2>/dev/null || echo 0)
    out_json
    printf '{"ok":true,"size":%d,"msg":"已保存到 %s（已备份 .bak），重启内核后生效"}' "${SZ:-0}" "$(_jesc_inline "$FPATH")"
    ;;

crash_set_url)
    _crash_dir_into
    SHELLCRASH_DIR=$_CDIR
    SHELLCRASH_CFG="$SHELLCRASH_DIR/configs/ShellCrash.cfg"
    [ -f "$SHELLCRASH_CFG" ] || err "ShellCrash.cfg 不存在"
    P_into url; URL=$_PV
    [ -z "$URL" ] && err "url 不能为空"
    _has_nl "$URL" && err "url 格式错"
    printf '%s\n' "$URL" | grep -qE '^https?://[a-zA-Z0-9._~:/?#@!$&'"'"'()*+,;=%-]+$' || err "url 格式错（仅 http/https 且不含空白）"
    _crash_cfg_set "$SHELLCRASH_CFG" "Url" "'$URL'" || err "写入 Url 失败"
    P_into fetch; FETCH=$_PV
    if [ "$FETCH" = "1" ] && [ -x "$SHELLCRASH_DIR/task/task.sh" ]; then
        _CRLOCK=/tmp/_crash_task_105.lock
        exec 9>>"$_CRLOCK" 2>/dev/null
        if flock -n 9; then
            echo "$$" >&9 2>/dev/null
            touch /tmp/_crash_update.log 2>/dev/null
            ( "$SHELLCRASH_DIR/start.sh" get_core_config 9>&- </dev/null >/tmp/_crash_update.log 2>&1; \
              "$SHELLCRASH_DIR/start.sh" restart 9>&- </dev/null >>/tmp/_crash_update.log 2>&1; : ) </dev/null >/dev/null 2>&1 &
        fi
    fi
    swr_invalidate crash_get.json
    out_json
    printf '{"ok":true,"msg":"主订阅链接已保存%s"}' "$([ "$FETCH" = "1" ] && echo '，正在后台拉取配置并重启' || echo '')"
    ;;

crash_core_logs)
    out_json
    if [ -f /tmp/ShellCrash/ShellCrash.log ]; then
        L=$(tail -120 /tmp/ShellCrash/ShellCrash.log 2>/dev/null | jesc)
    else
        L=$(tail -200 /tmp/messages 2>/dev/null | grep -iE 'ShellCrash|CrashCore|mihomo|sing-box' | tail -100 | jesc)
        [ -z "$L" ] && L="(暂无 CrashCore 运行日志)"
    fi
    printf '{"log":"%s"}' "$L"
    ;;

*) _SEG_HIT=0 ;;
esac; _SEG_RC=$?; [ "$_SEG_HIT" = 1 ] && exit "$_SEG_RC"
_SEG_HIT=1
case "$ACTION" in

# ============ 小米中枢网关 Tier-2 runc 拆包省资源模块 ============
mihub_status)
    out_json
    RUNC_MGR="/data/usr/optimize/central-runc.sh"
    ROOTFS="/data/other/central_rootfs"
    VER_FILE="/data/other/central_rootfs.version"
    DISABLE_FLAG="/data/usr/optimize/.disable-runc-central"

    SUPPORTED=false
    { [ -x /data/docker/runc ] || [ -f /etc/init.d/mi_docker ] || [ -d /data/central ]; } && SUPPORTED=true
    BOUND=false
    [ "$(uci -q get miio_ot.ot.bound 2>/dev/null)" = "1" ] && BOUND=true
    SCRIPTS_OK=false
    [ -x "$RUNC_MGR" ] && SCRIPTS_OK=true
    DISABLED=false
    [ -f "$DISABLE_FLAG" ] && DISABLED=true
    ROOTFS_READY=false
    [ -x "$ROOTFS/bin/busybox" ] && ROOTFS_READY=true
    HOOKS_MOUNTED=false
    grep -q " /usr/bin/central_software_pack.sh " /proc/mounts 2>/dev/null && \
        grep -q " /usr/bin/miot_centralctld_hook.sh " /proc/mounts 2>/dev/null && HOOKS_MOUNTED=true
    BOOT_HOOK=false
    grep -q "central-runc\.sh" /data/auto_start.sh 2>/dev/null && BOOT_HOOK=true
    NGX_MIHUB=false
    [ -f /etc/nginx/conf.d/7777.conf ] && grep -q 'mihub' /etc/nginx/conf.d/7777.conf 2>/dev/null && NGX_MIHUB=true

    RUNC_RUN=false
    if [ -x /data/docker/runc ]; then
        /data/docker/runc --root /tmp/runc_state state miot_central 2>/dev/null | grep -q '"running"' && RUNC_RUN=true
    fi

    set -- $(pidof dockerd 2>/dev/null); DK_PID=${1:-}
    set -- $(pidof containerd 2>/dev/null); CT_PID=${1:-}
    DK_RUN=false; [ -n "$DK_PID" ] && DK_RUN=true
    CT_RUN=false; [ -n "$CT_PID" ] && CT_RUN=true
    DK_CONT=false
    [ -S /var/run/docker.sock ] && /data/docker/docker ps 2>/dev/null | grep -qsw miot_central && DK_CONT=true

    DK_RSS=0; CT_RSS=0
    [ -n "$DK_PID" ] && DK_RSS=$(awk '/^VmRSS:/{print $2; exit}' "/proc/$DK_PID/status" 2>/dev/null)
    [ -n "$CT_PID" ] && CT_RSS=$(awk '/^VmRSS:/{print $2; exit}' "/proc/$CT_PID/status" 2>/dev/null)
    _is_num "$DK_RSS" || DK_RSS=0
    _is_num "$CT_RSS" || CT_RSS=0

    read -r VER < "$VER_FILE" 2>/dev/null || VER=""
    [ -z "$VER" ] && VER="unknown"

    ROLE="secondary"
    ACTIVE_IP=""
    if [ "$RUNC_RUN" = "true" ] && [ -x /data/docker/runc ]; then
        if /data/docker/runc --root /tmp/runc_state exec miot_central busybox ps </dev/null 2>/dev/null | grep -v secondary | grep -q "/usr/sbin/nginx -c"; then
            ROLE="primary"
            ACTIVE_IP="127.0.0.1"
        fi
    fi
    if [ -z "$ACTIVE_IP" ]; then
        ACTIVE_IP=$(netstat -nt 2>/dev/null | awk '$5 ~ /:18883$/ && $6 == "ESTABLISHED" { sub(/:.*/, "", $5); print $5; exit }')
    fi
    [ -z "$ACTIVE_IP" ] && [ -r /tmp/mihub_last_primary_ip ] && read -r ACTIVE_IP < /tmp/mihub_last_primary_ip 2>/dev/null
    case "$ACTIVE_IP" in *[!0-9.]*|"") ACTIVE_IP="127.0.0.1" ;; esac

    MODE="stopped"
    if [ "$RUNC_RUN" = "true" ]; then
        MODE="runc"
    elif [ "$DK_CONT" = "true" ] || [ "$DK_RUN" = "true" ]; then
        MODE="docker"
    elif [ "$SUPPORTED" = "false" ]; then
        MODE="unsupported"
    fi

    printf '{"ok":true,"supported":%s,"bound":%s,"scripts_installed":%s,"disabled":%s,"rootfs_ready":%s,"hooks_mounted":%s,"boot_hook":%s,"nginx_mihub":%s,"mode":"%s","runc_running":%s,"dockerd_running":%s,"containerd_running":%s,"docker_container_running":%s,"dockerd_rss_kb":%d,"containerd_rss_kb":%d,"version":"%s","role":"%s","active_ip":"%s"}' \
        "$SUPPORTED" "$BOUND" "$SCRIPTS_OK" "$DISABLED" "$ROOTFS_READY" "$HOOKS_MOUNTED" "$BOOT_HOOK" "$NGX_MIHUB" \
        "$MODE" "$RUNC_RUN" "$DK_RUN" "$CT_RUN" "$DK_CONT" "$DK_RSS" "$CT_RSS" \
        "$(_jesc_inline "$VER")" "$ROLE" "$ACTIVE_IP"
    ;;

mihub_action)
    P_into act; ACT=$_PV
    case "$ACT" in
        enable|rollback|restart|start|stop|sync_rootfs) ;;
        *) err "act 必须是 enable / rollback / restart / start / stop / sync_rootfs" ;;
    esac
    RUNC_MGR="/data/usr/optimize/central-runc.sh"
    [ -x "$RUNC_MGR" ] || err "未安装 central-runc.sh（请先部署/升级面板完整包）"

    _bg_task_lock /tmp/_mihub_action.lock \
        "中枢切换任务正在执行，请稍后查看日志" \
        /tmp/_mihub_action.log \
        "日志创建失败（/tmp 满？）"

    (
        exec 9>&-
        case "$ACT" in
            enable)
                rm -f /data/usr/optimize/.disable-runc-central
                if [ ! -f /data/auto_start.sh ]; then
                    echo "#用于自定义需要开机启动的功能或者命令，会在开机后自动运行" > /data/auto_start.sh
                fi
                if ! grep -q "central-runc\.sh" /data/auto_start.sh 2>/dev/null; then
                    echo "/data/usr/optimize/central-runc.sh boot_ensure >/dev/null 2>&1 & # central-runc" >> /data/auto_start.sh
                    chmod +x /data/auto_start.sh 2>/dev/null || true
                fi
                if ! grep -q "central-runc\.sh" /etc/crontabs/root 2>/dev/null; then
                    echo "*/10 * * * * /data/usr/optimize/central-runc.sh ensure >/dev/null 2>&1" >> /etc/crontabs/root
                    /etc/init.d/cron restart >/dev/null 2>&1 || true
                fi
                "$RUNC_MGR" switch_to_runc
                ;;
            rollback)
                "$RUNC_MGR" rollback_to_docker
                ;;
            restart)
                "$RUNC_MGR" restart
                ;;
            start)
                "$RUNC_MGR" start
                ;;
            stop)
                "$RUNC_MGR" stop
                ;;
            sync_rootfs)
                "$RUNC_MGR" export_from_docker
                ;;
        esac
    ) </dev/null >/tmp/_mihub_action.log 2>&1 &
    swr_invalidate dashboard.json
    out_json
    printf '{"ok":true,"act":"%s","msg":"已发起后台操作，请查看状态与日志"}' "$ACT"
    ;;

mihub_action_log)
    _serve_task_log /tmp/_mihub_action.lock /tmp/_mihub_action.log 80 "(暂无中枢操作日志)"
    ;;

*) _SEG_HIT=0 ;;
esac; _SEG_RC=$?; [ "$_SEG_HIT" = 1 ] && exit "$_SEG_RC"
_SEG_HIT=1
case "$ACTION" in

# ============ 系统信息（只读，不含改密码） ============
sys_health)
    out_json
    # cron 心跳
    if [ -r /tmp/wan2admin_cron.last ]; then
        read -r CRON_LAST < /tmp/wan2admin_cron.last 2>/dev/null
    else
        CRON_LAST=$(stat -c %Y /tmp/wan2admin_seen_devices 2>/dev/null || echo 0)
    fi
    _is_num "$CRON_LAST" || CRON_LAST=0
    CRON_AGE=$((_NOW - CRON_LAST))

    # 单 awk 合并读取 /proc/meminfo 与 /proc/loadavg
    MEM_LOAD=$(awk '
        FILENAME == "/proc/loadavg" { l1=$1; l2=$2; l3=$3; next }
        /^MemTotal:/     { t=$2 }
        /^MemFree:/      { f=$2 }
        /^MemAvailable:/ { a=$2 }
        END {
            if (a == "") a = f
            up = (t > 0) ? int((t-a)*100/t) : 0
            printf "%d %d %d %d %s %s %s", t, f, a, up, l1, l2, l3
        }
    ' /proc/meminfo /proc/loadavg)
    set -- $MEM_LOAD
    MEM_TOTAL=$1; MEM_FREE=$2; MEM_AVAIL=$3; MEM_USED_PCT=$4
    LOAD="$5 $6 $7"

    # 单次 ps + awk 匹配关键服务进程
    SVC_LINE=$(ps w 2>/dev/null | awk '
        /mwan3track/ && !/awk/ { m=1 }
        /wireguard-go/ && !/awk/ { w=1 }
        /CrashCore/ && !/awk/ { c=1 }
        /uhttpd.*7777/ && !/awk/ { u=1 }
        END { printf "%d %d %d %d", m+0, w+0, c+0, u+0 }
    ')
    set -- $SVC_LINE
    [ "$1" = 1 ] && M=true || M=false
    [ "$2" = 1 ] && W=true || W=false
    [ "$3" = 1 ] && C=true || C=false
    [ "$4" = 1 ] && U=true || U=false
    # DDNS 由 cron 驱动的 dual-ddns 执行，判定口径同 ddns_get 的 running
    dual_ddns_cron_on && D=true || D=false

    # 单次 stat 批量取 /tmp 与 /data/log 下最近 8 个日志文件，过滤换行拆行残片并转义控制字符
    LOG_FILES=$(stat -c '%Y %s %n' /tmp/messages /tmp/*.log /tmp/log/* /data/log/*.log 2>/dev/null | sort -rn | head -8 | awk 'BEGIN{ORS=""}
        !/^[0-9]+ [0-9]+ / { next }
        {
            mt = $1; sz = $2
            n = $0; sub(/^[0-9]+ [0-9]+ /, "", n)
            gsub(/\\/, "\\\\", n); gsub(/"/, "\\\"", n)
            gsub(/[\001-\037]/, "?", n)
            if (emitted++) print ","
            printf "{\"name\":\"%s\",\"size\":%s,\"mtime\":%s}", n, sz, mt
        }
    ' 2>/dev/null)

    # 磁盘热点缓存 60s；过期时通过 swr_refresh（flock -n）单飞后台刷新
    HOT_CACHE=/tmp/wan2admin_du_cache.json
    if [ -f "$HOT_CACHE" ]; then
        HOT_MTIME=$(stat -c %Y "$HOT_CACHE" 2>/dev/null)
        HOT_AGE=$((_NOW - ${HOT_MTIME:-0}))
    else
        HOT_AGE=999999
    fi
    if [ "$HOT_AGE" -gt 60 ]; then
        _du_compute() {
            du -sk /data/other_vol/* /data/other/* 2>/dev/null | sort -rn | head -5 | \
                awk 'BEGIN{ORS=""; print "["}
                    !/^[0-9]+[ \t]/ { next }
                    emitted++ { print "," }
                    { p=$0; sub(/^[0-9]+[ \t]+/,"",p); gsub(/\\/,"\\\\",p); gsub(/"/,"\\\"",p); gsub(/[\001-\037]/,"?",p); printf "{\"path\":\"%s\",\"kb\":%s}", p, $1 }
                    END { print "]" }
                '
        }
        swr_refresh "$HOT_CACHE" _du_compute "du_hotspots"
    fi
    HOT=$(cat "$HOT_CACHE" 2>/dev/null)
    [ -z "$HOT" ] && HOT="[]"

    printf '{"cron_last_run":%d,"cron_age_sec":%d,"mem_free_kb":%d,"mem":{"total_kb":%s,"avail_kb":%s,"used_pct":%s},"svc":{"mwan3":%s,"wg":%s,"ddns":%s,"crash":%s,"panel":%s},"loadavg":"%s","logs":[%s],"hot":%s}' \
        "$CRON_LAST" "$CRON_AGE" "${MEM_FREE:-0}" "${MEM_TOTAL:-0}" "${MEM_AVAIL:-0}" "${MEM_USED_PCT:-0}" "$M" "$W" "$D" "$C" "$U" "$LOAD" "$LOG_FILES" "$HOT"
    ;;

sys_info)
    out_json
    UNAME=$(uname -a)
    UPTIME_S=$(uptime)
    # 单 awk 提取型号与固件版本（从首个 '=' 后截取并去单引号，避免值含 '=' 时截断）
    _REL=$(awk -F'=' '
        /DESCRIPTION/ { d = substr($0, index($0, "=") + 1); gsub(/'\''/, "", d) }
        /REVISION/    { r = substr($0, index($0, "=") + 1); gsub(/'\''/, "", r) }
        END { printf "%s|%s", d, r }
    ' /etc/openwrt_release 2>/dev/null)
    MODEL=${_REL%%|*}
    FW=${_REL#*|}
    _W1=$(wan_status_raw wan);   TMP=${_W1#*|}; W1_IP=${TMP%%|*}
    _W2=$(wan_status_raw wan_2); TMP=${_W2#*|}; W2_IP=${TMP%%|*}
    DISK=$(df -h | head -10)
    INFO=$(printf '%s\n%s\n%s\n%s\n\n=== WAN ===\nWAN1: %s\nWAN2: %s\n\n=== 磁盘 ===\n%s' \
        "系统: $UNAME" "型号: $MODEL" "运行: $UPTIME_S" "固件: $FW" \
        "$W1_IP" "$W2_IP" "$DISK")
    printf '{"info":"%s"}' "$(printf '%s' "$INFO" | jesc)"
    ;;

*) _SEG_HIT=0 ;;
esac; _SEG_RC=$?; [ "$_SEG_HIT" = 1 ] && exit "$_SEG_RC"
_SEG_HIT=1
case "$ACTION" in

# ============ 流量审计（防盗用） ============
traffic_alert_history)
    out_json
    ALERT_LOG=/tmp/wan2admin_alerts.log
    if [ ! -f "$ALERT_LOG" ]; then
        printf '{"history":[]}'
        exit 0
    fi
    # 最近 50 条；转义主机名/消息与控制字符，跳过异常粘连的 >10 位时间戳行
    HIST=$(tail -50 "$ALERT_LOG" | awk -F'|' '
    function jesc(s,   r) {
        r = s
        gsub(/\\/, "\\\\", r)
        gsub(/"/, "\\\"", r)
        gsub(/\r/, "\\r", r)
        gsub(/\t/, "\\t", r)
        gsub(/[\001-\010\013\014\016-\037]/, "?", r)
        return r
    }
    NR>0 {
        ts=$1; key=jesc($2); lvl=jesc($3); msg=jesc($4)
        if (ts !~ /^[0-9]+$/ || length(ts) > 10) next
        printf "%s{\"ts\":%s,\"key\":\"%s\",\"level\":\"%s\",\"msg\":\"%s\"}", sep, ts, key, lvl, msg
        sep = ","
    }')
    printf '{"history":[%s]}' "$HIST"
    ;;

*) _SEG_HIT=0 ;;
esac; _SEG_RC=$?; [ "$_SEG_HIT" = 1 ] && exit "$_SEG_RC"
_SEG_HIT=1
case "$ACTION" in

# ============ 参数调整 ============
params_get)
    out_json
    # 单次 uci show + awk 读取全部参数；剥离控制字符后以 \001 分隔并禁 glob 拆分
    PARAMS=$(uci show mwan3 2>/dev/null | awk -F'[.=]' '
        { val=$0; sub(/^[^=]+=/, "", val); gsub(/'"'"'/, "", val); gsub(/[\001-\037]/, "", val) }
        $2=="default_rule" && $3=="use_policy" { policy=val }
        $2=="default_rule" && $3=="sticky"     { sticky=val }
        $2=="default_rule" && $3=="timeout"    { timeout=val }
        $2=="wan"   && $3=="bandwidth"         { wan_bw=val }
        $2=="wan_2" && $3=="bandwidth"         { wan2_bw=val }
        END {
            if (policy=="") policy="balanced"
            if (sticky=="1") s="true"; else s="false"
            if (timeout=="") timeout=600
            if (wan_bw=="") wan_bw=1250
            if (wan2_bw=="") wan2_bw=1000
            printf "%s\001%s\001%s\001%s\001%s", policy, s, timeout, wan_bw, wan2_bw
        }
    ')
    oldIFS=$IFS; IFS=$(printf '\001')
    set -f; set -- $PARAMS; set +f
    IFS=$oldIFS
    MWAN3_DEFAULT_POLICY=$1; MWAN3_STICKY=$2; MWAN3_STICKY_TIMEOUT=$3
    MWAN3_WAN_BW=$4; MWAN3_WAN2_BW=$5
    case "$MWAN3_DEFAULT_POLICY" in *[!a-zA-Z0-9_-]*) MWAN3_DEFAULT_POLICY='?' ;; esac
    case "$MWAN3_STICKY" in true|false) ;; *) MWAN3_STICKY=false ;; esac
    case "$MWAN3_STICKY_TIMEOUT" in ''|*[!0-9]*|0?*) MWAN3_STICKY_TIMEOUT=600 ;; esac
    case "$MWAN3_WAN_BW"        in ''|*[!0-9]*|0?*) MWAN3_WAN_BW=1250 ;; esac
    case "$MWAN3_WAN2_BW"       in ''|*[!0-9]*|0?*) MWAN3_WAN2_BW=1000 ;; esac

    # dual-ddns 由 cron 每分钟触发，周期固定 60s（与 ddns_get 一致）
    DDNS_INTERVAL=60
    # 兼容 "ListenPort = X" 和 "ListenPort=X"，只留数字
    WG_LISTEN=$(awk 'tolower($0) ~ /listenport/ { gsub(/[^0-9]/, ""); if (length($0)) { print; exit } }' /data/other/wg/wg0.conf 2>/dev/null)
    _is_num "$WG_LISTEN" || WG_LISTEN=""
    ALERT_MBPS=$(uci -q get wan2admin.alert.mbps_threshold 2>/dev/null)
    ALERT_CONN=$(uci -q get wan2admin.alert.conn_threshold 2>/dev/null)
    case "$ALERT_MBPS" in ''|*[!0-9]*|0?*) ALERT_MBPS=50 ;; esac
    case "$ALERT_CONN" in ''|*[!0-9]*|0?*) ALERT_CONN=200 ;; esac

    printf '{"mwan3":{"default_policy":"%s","sticky":%s,"sticky_timeout":%d,"wan_bandwidth":%d,"wan2_bandwidth":%d},"ddns":{"interval":%d},"wg":{"listen_port":"%s"},"alert":{"mbps":%d,"conn":%d}}' \
        "$MWAN3_DEFAULT_POLICY" "$MWAN3_STICKY" "${MWAN3_STICKY_TIMEOUT:-600}" \
        "${MWAN3_WAN_BW:-1250}" "${MWAN3_WAN2_BW:-1000}" \
        "${DDNS_INTERVAL:-300}" "${WG_LISTEN:-51820}" \
        "${ALERT_MBPS:-50}" "${ALERT_CONN:-200}"
    ;;

params_set)
    P_into key;   KEY=$_PV
    P_into value; VAL=$_PV
    P_into save;  SAVE=$_PV

    # 白名单参数校验；仅 save=1 写入并提交 UCI，试运行保持零副作用
    UCI_KEY=""
    case "$KEY" in
        mwan3.default_policy)
            case "$VAL" in balanced|wan_wanb|wanb_wan|wan_only|wanb_only) ;; *) err "policy 取值非法" ;; esac
            UCI_KEY="mwan3.default_rule.use_policy"
            ;;
        mwan3.sticky)
            case "$VAL" in 0|1) ;; *) err "sticky 须 0 或 1" ;; esac
            UCI_KEY="mwan3.default_rule.sticky"
            ;;
        mwan3.sticky_timeout)
            _is_num "$VAL" || err "timeout 须正整数"
            # ipset timeout 上限 2147483s（(UINT_MAX>>1)/1000），先查长度避免 test 整数溢出
            [ "${#VAL}" -le 10 ] && [ "$VAL" -le 2147483 ] || err "timeout 超上限 2147483 秒（≈24.8 天）— ipset 按毫秒存 32 位，越界会让 mwan3 重启时 sticky 集建不出来"
            UCI_KEY="mwan3.default_rule.timeout"
            ;;
        mwan3.wan_bandwidth)
            _is_num "$VAL" || err "带宽须正整数"
            UCI_KEY="mwan3.wan.bandwidth"
            ;;
        mwan3.wan2_bandwidth)
            _is_num "$VAL" || err "带宽须正整数"
            UCI_KEY="mwan3.wan_2.bandwidth"
            ;;
        alert.mbps)
            _is_num "$VAL" || err "阈值须正整数"
            UCI_KEY="wan2admin.alert.mbps_threshold"
            ;;
        alert.conn)
            _is_num "$VAL" || err "阈值须正整数"
            UCI_KEY="wan2admin.alert.conn_threshold"
            ;;
        *)
            err "未知或不允许修改的参数: $KEY"
            ;;
    esac

    # 禁前导零（避免读侧 printf %d 按八进制解析或报错）
    case "$VAL" in 0?*) err "数值不能带前导零" ;; esac

    if [ "$SAVE" = "1" ]; then
        # 值全等时跳过写盘与服务重启
        if [ "$(uci -q get "$UCI_KEY" 2>/dev/null)" = "$VAL" ]; then
            out_json
            printf '{"ok":true,"saved":true}'
            exit 0
        fi
        case "$KEY" in
            alert.*)
                _ensure_wan2admin_cfg
                uci -q set wan2admin.alert=settings 2>/dev/null ;;
        esac
        # 快照 + commit + 回读与解析校验，防满盘静默丢配置
        _UCFG=wan2admin
        case "$KEY" in mwan3.*) _UCFG=mwan3 ;; esac
        _ucsnap "$_UCFG"
        uci set "$UCI_KEY=$VAL"
        uci commit "$_UCFG" 2>/dev/null
        if [ "$(uci -q get "$UCI_KEY" 2>/dev/null)" != "$VAL" ] || ! uci -q show "$_UCFG" >/dev/null 2>&1; then
            _ucundo "$_UCFG"
            err "保存失败：/etc/config/$_UCFG 提交未落盘（磁盘满或 /etc 只读？）— 已回滚原配置且未重启服务，请释放空间后重试"
        fi
        rm -f "$_UCSNAP_T" 2>/dev/null
        case "$KEY" in
            mwan3.*) mwan3 restart >/dev/null 2>&1 & ;;
            alert.*) swr_invalidate traffic_alerts.json ;;
        esac
    else
        # 清理可能存在的暂存改动，保证 dry-run 零副作用
        case "$KEY" in
            mwan3.*) uci revert mwan3 2>/dev/null ;;
            alert.*) uci revert wan2admin 2>/dev/null ;;
        esac
    fi

    out_json
    printf '{"ok":true,"saved":%s}' "$([ "$SAVE" = "1" ] && echo true || echo false)"
    ;;

*) _SEG_HIT=0 ;;
esac; _SEG_RC=$?; [ "$_SEG_HIT" = 1 ] && exit "$_SEG_RC"
_SEG_HIT=1
case "$ACTION" in

# ============ 固化自动化 ============
# 按 ShellCrash 同款思路：/data 持久脚本 + firewall include + auto_start + cron watchdog
freeze_get)
    out_json
    HAS_STARTUP=false; HAS_FIREWALL=false; HAS_AUTOSTART=false; HAS_CRON=false
    HAS_INIT=false; HAS_SERVICE=false
    [ -x /data/wan2admin_init.sh ] && HAS_STARTUP=true
    FW_PATH=$(uci -q get firewall.wan2admin.path 2>/dev/null)
    FW_ENABLED=$(uci -q get firewall.wan2admin.enabled 2>/dev/null)
    [ "$FW_PATH" = "/data/wan2admin_init.sh" ] && [ "$FW_ENABLED" != "0" ] && HAS_FIREWALL=true
    grep -q "wan2admin_init.sh" /data/auto_start.sh 2>/dev/null && HAS_AUTOSTART=true
    grep -q "wan2admin-cron" /etc/crontabs/root 2>/dev/null && HAS_CRON=true
    # 性能：glob + [ -e ] 替代 ls fork（无匹配时 glob 保持字面量 → -e 假）
    set -- /etc/rc.d/S*wan2admin
    [ -x /etc/init.d/wan2admin ] && [ -e "$1" ] && HAS_INIT=true
    pgrep -f "uhttpd.*(0\.0\.0\.0:7777|127\.0\.0\.1:17777)" >/dev/null 2>&1 && HAS_SERVICE=true

    # 单 awk 提取 /etc/firewall.user 的 4 个遗留规则标志
    HAS_HOMEPODS=false; HAS_BAIDU=false; HAS_BYPASS=false; HAS_LEGACY_WEB=false
    if [ -f /etc/firewall.user ]; then
        set -- $(awk '
            /wan2_homepods/ { hp = 1 }
            /wan2_baidu/ { bd = 1 }
            /shellcrash.*RETURN/ { bp = 1 }
            /wan2admin/ { web = 1 }
            END { printf "%d %d %d %d", hp+0, bd+0, bp+0, web+0 }
        ' /etc/firewall.user 2>/dev/null)
        [ "${1:-0}" = 1 ] && HAS_HOMEPODS=true
        [ "${2:-0}" = 1 ] && HAS_BAIDU=true
        [ "${3:-0}" = 1 ] && HAS_BYPASS=true
        [ "${4:-0}" = 1 ] && HAS_LEGACY_WEB=true
    fi
    set -- $(wc -lc /data/wan2admin_init.sh 2>/dev/null)
    START_LINES=${1:-0}; START_SIZE=${2:-0}
    set -- $(wc -lc /etc/firewall.user 2>/dev/null)
    FIRE_LINES=${1:-0}; FIRE_SIZE=${2:-0}
    CRON_LAST=""
    [ -r /tmp/wan2admin_cron.last ] && read -r CRON_LAST < /tmp/wan2admin_cron.last 2>/dev/null
    _is_num "$CRON_LAST" || CRON_LAST=0
    CRON_AGE=$((_NOW - CRON_LAST))
    FW_PATH_ESC=$(_jesc_inline "$FW_PATH")
    case "$FW_ENABLED" in *[!0-9]*) FW_ENABLED='?' ;; esac
    printf '{"ok":true,"startup_script":%s,"firewall_include":%s,"auto_start":%s,"cron_watchdog":%s,"init_present":%s,"service_running":%s,"cron_last_run":%d,"cron_age_sec":%d,"startup_size":%d,"startup_lines":%d,"firewall_path":"%s","firewall_enabled":"%s","legacy":{"homepods":%s,"baidu":%s,"bypass":%s,"web_panel":%s,"file_size":%d,"file_lines":%d}}' \
        "$HAS_STARTUP" "$HAS_FIREWALL" "$HAS_AUTOSTART" "$HAS_CRON" "$HAS_INIT" "$HAS_SERVICE" \
        "$CRON_LAST" "$CRON_AGE" "$START_SIZE" "$START_LINES" "$FW_PATH_ESC" "$FW_ENABLED" \
        "$HAS_HOMEPODS" "$HAS_BAIDU" "$HAS_BYPASS" "$HAS_LEGACY_WEB" "$FIRE_SIZE" "$FIRE_LINES"
    ;;

freeze_view)
    P_into target; TARGET=$_PV
    [ -z "$TARGET" ] && TARGET=startup
    case "$TARGET" in
        startup)    TITLE="/data/wan2admin_init.sh"; F=/data/wan2admin_init.sh ;;
        firewall)   TITLE="firewall.wan2admin";      F="" ;;
        auto_start) TITLE="/data/auto_start.sh";     F=/data/auto_start.sh ;;
        cron)       TITLE="/etc/crontabs/root";      F=/etc/crontabs/root ;;
        legacy)     TITLE="/etc/firewall.user";      F=/etc/firewall.user ;;
        *) err "未知固化查看目标: $TARGET" ;;
    esac
    if [ -n "$F" ]; then
        [ -r "$F" ] && C=$(jesc < "$F") || C=""
    else
        C=$(uci show firewall.wan2admin 2>/dev/null | jesc)
    fi
    out_json
    printf '{"target":"%s","content":"%s"}' "$(_jesc_inline "$TITLE")" "$C"
    ;;

freeze_apply)
    write_wan2admin_persist_script || err "持久启动器写入失败（/tmp 或 /data 磁盘满？）— /data/wan2admin_init.sh 未改动，固化未完成"

    mkdir -p /data/usr/bin
    if [ ! -f /data/usr/bin/wan2admin-cron.sh ]; then
        if cat > "/data/usr/bin/wan2admin-cron.sh.tmp.$$" <<'CRONEOF'
#!/bin/sh
NOW=$(date +%s)
printf '%s\n' "$NOW" > /tmp/wan2admin_cron.last 2>/dev/null
LAST=$(cat /tmp/wan2admin_persist_check.last 2>/dev/null || echo 0)
if ! pgrep -f "uhttpd.*(0\.0\.0\.0:7777|127\.0\.0\.1:17777)" >/dev/null 2>&1 || \
   [ ! -x /etc/init.d/wan2admin ] || \
   [ "$((NOW - LAST))" -gt 300 ]; then
    [ -x /data/wan2admin_init.sh ] && /data/wan2admin_init.sh check >/dev/null 2>&1
    printf '%s\n' "$NOW" > /tmp/wan2admin_persist_check.last 2>/dev/null
fi
exit 0
CRONEOF
        then
            chmod +x "/data/usr/bin/wan2admin-cron.sh.tmp.$$" 2>/dev/null
            mv "/data/usr/bin/wan2admin-cron.sh.tmp.$$" /data/usr/bin/wan2admin-cron.sh 2>/dev/null
        fi
        rm -f "/data/usr/bin/wan2admin-cron.sh.tmp.$$"
    fi
    [ -x /data/usr/bin/wan2admin-cron.sh ] || chmod +x /data/usr/bin/wan2admin-cron.sh 2>/dev/null || true
    # 验证看门狗脚本已落盘且可执行后再注册 crontab
    [ -x /data/usr/bin/wan2admin-cron.sh ] || err "看门狗脚本写入失败（/data 磁盘满？）— /data/usr/bin/wan2admin-cron.sh 未创建，crontab 未注册，固化未完成"

    mkdir -p /etc/crontabs
    if ! grep -q "wan2admin-cron" /etc/crontabs/root 2>/dev/null; then
        _apw_snap /etc/crontabs/root
        _nl_guard /etc/crontabs/root
        echo "* * * * * /data/usr/bin/wan2admin-cron.sh >/dev/null 2>&1" >> /etc/crontabs/root || {
            _apw_undo
            err "crontab 写入失败（磁盘满？）— 看门狗未注册，固化未完成"
        }
        /etc/init.d/cron restart >/dev/null 2>&1 || true
    fi

    FW_PATH=$(uci -q get firewall.wan2admin.path 2>/dev/null)
    FW_ENABLED=$(uci -q get firewall.wan2admin.enabled 2>/dev/null)
    if [ "$FW_PATH" != "/data/wan2admin_init.sh" ] || [ "$FW_ENABLED" != "1" ]; then
        uci delete firewall.wan2admin 2>/dev/null || true
        uci set firewall.wan2admin=include
        uci set firewall.wan2admin.type="script"
        uci set firewall.wan2admin.path="/data/wan2admin_init.sh"
        uci set firewall.wan2admin.enabled="1"
        if ! _uccommit firewall || [ "$(uci -q get firewall.wan2admin.path 2>/dev/null)" != "/data/wan2admin_init.sh" ]; then
            _ucundo firewall
            err "firewall include 写入失败（磁盘满或 /etc 只读？）— 已回滚 /etc/config/firewall，固化未完成"
        fi
        rm -f "$_UCSNAP_T" 2>/dev/null
    fi

    if [ ! -f /data/auto_start.sh ]; then
        echo "#用于自定义需要开机启动的功能或者命令，会在开机后自动运行" > /data/auto_start.sh
    fi
    if ! grep -q "wan2admin_init.sh" /data/auto_start.sh 2>/dev/null; then
        _apw_snap /data/auto_start.sh
        _nl_guard /data/auto_start.sh
        echo "/data/wan2admin_init.sh check >/dev/null 2>&1 & # wan2admin" >> /data/auto_start.sh || {
            _apw_undo
            err "auto_start.sh 写入失败（磁盘满？）— 开机自启未注册，固化未完成"
        }
    fi
    [ -x /data/auto_start.sh ] || chmod +x /data/auto_start.sh 2>/dev/null || true

    /data/wan2admin_init.sh install >/tmp/wan2admin_freeze_apply.log 2>&1 || true

    HAS_SERVICE=false
    pgrep -f "uhttpd.*(0\.0\.0\.0:7777|127\.0\.0\.1:17777)" >/dev/null 2>&1 && HAS_SERVICE=true
    out_json
    printf '{"ok":true,"msg":"已按 ShellCrash 方式修复固化链路","service_running":%s}' "$HAS_SERVICE"
    ;;

# 固化链路开关。关闭只拆开机自愈，不关当前 :7777。
freeze_set)
    P_into value; VAL=$_PV
    case "$VAL" in
        on|1|true) VAL=on ;;
        off|0|false) VAL=off ;;
        *) err "value 必须是 on 或 off" ;;
    esac
    if [ "$VAL" = "off" ]; then
        mkdir -p /data/usr
        : > /data/usr/wan2admin_persist.off
        if [ -f /data/auto_start.sh ]; then
            TMP=/tmp/wan2admin_autostart.$$
            awk '
                /^[[:space:]]*#/ { print; next }
                /wan2admin_init\.sh/ { print "# " $0; next }
                { print }
            ' /data/auto_start.sh > "$TMP" && mv "$TMP" /data/auto_start.sh
            rm -f "$TMP"
            chmod +x /data/auto_start.sh 2>/dev/null || true
        fi
        if uci -q get firewall.wan2admin.path >/dev/null 2>&1; then
            uci set firewall.wan2admin.enabled='0'
            uci commit firewall >/dev/null 2>&1 || true
        fi
        if [ -x /etc/init.d/wan2admin ]; then
            /etc/init.d/wan2admin disable >/dev/null 2>&1 || true
        fi
        out_json
        printf '{"ok":true,"enabled":false,"msg":"固化链路已关闭，当前面板仍在运行"}'
    else
        rm -f /data/usr/wan2admin_persist.off
        [ -x /data/wan2admin_init.sh ] || err "缺少 /data/wan2admin_init.sh，先点修复固化链路"
        /data/wan2admin_init.sh check >/tmp/wan2admin_freeze_apply.log 2>&1 || true
        out_json
        printf '{"ok":true,"enabled":true,"msg":"固化链路已开启"}'
    fi
    ;;

*) _SEG_HIT=0 ;;
esac; _SEG_RC=$?; [ "$_SEG_HIT" = 1 ] && exit "$_SEG_RC"
_SEG_HIT=1
case "$ACTION" in

# ============ 网络诊断 ============
diag_routes)
    out_json
    # 主路由表 + 各 mwan3 表
    MAIN=$(ip route show 2>/dev/null | jesc_n 30)
    T1=$(ip route show table 1 2>/dev/null | jesc_n 10)
    T2=$(ip route show table 3 2>/dev/null | jesc_n 10)
    RULES=$(ip rule show 2>/dev/null | jesc_n 20)
    printf '{"main":"%s","table_wan":"%s","table_wan2":"%s","rules":"%s"}' "$MAIN" "$T1" "$T2" "$RULES"
    ;;

diag_dns)
    P_into host; HOST=$_PV
    # 只允许域名字符，且禁止前导 '-' 防参数注入
    _charset_len "$HOST" 'a-zA-Z0-9.-' 1 253 || err "域名格式错"
    case "$HOST" in -*) err "域名格式错" ;; esac
    out_json
    # LAN 网关取 network.lan.ipaddr（剥 CIDR 后缀），非法时回落 192.168.1.1
    GW_IP=$(uci -q get network.lan.ipaddr 2>/dev/null)
    GW_IP=${GW_IP%%/*}
    _is_ip4 "$GW_IP" || GW_IP="192.168.1.1"
    # 并发执行三路 nslookup（本机 / 8.8.8.8 / 网关）；mkdir 失败时回落串行
    _DD="/tmp/_wg_ping.dns.$$"
    if mkdir "$_DD" 2>/dev/null; then
        trap "rm -rf $_DD" EXIT
        nslookup "$HOST" > "$_DD/1" 2>&1 &
        _P1=$!
        nslookup "$HOST" 8.8.8.8 > "$_DD/2" 2>&1 &
        _P2=$!
        nslookup "$HOST" "$GW_IP" > "$_DD/3" 2>&1 &
        _P3=$!
        wait $_P1 $_P2 $_P3
        R1=$(jesc_n 10 < "$_DD/1")
        R2=$(jesc_n 10 < "$_DD/2")
        R3=$(jesc_n 10 < "$_DD/3")
        rm -rf "$_DD"
        trap - EXIT
    else
        R1=$(nslookup "$HOST" 2>&1 | jesc_n 10)
        R2=$(nslookup "$HOST" 8.8.8.8 2>&1 | jesc_n 10)
        R3=$(nslookup "$HOST" "$GW_IP" 2>&1 | jesc_n 10)
    fi
    printf '{"local":"%s","google":"%s","gateway":"%s","gateway_ip":"%s"}' "$R1" "$R2" "$R3" "$GW_IP"
    ;;

diag_ping)
    P_into host; HOST=$_PV
    _charset_len "$HOST" 'a-zA-Z0-9.-' 1 253 || err "目标格式错"
    case "$HOST" in -*) err "目标格式错" ;; esac  # 防前导 '-' 变 ping 选项
    out_json
    R=$(ping -c 4 -W 2 "$HOST" 2>&1 | jesc_n 10)
    printf '{"result":"%s"}' "$R"
    ;;

diag_traceroute)
    P_into host; HOST=$_PV
    _charset_len "$HOST" 'a-zA-Z0-9.-' 1 253 || err "目标格式错"
    case "$HOST" in -*) err "目标格式错" ;; esac  # 防前导 '-' 变 traceroute 选项
    out_json
    R=$(traceroute -n -w 1 -m 15 "$HOST" 2>&1 | jesc_n 20)
    printf '{"result":"%s"}' "$R"
    ;;

diag_speedtest_wan)
    # 通过 curl --interface 强制走指定 WAN 出口测速；cloudflare 单次请求上限 50MB
    out_json
    P_into wan; WAN=$_PV
    case "$WAN" in wan|wan_2) ;; *) err "wan 仅支持 wan 或 wan_2" ;; esac
    _wan_l3_dev_into "$WAN" || true
    IFACE=$_WDEV
    [ -n "$IFACE" ] || err "$WAN 当前无可用网络接口"
    P_into url; URL=$_PV
    [ -z "$URL" ] && URL="https://speed.cloudflare.com/__down?bytes=50000000"
    # URL 白名单校验（0 fork case，防 SSRF / 换行注入）
    _has_nl "$URL" && err "URL 不在白名单内（仅允许知名测速站）"
    case "$URL" in
        http://speed.cloudflare.com/*|https://speed.cloudflare.com/*|\
        http://fast.com/*|https://fast.com/*|\
        http://speedtest.tele2.net/*|https://speedtest.tele2.net/*|\
        http://proof.ovh.net/*|https://proof.ovh.net/*|\
        http://speedtest.ftp.otenet.gr/*|https://speedtest.ftp.otenet.gr/*) ;;
        *) err "URL 不在白名单（仅允许 cloudflare/fast/tele2/ovh/otenet 测速）" ;;
    esac
    # 8 秒上限，足以跑完 50MB（百兆线 ~5s，千兆 <1s）
    RESULT=$(curl --interface "$IFACE" -4 -s -m 8 -w "speed=%{speed_download} time=%{time_total} size=%{size_download} http=%{http_code}" -o /dev/null "$URL" 2>&1)
    # 单 awk 提取 speed/size/http 并计算 mbps 与 ok
    set -- $(printf '%s' "$RESULT" | awk '
        {
            if (match($0, /speed=[0-9]+/)) speed = substr($0, RSTART + 6, RLENGTH - 6)
            if (match($0, /size=[0-9]+/))  size  = substr($0, RSTART + 5, RLENGTH - 5)
            if (match($0, /http=[0-9]+/))  http  = substr($0, RSTART + 5, RLENGTH - 5)
        }
        END {
            speed += 0; size += 0; http += 0
            # 错误码或下载小于 100KB → 标记失败
            ok = (http == 200 && size >= 102400) ? "true" : "false"
            printf "%d %d %d %.1f %s", speed, size, http, speed * 8 / 1000000, ok
        }')
    SPEED=$1; SIZE=$2; HTTP=$3; MBPS=$4; OK=$5
    printf '{"ok":%s,"iface":"%s","speed_bps":%s,"size":%s,"mbps":%s,"http":%s,"url":"%s"}' \
        "$OK" "$IFACE" "$SPEED" "$SIZE" "$MBPS" "$HTTP" "$(_jesc_inline "$URL")"
    ;;

# 单个 WAN 的连接质量：丢包率 + RTT min/avg/max + jitter（max-min 估算）
diag_quality_wan)
    out_json
    P_into wan; WAN=$_PV
    case "$WAN" in wan|wan_2) ;; *) err "wan 仅支持 wan 或 wan_2" ;; esac
    _wan_l3_dev_into "$WAN" || true
    IFACE=$_WDEV
    [ -n "$IFACE" ] || err "$WAN 当前无可用网络接口"
    P_into target; TARGET=$_PV
    [ -z "$TARGET" ] && TARGET="1.1.1.1"
    # 校验目标
    _charset_len "$TARGET" 'a-zA-Z0-9.:-' 1 64 || err "目标格式错"
    case "$TARGET" in -*) err "目标格式错" ;; esac  # 防前导 '-' 变 ping 选项
    P_into count; COUNT=$_PV
    _is_num "$COUNT" || COUNT=10
    [ "$COUNT" -gt 20 ] && COUNT=20
    [ "$COUNT" -lt 3 ] && COUNT=3
    PING_OUT=$(ping -I "$IFACE" -c "$COUNT" -W 2 "$TARGET" 2>&1)
    # 单 awk 提取收发包与 RTT 并计算丢包率、抖动与等级
    set -- $(printf '%s' "$PING_OUT" | awk '
        {
            if (match($0, /[0-9]+ packets transmitted/)) {
                v = substr($0, RSTART, RLENGTH); sub(/ .*/, "", v); sent = v
            }
            if (match($0, /[0-9]+ packets received/)) {
                v = substr($0, RSTART, RLENGTH); sub(/ .*/, "", v); recv = v
            }
            # round-trip min/avg/max = 173.419/173.825/174.147 ms
            if (match($0, /min\/avg\/max[^=]*= [0-9.\/]+/)) {
                v = substr($0, RSTART, RLENGTH); sub(/.*= /, "", v)
                n = split(v, a, "/"); mn = a[1]; av = a[2]; mx = a[3]
            }
        }
        END {
            sent += 0; recv += 0
            loss = (sent > 0) ? int((sent - recv) * 100 / sent) : 100
            if (mn == "") mn = 0
            if (av == "") av = 0
            if (mx == "") mx = 0
            jit = mx - mn
            grade = "good"
            if (loss >= 10) grade = "bad"
            else if (loss >= 2) grade = "warn"
            else if (jit > 50) grade = "warn"
            printf "%d %d %d %s %s %s %.1f %s", sent, recv, loss, mn, av, mx, jit, grade
        }')
    SENT=$1; RECV=$2; LOSS=$3; MIN=$4; AVG=$5; MAX=$6; JITTER=$7; GRADE=$8
    printf '{"ok":true,"iface":"%s","target":"%s","sent":%s,"recv":%s,"loss_pct":%s,"min_ms":%s,"avg_ms":%s,"max_ms":%s,"jitter_ms":%s,"grade":"%s"}' \
        "$IFACE" "$(_jesc_inline "$TARGET")" "$SENT" "$RECV" "$LOSS" "$MIN" "$AVG" "$MAX" "$JITTER" "$GRADE"
    ;;

*) _SEG_HIT=0 ;;
esac; _SEG_RC=$?; [ "$_SEG_HIT" = 1 ] && exit "$_SEG_RC"
_SEG_HIT=1
case "$ACTION" in

# ============ 防火墙规则查看 ============
firewall_get)
    out_json
    # 顺序输出 5 张 iptables 链并以 @@SEC@@ 分段，单 awk 完成计数、DNAT 提取（限 20 条）与 JSON 转义
    { iptables -L INPUT -n 2>/dev/null;              echo "@@SEC@@"
      iptables -L FORWARD -n 2>/dev/null;            echo "@@SEC@@"
      iptables -t nat -L PREROUTING -n 2>/dev/null;  echo "@@SEC@@"
      iptables -t nat -L POSTROUTING -n 2>/dev/null; echo "@@SEC@@"
      iptables -t mangle -L PREROUTING -n 2>/dev/null
    } | awk '
        BEGIN { ORS=""; idx = 1; for (i = 1; i <= 5; i++) c[i] = 0; fwd = ""; dn = 0 }
        /^@@SEC@@$/ { idx++; next }
        { c[idx]++ }
        idx == 3 && /DNAT/ && dn < 20 {
            dn++
            l = $0
            gsub(/\\/, "\\\\", l); gsub(/"/, "\\\"", l)
            gsub(/\r/, "\\r", l);  gsub(/\t/, "\\t", l)
            if (dn > 1) fwd = fwd "\\n"
            fwd = fwd l
        }
        END {
            printf "{\"chains\":{\"input\":%d,\"forward\":%d,\"nat_pre\":%d,\"nat_post\":%d,\"mangle\":%d},\"port_forwards\":\"%s\"}", \
                c[1], c[2], c[3], c[4], c[5], fwd
        }
    '
    ;;

*) _SEG_HIT=0 ;;
esac; _SEG_RC=$?; [ "$_SEG_HIT" = 1 ] && exit "$_SEG_RC"
_SEG_HIT=1
case "$ACTION" in

# ============ 运维操作 ============
ops_reboot_router)
    # 极危！需要二次确认 token
    P_into confirm; CONFIRM=$_PV
    [ "$CONFIRM" != "YES_REBOOT_ROUTER" ] && err "缺少确认 token"
    out_json
    printf '{"ok":true,"msg":"路由器将在 5 秒后重启"}'
    (sleep 5; /sbin/reboot) >/dev/null 2>&1 &
    exit 0
    ;;

ops_restart_service)
    P_into service; SVC=$_PV
    case "$SVC" in
        mwan3) mwan3 restart >/dev/null 2>&1 & MSG="mwan3 重启中" ;;
        network) /etc/init.d/network reload >/dev/null 2>&1 & MSG="network reload" ;;
        dnsmasq) /etc/init.d/dnsmasq restart >/dev/null 2>&1 & MSG="dnsmasq 重启中" ;;
        firewall) /etc/init.d/firewall reload >/dev/null 2>&1 & MSG="firewall reload" ;;
        cron) /etc/init.d/cron restart >/dev/null 2>&1 & MSG="cron 重启中" ;;
        # 整段后台化执行，避免 down.sh + sleep 阻塞响应
        wg) { [ -x /data/other/wg/down.sh ] && /data/other/wg/down.sh; sleep 1
             [ -x /data/other/wg/up.sh ] && /data/other/wg/up.sh; } >/dev/null 2>&1 & MSG="WG 重启中" ;;
        *) err "未知服务: $SVC" ;;
    esac
    ok "$MSG"
    ;;

*) _SEG_HIT=0 ;;
esac; _SEG_RC=$?; [ "$_SEG_HIT" = 1 ] && exit "$_SEG_RC"
_SEG_HIT=1
case "$ACTION" in

# ============ IPv6 状态 ============
ipv6_status)
    out_json
    _wan_l3_dev_into wan || true;   _W1V6=$_WDEV
    _wan_l3_dev_into wan_2 || true; _W2V6=$_WDEV
    # 单次 awk 提取各接口首个 Global IPv6 地址
    V6ADDRS=$({ [ -n "$_W1V6" ] && ifconfig "$_W1V6" 2>/dev/null; echo '@@IF@@'
                [ -n "$_W2V6" ] && ifconfig "$_W2V6" 2>/dev/null; echo '@@IF@@'
                ifconfig br-lan 2>/dev/null; } | awk '
        BEGIN { idx = 0 }   # 必须显式 0：未初始化变量做数组下标是字符串 ""，END 里 got[0] 取不到
        /^@@IF@@$/ { idx++; next }
        /inet6 addr:/ && /Scope:Global/ && !(idx in got) {
            s = $0; sub(/.*inet6 addr: */, "", s); sub(/[ \/].*/, "", s)
            got[idx] = s
        }
        END { printf "%s|%s|%s", got[0], got[1], got[2] }')
    oIFS=$IFS; IFS='|'; set -- $V6ADDRS; IFS=$oIFS
    WAN_V6=${1:-}; WAN2_V6=${2:-}; LAN_V6=${3:-}
    # IPv6 默认路由
    V6_GW=$(ip -6 route show default 2>/dev/null | jesc_n 2)
    # 内网 IPv6 设备数（从 neighbor）
    # 注意：grep -c 无匹配时已输出 0 并退出 1 → `|| echo 0` 会再补一个 0 变成 "0\n0" 破 %d
    V6_NEIGH=$(ip -6 neighbor 2>/dev/null | grep -c REACHABLE)
    _is_num "$V6_NEIGH" || V6_NEIGH=0
    printf '{"wan_ipv6":"%s","wan2_ipv6":"%s","lan_ipv6":"%s","default_route":"%s","neighbors":%d}' \
        "${WAN_V6:-}" "${WAN2_V6:-}" "${LAN_V6:-}" "$V6_GW" "$V6_NEIGH"
    ;;

*) _SEG_HIT=0 ;;
esac; _SEG_RC=$?; [ "$_SEG_HIT" = 1 ] && exit "$_SEG_RC"
_SEG_HIT=1
case "$ACTION" in

# ============ 节能模式 / 服务自身控制 ============
energy_status)
    out_json
    set -- $(pgrep -f "uhttpd.*7777"); UHTTPD_PID=${1:-}
    # 精确匹配 wan2admin-cron（与 freeze_get/freeze_apply 同源），避免误匹配用户自定义行
    CRON_ENABLED=$(grep -c "wan2admin-cron" /etc/crontabs/root 2>/dev/null)
    _is_num "$CRON_ENABLED" || CRON_ENABLED=0
    RSS=$(awk '/VmRSS/{print $2; exit}' "/proc/${UHTTPD_PID:-0}/status" 2>/dev/null)
    [ "$CRON_ENABLED" -gt 0 ] && CRON_ON=true || CRON_ON=false
    printf '{"uhttpd_pid":"%s","rss_kb":%d,"cron_enabled":%s}' \
        "${UHTTPD_PID:-}" "${RSS:-0}" "$CRON_ON"
    ;;

energy_cron_toggle)
    P_into enabled; ENABLED=$_PV
    case "$ENABLED" in 0|1) ;; *) err "enabled 必须是 0 或 1" ;; esac
    # 与 crash_cron 共用 crontab 互斥锁；cron restart 置于锁外防止 crond 继承锁 fd
    LOCK=/tmp/wan2admin_crontab.lock
    flock -w 5 "$LOCK" sh -c '
        if [ "'"$ENABLED"'" = "0" ]; then
            grep -q "wan2admin-cron" /etc/crontabs/root 2>/dev/null || exit 0
            # /tmp 过滤并校验哨兵后写回闪存，防 ENOSPC 截断清空
            _S=$(mktemp /tmp/.cron.snap.XXXXXX) || exit 11
            awk "/wan2admin-cron/ { next } { print } END { print \"#WAN2ADMIN_TMP_EOF\" }" /etc/crontabs/root > "$_S" 2>/dev/null || { rm -f "$_S"; exit 11; }
            _SNSZ=$(wc -c < "$_S" 2>/dev/null)
            case "$_SNSZ" in ""|*[!0-9]*) rm -f "$_S"; exit 11 ;; esac
            if [ "$_SNSZ" -eq 19 ]; then
                [ "$(cat "$_S" 2>/dev/null)" = "#WAN2ADMIN_TMP_EOF" ] || { rm -f "$_S"; exit 11; }
            elif [ "$_SNSZ" -gt 19 ]; then
                [ "$(tail -c 20 "$_S" 2>/dev/null)" = "$(printf "\n%s" "#WAN2ADMIN_TMP_EOF")" ] || { rm -f "$_S"; exit 11; }
            else
                rm -f "$_S"; exit 11
            fi
            dd if=/dev/null of="$_S" bs=1 seek=$((_SNSZ - 19)) 2>/dev/null || { rm -f "$_S"; exit 11; }
            _T=/etc/crontabs/.root.new.$$
            cat "$_S" > "$_T" 2>/dev/null || { rm -f "$_S" "$_T"; exit 11; }
            cmp -s "$_S" "$_T" || { rm -f "$_S" "$_T"; exit 11; }
            chmod 600 "$_T" 2>/dev/null
            mv "$_T" /etc/crontabs/root || { rm -f "$_S" "$_T"; exit 11; }
            rm -f "$_S"
            exit 10
        else
            if ! grep -q "wan2admin-cron" /etc/crontabs/root 2>/dev/null; then
                _SZ=""
                [ -f /etc/crontabs/root ] && { _SZ=$(wc -c < /etc/crontabs/root 2>/dev/null); case "$_SZ" in "") _SZ="?" ;; *[!0-9]*) _SZ="?" ;; esac; }
                [ -s /etc/crontabs/root ] && [ -n "$(tail -c 1 /etc/crontabs/root 2>/dev/null)" ] && echo >> /etc/crontabs/root
                echo "* * * * * /data/usr/bin/wan2admin-cron.sh >/dev/null 2>&1" >> /etc/crontabs/root || {
                    case "$_SZ" in
                        "") rm -f /etc/crontabs/root 2>/dev/null ;;
                        *[!0-9]*) ;;
                        *) dd if=/dev/null of=/etc/crontabs/root bs=1 seek="$_SZ" 2>/dev/null ;;
                    esac
                    exit 11
                }
                exit 10
            fi
        fi
    ' 2>/dev/null
    RC=$?
    case "$RC" in
        10) /etc/init.d/cron restart >/dev/null 2>&1 & ;;
        0) ;;
        11) err "crontab 写入失败（磁盘满？）— 原表未动，看门狗状态未改" ;;
        *) err "crontab 正被其他操作占用，请稍后重试" ;;
    esac
    ok
    ;;

energy_uhttpd_stop)
    # 警告：执行后 web 面板关闭，需通过 /data/wan2admin_init.sh start 恢复；要求二次确认 token
    P_into confirm; CONFIRM=$_PV
    [ "$CONFIRM" != "YES_STOP_PANEL" ] && err "缺少确认 token"
    out_json
    printf '{"ok":true,"msg":"已发送停止信号，本会话即将断开。恢复用 SSH 跑: /data/wan2admin_init.sh start"}'
    # 后台停用 init 并在必要时补停 uhttpd（覆盖 init 缺席场景）
    (sleep 1
     /etc/init.d/wan2admin stop
     sleep 1
     pgrep -f "uhttpd.*(0\.0\.0\.0:7777|127\.0\.0\.1:17777)" >/dev/null 2>&1 && { pkill -f "uhttpd.*0\.0\.0\.0:7777"; pkill -f "uhttpd.*127\.0\.0\.1:17777"; }
    ) >/dev/null 2>&1 &
    exit 0
    ;;

# ============ 端口 VLAN 配置 ============
ports_get)
    out_json
    # 单次 uci show + awk 解析 switch_vlan 并按 JSON 转义规则输出
    uci show network 2>/dev/null | awk -F= '
        BEGIN { q = "'\''" }
        function unq(v) {
            if (length(v) >= 2 && substr(v, 1, 1) == q && substr(v, length(v), 1) == q)
                v = substr(v, 2, length(v) - 2)
            gsub(/\\/, "\\\\", v); gsub(/"/, "\\\"", v); gsub(/\t/, " ", v); gsub(/\r/, "", v)
            gsub(/[\001-\037]/, "?", v)
            return v
        }
        {
            key = $1
            val = substr($0, length(key) + 2)
        }
        key ~ /^network\.[^.]+$/ && val == "switch" && sname == "" {
            sname = key; sub(/^network\./, "", sname)
        }
        key ~ /^network\.@switch_vlan\[[0-9]+\]\./ {
            idx = key; sub(/^network\.@switch_vlan\[/, "", idx); sub(/\].*/, "", idx)
            fld = key; sub(/.*\]\./, "", fld)
            if (!(idx in seen)) { seen[idx] = 1; order[++n] = idx }
            v[idx "." fld] = unq(val)
        }
        key == "network.wan.ifname"   { w1 = unq(val) }
        key == "network.wan_2.ifname" { w2 = unq(val) }
        END {
            printf "{\"switch_name\":\"%s\",\"vlans\":[", unq(sname)
            for (i = 1; i <= n; i++) {
                idx = order[i]
                printf "%s{\"vid\":\"%s\",\"vlan\":\"%s\",\"ports\":\"%s\",\"device\":\"%s\"}", \
                    (i > 1 ? "," : ""), v[idx ".vid"], v[idx ".vlan"], v[idx ".ports"], v[idx ".device"]
            }
            printf "],\"wan1_ifname\":\"%s\",\"wan2_ifname\":\"%s\"}", w1, w2
        }
    '
    ;;

ports_set_vlan)
    # 修改指定 switch_vlan 段的 ports 字段（如 "1 0t" -> "1 4 0t"）
    P_into vid;   VID=$_PV
    P_into ports; NEW_PORTS=$_PV
    P_into save;  SAVE=$_PV
    _is_num "$VID" || err "vid 须数字"
    case "$NEW_PORTS" in ''|*[!0-9\ t]*) err "ports 仅允许数字 空格 t" ;; esac
    # 单次 uci show + awk 查找匹配 VID 的 switch_vlan 段及当前 ports
    _SW=$(uci show network 2>/dev/null | awk -F= -v target="$VID" '
        BEGIN { q = "'\''" }
        $1 ~ /^network\.@switch_vlan\[[0-9]+\]\.(vid|ports)$/ {
            sec = $1; sub(/\.[^.]+$/, "", sec)
            fld = $1; sub(/.*\./, "", fld)
            val = substr($0, length($1) + 2)
            if (length(val) >= 2 && substr(val, 1, 1) == q && substr(val, length(val), 1) == q)
                val = substr(val, 2, length(val) - 2)
            if (!(sec in seen)) { seen[sec] = 1; ord[++n] = sec }
            data[sec SUBSEP fld] = val
        }
        END {
            for (i = 1; i <= n; i++) {
                s = ord[i]
                if (data[s SUBSEP "vid"] == target) {
                    printf "%s|%s", s, data[s SUBSEP "ports"]
                    exit
                }
            }
        }
    ')
    FOUND=${_SW%%|*}
    CUR_PORTS=${_SW#*|}
    [ -n "$FOUND" ] || err "未找到 VID=$VID 的 switch_vlan 段"
    if [ "$SAVE" = "1" ]; then
        if [ "$CUR_PORTS" = "$NEW_PORTS" ]; then
            LOG="✓ VID=$VID 的 ports 已是 $NEW_PORTS（无变更，未重写配置）"
        else
            uci set "${FOUND}.ports=$NEW_PORTS"
            if ! _uccommit network || [ "$(uci -q get "${FOUND}.ports" 2>/dev/null)" != "$NEW_PORTS" ]; then
                _ucundo network
                err "保存失败：/etc/config/network 提交未落盘（磁盘满或 /etc 只读？）— 已回滚原配置，请释放空间后重试"
            fi
            rm -f "$_UCSNAP_T" 2>/dev/null
            LOG="✓ 已修改 VID=$VID 的 ports 为 $NEW_PORTS（已保存，下次 network reload 生效）"
        fi
    else
        LOG="[预览] VID=$VID 的 ports 将改为 $NEW_PORTS — 点【保存】才会写入"
    fi
    out_json
    printf '{"ok":true,"log":"%s"}' "$(_jesc_inline "$LOG")"
    ;;

*) _SEG_HIT=0 ;;
esac; _SEG_RC=$?; [ "$_SEG_HIT" = 1 ] && exit "$_SEG_RC"
_SEG_HIT=1
case "$ACTION" in

# ============ Telegram 告警推送 ============
tg_config_get)
    out_json
    TG_TOKEN=$(uci -q get wan2admin.tg.token 2>/dev/null)
    TG_CHAT=$(uci -q get wan2admin.tg.chat_id 2>/dev/null)
    TG_ENABLED=$(uci -q get wan2admin.tg.enabled 2>/dev/null)
    [ "$TG_ENABLED" = "1" ] && TG_ENABLED=true || TG_ENABLED=false
    # token 脱敏：只显示前 6 位 + 末 4 位
    # 性能：原 echo|cut + echo|rev|cut|rev（7 fork）→ 纯参数扩展 0 fork
    SAFE_TOKEN=""
    if [ -n "$TG_TOKEN" ]; then
        _rest=${TG_TOKEN#??????}
        if [ "$_rest" = "$TG_TOKEN" ]; then _p6=$TG_TOKEN; else _p6=${TG_TOKEN%"$_rest"}; fi
        _l4=${TG_TOKEN#"${TG_TOKEN%????}"}
        SAFE_TOKEN="${_p6}...${_l4}"
    fi
    # jesc 防御外部直写 uci 残留特殊字符
    SAFE_TOKEN_E=$(printf '%s' "$SAFE_TOKEN" | jesc)
    TG_CHAT_E=$(printf '%s' "${TG_CHAT:-}" | jesc)
    printf '{"enabled":%s,"token_preview":"%s","chat_id":"%s"}' "$TG_ENABLED" "$SAFE_TOKEN_E" "$TG_CHAT_E"
    ;;

tg_config_set)
    P_into token;   TOKEN_VAL=$_PV
    P_into chat_id; CHAT_ID=$_PV
    P_into enabled; ENABLED=$_PV
    [ -n "$TOKEN_VAL" ] && ! _is_tgtoken "$TOKEN_VAL" && err "Telegram bot token 格式错"
    [ -n "$CHAT_ID" ] && { _cid=${CHAT_ID#-}; _is_num "$_cid" || err "chat_id 须为数字"; }
    [ -n "$ENABLED" ] && case "$ENABLED" in 0|1) ;; *) err "enabled 须为 0 或 1" ;; esac
    # 全部提供的字段与现值一致且 section 已存在时跳过写盘
    _TGSAME=1
    [ "$(uci -q get wan2admin.tg 2>/dev/null)" = "settings" ] || _TGSAME=0
    [ -n "$TOKEN_VAL" ] && [ "$(uci -q get wan2admin.tg.token 2>/dev/null)" != "$TOKEN_VAL" ] && _TGSAME=0
    [ -n "$CHAT_ID" ] && [ "$(uci -q get wan2admin.tg.chat_id 2>/dev/null)" != "$CHAT_ID" ] && _TGSAME=0
    [ -n "$ENABLED" ] && [ "$(uci -q get wan2admin.tg.enabled 2>/dev/null)" != "$ENABLED" ] && _TGSAME=0
    if [ "$_TGSAME" = "1" ]; then
        ok
        exit 0
    fi
    _ensure_wan2admin_cfg
    # 快照 + commit + 全字段回读校验，防满盘清空配置文件
    _ucsnap wan2admin
    uci -q set wan2admin.tg=settings 2>/dev/null
    [ -n "$TOKEN_VAL" ] && uci set wan2admin.tg.token="$TOKEN_VAL"
    [ -n "$CHAT_ID" ] && uci set wan2admin.tg.chat_id="$CHAT_ID"
    [ -n "$ENABLED" ] && uci set wan2admin.tg.enabled="$ENABLED"
    uci commit wan2admin 2>/dev/null
    _TGOK=1
    [ "$(uci -q get wan2admin.tg 2>/dev/null)" = "settings" ] || _TGOK=0
    [ -n "$TOKEN_VAL" ] && [ "$(uci -q get wan2admin.tg.token 2>/dev/null)" != "$TOKEN_VAL" ] && _TGOK=0
    [ -n "$CHAT_ID" ] && [ "$(uci -q get wan2admin.tg.chat_id 2>/dev/null)" != "$CHAT_ID" ] && _TGOK=0
    [ -n "$ENABLED" ] && [ "$(uci -q get wan2admin.tg.enabled 2>/dev/null)" != "$ENABLED" ] && _TGOK=0
    if [ "$_TGOK" != "1" ]; then
        _ucundo wan2admin
        err "保存失败：/etc/config/wan2admin 提交未落盘（磁盘满或 /etc 只读？）— 已回滚原配置，请释放空间后重试"
    fi
    rm -f "$_UCSNAP_T" 2>/dev/null
    ok
    ;;

tg_test)
    out_json
    TG_TOKEN=$(uci -q get wan2admin.tg.token 2>/dev/null)
    TG_CHAT=$(uci -q get wan2admin.tg.chat_id 2>/dev/null)
    [ -z "$TG_TOKEN" ] || [ -z "$TG_CHAT" ] && err "请先填 token + chat_id"
    MSG="🤖 来自路由器管理面板的测试消息（$(date '+%H:%M:%S')）"
    RESP=$(curl -s --max-time 10 "https://api.telegram.org/bot${TG_TOKEN}/sendMessage" \
        -d "chat_id=${TG_CHAT}" \
        --data-urlencode "text=$MSG" 2>&1)
    case "$RESP" in *'"ok":true'*)
        printf '{"ok":true,"msg":"已发送，请检查 Telegram"}'
        ;;
    *)
        # 先按字节截断再 jesc，确保转义序列不被截断
        printf '{"ok":false,"error":"%s"}' "$(printf '%.200s' "$RESP" | jesc)"
        ;;
    esac
    ;;

# ============ 网络接口（只读）============
# 列出 UCI 中所有 interface section 的运行时状态与配置
network_interfaces)
    out_json
    printf '{"interfaces":['
    uci show network 2>/dev/null | awk -F'[.=]' '
        function jesc(s,   r) { r=s; gsub(/\\/,"\\\\",r); gsub(/"/,"\\\"",r); gsub(/\r/,"\\r",r); gsub(/\t/," ",r); gsub(/[\001-\010\013\014\016-\037]/,"?",r); return r }
        function read_sys(path,   v) { if ((getline v < path) <= 0) v=""; close(path); return v }
        /=interface$/ {
            sec = $2
            secs[sec] = 1
            next
        }
        {
            sec = $2
            if (!(sec in secs)) next
            key = $3
            val = $0; sub(/^[^=]+=/, "", val); gsub(/'"'"'/, "", val)
            if (key == "proto")    proto[sec] = val
            else if (key == "ifname")   ifname[sec] = val
            else if (key == "device")   device[sec] = val
            else if (key == "type")     iftype[sec] = val
            else if (key == "ipaddr")   ipaddr[sec] = val
            else if (key == "netmask")  netmask[sec] = val
            else if (key == "gateway")  gateway[sec] = val
            else if (key == "dns")      dns[sec] = val
            else if (key == "username") username[sec] = val
        }
        END {
            first = 1
            for (sec in secs) {
                # pppoe -> pppoe-<sec>；桥接口(type=bridge) -> br-<sec>；其余取 ifname 首接口或 device
                real_if = ""
                if (proto[sec] == "pppoe") real_if = "pppoe-" sec
                else if (iftype[sec] == "bridge") real_if = "br-" sec
                else {
                    real_if = ifname[sec]
                    sub(/ .*/, "", real_if)
                    if (real_if == "") real_if = device[sec]
                }
                mac = ""; mtu = 0; state = "down"; rx = 0; tx = 0; act_ip = ""
                # 白名单字符校验，防异常 UCI 值注入 shell 命令
                if (real_if !~ /^[A-Za-z0-9._-]+$/) real_if = ""
                if (real_if != "") {
                    base = "/sys/class/net/" real_if
                    test_f = base "/address"
                    if ((getline _t < test_f) > 0) {
                        mac = _t; close(test_f)
                        mtu = read_sys(base "/mtu")
                        state = read_sys(base "/operstate")
                        rx = read_sys(base "/statistics/rx_bytes")
                        tx = read_sys(base "/statistics/tx_bytes")
                        if (mtu == "") mtu = 0
                        if (state == "") state = "down"
                        if (rx == "") rx = 0
                        if (tx == "") tx = 0
                        cmd = "ifconfig " real_if " 2>/dev/null | sed -n \"s/.*inet addr:\\([0-9.]*\\).*/\\1/p\" | head -1"
                        cmd | getline act_ip; close(cmd)
                    } else { close(test_f) }
                }
                if (!first) printf ","
                first = 0
                printf "{\"name\":\"%s\",\"proto\":\"%s\",\"ifname\":\"%s\",\"device\":\"%s\",\"real_if\":\"%s\",\"cfg_ip\":\"%s\",\"netmask\":\"%s\",\"gateway\":\"%s\",\"dns\":\"%s\",\"username\":\"%s\",\"actual_ip\":\"%s\",\"mac\":\"%s\",\"mtu\":%s,\"state\":\"%s\",\"rx_bytes\":%s,\"tx_bytes\":%s}", \
                    jesc(sec), jesc(proto[sec]), jesc(ifname[sec]), jesc(device[sec]), jesc(real_if), \
                    jesc(ipaddr[sec]), jesc(netmask[sec]), jesc(gateway[sec]), jesc(dns[sec]), jesc(username[sec]), \
                    jesc(act_ip), jesc(mac), mtu+0, state, rx+0, tx+0
            }
        }
    '
    printf ']}'
    ;;

# ============ WiFi 状态（只读 — 小米私有 daemon，配置不动）============
wifi_status)
    out_json
    [ ! -x /usr/sbin/iw ] && err "iw 工具不存在"
    IW_DEV=$(iw dev 2>/dev/null)
    RADIOS=$(printf '%s' "$IW_DEV" | awk '
        function jesc(s,   r) { r=s; gsub(/\\/,"\\\\",r); gsub(/"/,"\\\"",r); gsub(/\r/,"\\r",r); gsub(/\t/," ",r); gsub(/[\001-\010\013\014\016-\037]/,"?",r); return r }
        BEGIN { ORS=""; phy=""; iface=""; in_iface=0; first_radio=1; first_iface=1 }
        /^phy#/ {
            if (phy != "") { if (in_iface) printf "}"; printf "]}" }
            phy = $0; sub(/^phy#/,"",phy)
            if (!first_radio) printf ","
            first_radio = 0
            printf "{\"phy\":\"%s\",\"interfaces\":[", jesc(phy)
            in_iface = 0; first_iface = 1
            next
        }
        /^[[:space:]]+Interface / {
            iface = $2
            if (in_iface) printf "}"
            if (!first_iface) printf ","
            first_iface = 0
            printf "{\"name\":\"%s\"", jesc(iface)
            in_iface = 1
            next
        }
        # 遇到无网口名 wdev 块头即闭合当前接口对象，避免后续字段并入上一接口
        /^[[:space:]]+Unnamed\// {
            if (in_iface) { printf "}"; in_iface = 0 }
            next
        }
        in_iface {
            if ($1 == "addr")     { printf ",\"mac\":\"%s\"", jesc($2) }
            else if ($1 == "ssid") {
                s=$0; sub(/^[[:space:]]*ssid[[:space:]]*/,"",s)
                printf ",\"ssid\":\"%s\"", jesc(s)
            }
            else if ($1 == "type")    { printf ",\"type\":\"%s\"", jesc($2) }
            else if ($1 == "channel") {
                ch=$2; gsub(/[^0-9]/,"",ch)
                freq=""; if (match($0, /\([0-9]+ MHz\)/)) { freq=substr($0,RSTART+1,RLENGTH-6) }
                w=""; if (match($0,/width: [0-9]+ MHz/)) { w=substr($0,RSTART+7,RLENGTH-11) }
                printf ",\"channel\":%s,\"freq_mhz\":%s,\"width_mhz\":%s", (ch?ch:0), (freq?freq:0), (w?w:0)
            }
            else if ($1 == "txpower") {
                tp=$2; sub(/\.0*$/,"",tp); gsub(/[^0-9.-]/,"",tp)
                printf ",\"txpower_dbm\":%s", (tp?tp:0)
            }
        }
        END {
            if (in_iface) printf "}"
            if (phy != "") printf "]}"
        }
    ')
    # 仅对 type=AP 接口拉取 station dump
    AP_IFACES=$(printf '%s' "$IW_DEV" | awk '
        /^[[:space:]]+Interface / { iface=$2 }
        $1=="type" && $2=="AP" { print iface }
    ')
    STATIONS=""
    for iface in $AP_IFACES; do
        [ -z "$iface" ] && continue
        case "$iface" in *[!a-zA-Z0-9_-]*) continue ;; esac
        [ "${#iface}" -le 16 ] || continue
        DUMP=$(iw dev "$iface" station dump 2>/dev/null)
        [ -z "$DUMP" ] && continue
        IF_STATIONS=$(printf '%s' "$DUMP" | awk -v ifn="$iface" '
            function jesc(s,   r) { r=s; gsub(/\\/,"\\\\",r); gsub(/"/,"\\\"",r); return r }
            BEGIN { ORS=""; first=1; mac="" }
            /^Station / {
                if (mac != "") { print "}" }
                if (!first) print ","
                first=0
                mac=$2
                printf "{\"iface\":\"%s\",\"mac\":\"%s\"", jesc(ifn), jesc(mac)
            }
            # 锚定 $1 == "signal:"，避开 "last ack signal:" / "avg ack signal:"
            mac != "" && $1 == "signal:" {
                v=$2; gsub(/[^0-9.-]/,"",v); printf ",\"signal_dbm\":%s", (v?v:0)
            }
            mac != "" && /tx bitrate:/ {
                if (match($0,/[0-9]+\.?[0-9]* MBit/)) {
                    v=substr($0,RSTART,RLENGTH-5); printf ",\"tx_mbps\":%s", v
                }
            }
            mac != "" && /rx bitrate:/ {
                if (match($0,/[0-9]+\.?[0-9]* MBit/)) {
                    v=substr($0,RSTART,RLENGTH-5); printf ",\"rx_mbps\":%s", v
                }
            }
            mac != "" && /connected time:/ {
                v=$3; gsub(/[^0-9]/,"",v); printf ",\"connected_sec\":%s", (v?v:0)
            }
            END { if (mac != "") print "}" }
        ')
        [ -n "$IF_STATIONS" ] && STATIONS="${STATIONS:+$STATIONS,}$IF_STATIONS"
    done
    printf '{"radios":[%s],"stations":[%s]}' "$RADIOS" "$STATIONS"
    ;;

# ============ 完整 UCI 配置只读查看（脱敏密码）============
network_config_view)
    out_json
    # 脱敏 PPPoE 密码 + WiFi 预共享密钥
    C=$(uci show network 2>/dev/null | sed -E "s/(\.password=).+/\1'[REDACTED]'/; s/(\.key=).+/\1'[REDACTED]'/" | jesc)
    printf '{"config":"%s"}' "$C"
    ;;

*) _SEG_HIT=0 ;;
esac; _SEG_RC=$?; [ "$_SEG_HIT" = 1 ] && exit "$_SEG_RC"
_SEG_HIT=1
case "$ACTION" in

# ============ 错误日志查看 ============
errlog_get)
    out_json
    LOG=/tmp/wan2admin_errors.log
    if [ ! -f "$LOG" ]; then
        printf '{"entries":[]}'
        exit 0
    fi
    # 对日志行做 JSON 转义并过滤控制字符，单 awk 内处理分隔逗号
    HIST=$(tail -100 "$LOG" | awk '{
        s=$0
        gsub(/\\/, "\\\\", s)
        gsub(/"/, "\\\"", s)
        gsub(/\r/, "\\r", s)
        gsub(/\t/, "\\t", s)
        gsub(/[\001-\010\013\014\016-\037]/, "?", s)
        printf "%s{\"line\":%d,\"text\":\"%s\"}", (NR>1 ? "," : ""), NR, s
    }')
    printf '{"entries":[%s]}' "$HIST"
    ;;

*) _SEG_HIT=0 ;;
esac; _SEG_RC=$?; [ "$_SEG_HIT" = 1 ] && exit "$_SEG_RC"
_SEG_HIT=1
case "$ACTION" in

# ============ 已知设备 / 未知设备告警 ============
devices_list)
    _kdf_init
    out_json
    [ ! -f "$KNOWN_DEVICES_FILE" ] && touch "$KNOWN_DEVICES_FILE" 2>/dev/null
    # 缺失或不可读文件降级为 /dev/null，保证输出合法 JSON
    _KDF="$KNOWN_DEVICES_FILE"; [ -r "$_KDF" ] || _KDF=/dev/null
    _LEASES=/tmp/dhcp.leases;   [ -r "$_LEASES" ] || _LEASES=/dev/null
    # 单 awk 完成 known_devices 表与 dhcp.leases 关联及白名单/JSON 转义
    awk '
        # 第一遍读 .known_devices: 行格式 "MAC ALIAS..."
        FILENAME ~ /known_devices$/ {
            mac = toupper($1)
            if (mac !~ /^[0-9A-F]{2}(:[0-9A-F]{2}){5}$/) next
            known[mac] = 1
            alias = ""
            for (i = 2; i <= NF; i++) { if (i > 2) alias = alias " "; alias = alias $i }
            aliases[mac] = alias
            next
        }
        # 第二遍读 dhcp.leases: 第 2/3/4 列 = MAC IP HOST
        {
            mac = toupper($2); ip = $3; host = $4
            if (mac !~ /^[0-9A-F]{2}(:[0-9A-F]{2}){5}$/) next
            if (ip  !~ /^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$/) next
            if (host == "*") host = ""
            gsub(/[^a-zA-Z0-9._-]/, "", host)
            if (length(host) > 63) host = substr(host, 1, 63)
            # 剥离控制字符并转义引号与反斜杠
            al = aliases[mac]
            gsub(/[\001-\037]/, "", al)
            gsub(/\\/, "\\\\", al); gsub(/"/, "\\\"", al)
            is_known = (mac in known) ? "true" : "false"
            if (is_known == "false") unknown++
            if (n++ > 0) printf ","
            printf "{\"mac\":\"%s\",\"ip\":\"%s\",\"hostname\":\"%s\",\"alias\":\"%s\",\"known\":%s}", \
                mac, ip, host, al, is_known
        }
        END {
            printf "],\"unknown_count\":%d}\n", unknown+0
        }
        BEGIN { printf "{\"devices\":[" }
    ' "$_KDF" "$_LEASES" 2>/dev/null
    ;;

devices_add_known)
    _kdf_init
    P_into mac; MAC=$(printf '%s' "$_PV" | tr 'a-f' 'A-F')
    P_into alias
    _is_mac "$MAC" || err "MAC 格式错"
    ALIAS=$(printf '%s' "$_PV" | tr -cd 'a-zA-Z0-9_ -')
    kdf_lock
    # 幂等门：目标行已存在且仅此一行时零写直返
    _KLINE="$MAC${ALIAS:+ $ALIAS}"
    if [ -f "$KNOWN_DEVICES_FILE" ] && awk -v m="$MAC" -v l="$_KLINE" \
        'toupper($1) == m { c++; if ($0 != l) bad = 1 } END { exit !(c == 1 && !bad) }' \
        "$KNOWN_DEVICES_FILE" 2>/dev/null; then
        ok
        exit 0
    fi
    if [ -f "$KNOWN_DEVICES_FILE" ]; then
        awk -v m="$MAC" 'toupper($1) != m { print } END { print "#WAN2ADMIN_TMP_EOF" }' \
            "$KNOWN_DEVICES_FILE" > "${KNOWN_DEVICES_FILE}.tmp.$$" 2>/dev/null || {
            rm -f "${KNOWN_DEVICES_FILE}.tmp.$$" 2>/dev/null
            err "设备清单重写失败（读写异常）— 清单未动"
        }
        _tmp_commit "${KNOWN_DEVICES_FILE}.tmp.$$" "$KNOWN_DEVICES_FILE"
        case $? in
            0|2) ;;
            1) err "设备清单写入不完整（磁盘满？）— 清单未动" ;;
            *) err "设备清单落盘失败 — 清单未动" ;;
        esac
    fi
    _apw_snap "$KNOWN_DEVICES_FILE"
    if [ -n "$ALIAS" ]; then
        echo "$MAC $ALIAS" >> "$KNOWN_DEVICES_FILE" || { _apw_undo; err "设备清单追加失败（磁盘满？）— 请重试"; }
    else
        echo "$MAC" >> "$KNOWN_DEVICES_FILE" || { _apw_undo; err "设备清单追加失败（磁盘满？）— 请重试"; }
    fi
    ok
    ;;

devices_del_known)
    _kdf_init
    P_into mac; MAC=$(printf '%s' "$_PV" | tr 'a-f' 'A-F')
    _is_mac "$MAC" || err "MAC 格式错"
    kdf_lock
    if [ -f "$KNOWN_DEVICES_FILE" ]; then
        awk -v m="$MAC" 'toupper($1) != m { print } END { print "#WAN2ADMIN_TMP_EOF" }' \
            "$KNOWN_DEVICES_FILE" > "${KNOWN_DEVICES_FILE}.tmp.$$" 2>/dev/null || {
            rm -f "${KNOWN_DEVICES_FILE}.tmp.$$" 2>/dev/null
            err "设备清单重写失败（读写异常）— 清单未动，设备未移除"
        }
        _tmp_commit "${KNOWN_DEVICES_FILE}.tmp.$$" "$KNOWN_DEVICES_FILE"
        case $? in
            0|2) ;;
            1) err "设备清单写入不完整（磁盘满？）— 清单未动，设备未移除" ;;
            *) err "设备清单落盘失败 — 清单未动，设备未移除" ;;
        esac
    fi
    ok
    ;;

*) _SEG_HIT=0 ;;
esac; _SEG_RC=$?; [ "$_SEG_HIT" = 1 ] && exit "$_SEG_RC"
_SEG_HIT=1
case "$ACTION" in

# ============ 一键优化向导 ============
wizard_check)
    # 体检：自适应单/双 WAN 与已安装可选组件
    out_json
    ISSUES=""
    SCORE=100

    # 1. WAN 状态（动态兼容 PPPoE / DHCP / Static）
    wan_status_raw_into wan
    if [ "$_WS_UP" != "1" ]; then
        ISSUES="${ISSUES:+$ISSUES,}{\"sev\":\"err\",\"msg\":\"WAN1 离线\",\"fix\":\"检查光猫或路由器上行网口连接\"}"
        SCORE=$((SCORE - 15))
    fi
    if _wan_configured wan_2; then
        wan_status_raw_into wan_2
        if [ "$_WS_UP" != "1" ]; then
            ISSUES="${ISSUES:+$ISSUES,}{\"sev\":\"warn\",\"msg\":\"WAN2 离线（当前仅单线承载）\",\"fix\":\"检查第二条宽带或 VLAN 接口配置\"}"
            SCORE=$((SCORE - 10))
        fi
    fi

    # 2. 双 WAN / mwan3 相关检查（仅当路由器实际安装了 mwan3 时检查）
    if [ -f /etc/config/mwan3 ] && command -v mwan3 >/dev/null 2>&1; then
        if ! pgrep -f mwan3track >/dev/null; then
            ISSUES="${ISSUES:+$ISSUES,}{\"sev\":\"err\",\"msg\":\"mwan3 未运行 - 双 WAN 分流失效\",\"fix\":\"/etc/init.d/mwan3 restart\"}"
            SCORE=$((SCORE - 20))
        fi
        if [ "$(uci -q get mwan3.default_rule.sticky)" != "1" ]; then
            ISSUES="${ISSUES:+$ISSUES,}{\"sev\":\"warn\",\"msg\":\"mwan3 未启用 sticky，长连接可能切线\",\"fix\":\"参数调整 → Sticky: 启用\"}"
            SCORE=$((SCORE - 5))
        fi
        POL=$(uci -q get mwan3.default_rule.use_policy)
        case "$POL" in *[!a-zA-Z0-9_-]*) POL='?' ;; esac
        if [ "$POL" != "balanced" ] && [ "$POL" != "wan_wanb" ] && [ "$POL" != "wanb_wan" ]; then
            ISSUES="${ISSUES:+$ISSUES,}{\"sev\":\"info\",\"msg\":\"当前 default 策略: $POL（建议 balanced 或 wan_wanb）\",\"fix\":\"参数调整 → 默认策略\"}"
        fi
        if ! grep -q "wan2_homepods" /etc/firewall.user 2>/dev/null; then
            ISSUES="${ISSUES:+$ISSUES,}{\"sev\":\"warn\",\"msg\":\"mwan3 ipset 规则未固化 - 重启会丢失\",\"fix\":\"固化自动化 → 重新生成\"}"
            SCORE=$((SCORE - 10))
        fi
        _crash_dir_into
        if [ -n "$_CDIR" ] && [ -x "$_CDIR/start.sh" ] && ! iptables -t nat -L shellcrash -n 2>/dev/null | grep -q "wan2_homepods"; then
            ISSUES="${ISSUES:+$ISSUES,}{\"sev\":\"warn\",\"msg\":\"ShellCrash 未对 wan_2 设备旁路\",\"fix\":\"双 WAN 分流 → 重新应用旁路\"}"
            SCORE=$((SCORE - 5))
        fi
    fi

    # 3. 内存使用
    MEM_PCT=$(awk '/MemTotal/{t=$2}/MemAvailable/{a=$2}END{printf "%d", (t-a)*100/t}' /proc/meminfo)
    if [ "$MEM_PCT" -gt 90 ]; then
        ISSUES="${ISSUES:+$ISSUES,}{\"sev\":\"warn\",\"msg\":\"内存使用 $MEM_PCT% 偏高\",\"fix\":\"可启用「小米中枢拆包」或重启释放内存\"}"
        SCORE=$((SCORE - 5))
    fi

    # 4. NAT 连接数
    CONN=0; MAX=65536
    [ -r /proc/sys/net/netfilter/nf_conntrack_count ] && read -r CONN < /proc/sys/net/netfilter/nf_conntrack_count 2>/dev/null
    [ -r /proc/sys/net/netfilter/nf_conntrack_max ]   && read -r MAX  < /proc/sys/net/netfilter/nf_conntrack_max 2>/dev/null
    _is_num "$CONN" || CONN=0
    _is_num "$MAX"  || MAX=65536
    if [ "$CONN" -gt $((MAX * 80 / 100)) ]; then
        ISSUES="${ISSUES:+$ISSUES,}{\"sev\":\"err\",\"msg\":\"NAT 连接数 $CONN/$MAX 接近上限\",\"fix\":\"点上方「应用推荐配置」调大 conntrack_max\"}"
        SCORE=$((SCORE - 15))
    fi

    # 5. /data/other_vol 闪存余量（安装 ShellCrash 等插件用）
    OV_KB=$(df -k /data/other_vol 2>/dev/null | awk 'NF>=5 && $NF=="/data/other_vol"{f=$(NF-4)-$(NF-3); if(f<0)f=0; print f}')
    case "$OV_KB" in ''|*[!0-9]*) ;; *)
        if [ "$OV_KB" -lt 1536 ]; then
            ISSUES="${ISSUES:+$ISSUES,}{\"sev\":\"warn\",\"msg\":\"/data/other_vol 余量仅 $((OV_KB / 1024)) MB（<1.5 MB），更新订阅或数据库可能截断\",\"fix\":\"清理冗余内核缓存或旧备份\"}"
            SCORE=$((SCORE - 10))
        fi
        ;;
    esac

    # 6. DDNS / WireGuard（仅在对应组件已安装时检查）
    if [ -x /data/usr/optimize/dual-ddns.sh ] && ! dual_ddns_cron_on; then
        ISSUES="${ISSUES:+$ISSUES,}{\"sev\":\"warn\",\"msg\":\"dual-ddns 未加入 cron，域名不会自动更新\",\"fix\":\"固化自动化 → 重新生成\"}"
        SCORE=$((SCORE - 5))
    fi
    if [ -f /data/other/wg/wg0.conf ] && ! grep -q "PersistentKeepalive" /data/other/wg/wg0.conf 2>/dev/null; then
        ISSUES="${ISSUES:+$ISSUES,}{\"sev\":\"info\",\"msg\":\"WG 未配 PersistentKeepalive，NAT 后可能断连\",\"fix\":\"WG → 加 PersistentKeepalive = 25\"}"
    fi

    # 7. SSH 持久化提示（信息项，不扣分）
    if [ ! -f /data/auto_ssh/ssh_persist.sh ] && [ -z "$(uci -q get firewall.auto_ssh_patch.path 2>/dev/null)" ]; then
        ISSUES="${ISSUES:+$ISSUES,}{\"sev\":\"info\",\"msg\":\"未检测到 SSH 永久固化脚本\",\"fix\":\"可用 install.sh（默认 PERSIST_SSH=1）补齐防固件重置掉 SSH\"}"
    fi

    [ -z "$ISSUES" ] && ISSUES="{\"sev\":\"ok\",\"msg\":\"所有适用检查项通过 ✓\",\"fix\":\"\"}"

    LABEL="优秀"
    [ "$SCORE" -lt 90 ] && LABEL="良好"
    [ "$SCORE" -lt 70 ] && LABEL="一般"
    [ "$SCORE" -lt 50 ] && LABEL="需修复"

    printf '{"score":%d,"label":"%s","issues":[%s]}' "$SCORE" "$LABEL" "$ISSUES"
    ;;

wizard_apply_recommended)
    # 一键应用推荐配置：conntrack_max（已装 mwan3 时同步配置 sticky + balanced）
    out_json
    LOG=""
    WZ_CHANGED=false
    if [ -f /etc/config/mwan3 ] && command -v mwan3 >/dev/null 2>&1; then
        if [ "$(uci -q get mwan3.default_rule.use_policy)" = "balanced" ] && \
           [ "$(uci -q get mwan3.default_rule.sticky)" = "1" ] && \
           [ "$(uci -q get mwan3.default_rule.timeout)" = "600" ]; then
            LOG="✓ mwan3 已是推荐配置（balanced + sticky 600s）\n"
        else
            WZ_CHANGED=true
            uci set mwan3.default_rule.use_policy='balanced' && LOG="${LOG}✓ 默认策略 → balanced\n"
            uci set mwan3.default_rule.sticky='1'  && LOG="${LOG}✓ Sticky 启用\n"
            uci set mwan3.default_rule.timeout='600' && LOG="${LOG}✓ Sticky 600s\n"
            if ! _uccommit mwan3 || \
               [ "$(uci -q get mwan3.default_rule.use_policy 2>/dev/null)" != "balanced" ] || \
               [ "$(uci -q get mwan3.default_rule.sticky 2>/dev/null)" != "1" ] || \
               [ "$(uci -q get mwan3.default_rule.timeout 2>/dev/null)" != "600" ]; then
                _ucundo mwan3
                err "应用失败：/etc/config/mwan3 提交未落盘（磁盘满或 /etc 只读？）— 已回滚原配置且未重启 mwan3"
            fi
            rm -f "$_UCSNAP_T" 2>/dev/null
            LOG="${LOG}✓ uci commit\n"
            mwan3 restart >/dev/null 2>&1 & LOG="${LOG}✓ mwan3 重启\n"
        fi
    else
        LOG="ℹ️ 单 WAN / 未安装 mwan3，已跳过分流策略配置\n"
    fi
    # 增大 conntrack 上限
    sysctl -w net.netfilter.nf_conntrack_max=131072 >/dev/null 2>&1 && LOG="${LOG}✓ conntrack_max → 131072\n"
    # printf %b 将字面 \n 还原为真实换行后再交给 jesc 转义
    printf '{"ok":true,"changed":%s,"log":"%s"}' "$WZ_CHANGED" "$(printf '%b' "$LOG" | jesc)"
    ;;

*) _SEG_HIT=0 ;;
esac; _SEG_RC=$?; [ "$_SEG_HIT" = 1 ] && exit "$_SEG_RC"
_SEG_HIT=1
case "$ACTION" in

# ============ 备份下载 ============
backup_download)
    # 强制二次确认 token，防 XSS / 跨标签页盲触发外泄私钥与密码
    P_into confirm; CONFIRM=$_PV
    if [ "$CONFIRM" != "YES_BACKUP" ]; then
        out_json
        printf '{"ok":false,"error":"缺少确认 token: confirm=YES_BACKUP"}'
        exit 0
    fi
    printf 'Content-Type: application/gzip\r\n'
    printf 'Content-Disposition: attachment; filename=router-backup-%s.tar.gz\r\n\r\n' "$(date +%Y%m%d-%H%M%S)"
    tar -czf - \
        /etc/config /etc/firewall.user /etc/dnsmasq.d \
        /data/other/wg/wg0.conf \
        2>/dev/null
    exit 0
    ;;

*) _SEG_HIT=0 ;;
esac; _SEG_RC=$?; [ "$_SEG_HIT" = 1 ] && exit "$_SEG_RC"
_SEG_HIT=1
case "$ACTION" in

# ============ 进程监控（on-demand，不占用资源） ============
# 设计：每次调用直接扫 /proc/[pid]/{stat,status}，不依赖 top 的可变宽列。
# 没有任何 cron / daemon / 后台线程 → 用户不开页面就 0 CPU 写入。
# 单个进程详情：完整 cmdline + status 关键字段 + 文件描述符数
proc_detail)
    out_json
    P_into pid; PID=$_PV
    _is_num "$PID" || err "pid 格式错"
    [ ! -d "/proc/$PID" ] && err "进程不存在"
    CMDLINE=$(tr '\0' ' ' 2>/dev/null < "/proc/$PID/cmdline" | jesc)
    if [ -z "$CMDLINE" ]; then
        _comm=""
        { read -r _comm < "/proc/$PID/comm"; } 2>/dev/null
        CMDLINE=$(_jesc_inline "$_comm")
    fi
    STAT=$(grep -E "^(Name|State|Pid|PPid|Threads|VmRSS|VmSize|VmData|VmStk|FDSize):" "/proc/$PID/status" 2>/dev/null | jesc)
    # glob + $# 内建计数统计打开的 fd 数（无匹配时保持字面量 "*" → 归零）
    set -- "/proc/$PID/fd/"*
    FDS=$#
    [ -L "$1" ] || [ -e "$1" ] || FDS=0
    EXE=$(readlink "/proc/$PID/exe" 2>/dev/null | jesc)
    CWD=$(readlink "/proc/$PID/cwd" 2>/dev/null | jesc)
    printf '{"pid":%s,"cmdline":"%s","exe":"%s","cwd":"%s","status":"%s","fd_count":%s}' \
        "$PID" "$CMDLINE" "${EXE:-?}" "${CWD:-?}" "$STAT" "${FDS:-0}"
    ;;

*) _SEG_HIT=0 ;;
esac; _SEG_RC=$?; [ "$_SEG_HIT" = 1 ] && exit "$_SEG_RC"
_SEG_HIT=1
case "$ACTION" in

# ============ IP 连接分析（on-demand） ============
# 单 awk 读取 dhcp.leases 与 nf_conntrack 聚合单个内网 IP 的目的地址/端口/状态与异常标记
ip_connections)
    out_json
    P_into ip; IP=$_PV
    # 严格校验：只允许 RFC1918 内网 IPv4（0 fork case）
    case "$IP" in
        ''|*[!0-9.]*) err "ip 必须是内网 IP" ;;
        192.168.?*|10.?*|172.1[6-9].?*|172.2[0-9].?*|172.3[01].?*) ;;
        *) err "ip 必须是内网 IP" ;;
    esac
    P_into limit; LIMIT=$_PV
    _is_num "$LIMIT" || LIMIT=20
    [ "$LIMIT" -gt 100 ] 2>/dev/null && LIMIT=100
    [ "$LIMIT" -lt 1 ] 2>/dev/null && LIMIT=20

    # 缺失或不可读文件降级 /dev/null，确保返回合法 JSON
    LEASES=/tmp/dhcp.leases; [ -r "$LEASES" ] || LEASES=/dev/null
    CTF=/proc/net/nf_conntrack; [ -r "$CTF" ] || CTF=/dev/null
    awk -v ip="$IP" -v lim="$LIMIT" -v lf="$LEASES" '
        # top-N 选择：反复取最大值并按键降序平局决胜
        function topjson(cnt, keys, nk, fmt, max,   done, out, r, best, bi, i) {
            out = ""
            for (r = 0; r < max && r < nk; r++) {
                best = -1; bi = 0
                for (i = 1; i <= nk; i++)
                    if (!(i in done) && (cnt[keys[i]] > best || (cnt[keys[i]] == best && keys[i] > keys[bi]))) { best = cnt[keys[i]]; bi = i }
                if (bi == 0) break
                done[bi] = 1
                if (r > 0) out = out ","
                out = out sprintf(fmt, keys[bi], best)
            }
            return out
        }
        BEGIN { dpre = "dst=" ip; total = 0; syn = 0 }
        FILENAME == lf {
            if (!lease_done && $3 == ip) {
                lease_done = 1
                host = $4; if (host == "*") host = ""
                gsub(/[^a-zA-Z0-9._-]/, "", host); host = substr(host, 1, 63)
                mac = $2
                if (mac !~ /^[0-9a-fA-F]{2}(:[0-9a-fA-F]{2}){5}$/) mac = ""
            }
            next
        }
        index($0, "src=" ip " ") == 0 { next }
        {
            total++
            if (!($3 in proto)) pk[++pn] = $3
            proto[$3]++
            if (index($0, "SYN_SENT")) syn++
            sdone = 0; ddone = 0; qdone = 0
            for (i = 4; i <= NF; i++) {
                f = $i
                if (!sdone && f ~ /^(ESTABLISHED|TIME_WAIT|CLOSE_WAIT|SYN_SENT|SYN_RECV|FIN_WAIT|LAST_ACK)$/) {
                    if (!(f in state)) sk[++sn] = f
                    state[f]++; sdone = 1; continue
                }
                # UDP 未回复流在 conntrack 中标记为 [UNREPLIED]
                if (!sdone && f == "[UNREPLIED]") {
                    if (!("UNREPLIED" in state)) sk[++sn] = "UNREPLIED"
                    state["UNREPLIED"]++; sdone = 1; continue
                }
                if (!ddone && substr(f, 1, 4) == "dst=") {
                    if (f != dpre) {
                        dv = substr(f, 5)
                        if (!(dv in dst)) dk[++dn] = dv
                        dst[dv]++; ddone = 1
                    }
                    continue
                }
                if (!qdone && substr(f, 1, 6) == "dport=") {
                    qv = substr(f, 7)
                    if (!(qv in dport)) qk[++qn] = qv
                    dport[qv]++; qdone = 1; continue
                }
                if (substr(f, 1, 5) == "mark=" && match(f, /^mark=[0-9]+/)) {
                    mv = substr(f, 1, RLENGTH)
                    if (!(mv in mark)) { mark[mv] = 1; mk[++mn] = mv }
                }
            }
        }
        END {
            marks = ""
            for (r = 0; r < 5 && r < mn; r++) {
                best = ""; bi = 0
                for (i = 1; i <= mn; i++)
                    if (!(i in mdone) && (bi == 0 || mk[i] < best)) { best = mk[i]; bi = i }
                mdone[bi] = 1
                marks = marks best " "
            }
            wan = (marks == "") ? "?" : marks

            pj = topjson(proto, pk, pn, "{\"proto\":\"%s\",\"count\":%d}", pn)
            sj = topjson(state, sk, sn, "{\"state\":\"%s\",\"count\":%d}", sn)
            dj = topjson(dst,   dk, dn, "{\"dst\":\"%s\",\"count\":%d}",   lim)
            qj = topjson(dport, qk, qn, "{\"port\":%s,\"count\":%d}",      lim)

            maxd = 0
            for (i = 1; i <= dn; i++) if (dst[dk[i]] > maxd) maxd = dst[dk[i]]

            flags = ""
            if (total > 500)
                flags = "{\"level\":\"warn\",\"msg\":\"连接数 " total " 超过 500，可能在大量扫描或 P2P\"}"
            if (maxd > 0 && total > 50) {
                pct = int(maxd * 100 / total)
                if (pct > 50) {
                    if (flags != "") flags = flags ","
                    flags = flags "{\"level\":\"info\",\"msg\":\"对单个目的 IP 的连接占 " pct "%，可能是长连接服务\"}"
                }
            }
            if (syn > 50) {
                if (flags != "") flags = flags ","
                flags = flags "{\"level\":\"warn\",\"msg\":\"SYN_SENT 半开连接 " syn " 个，疑似端口扫描\"}"
            }

            printf "{\"ip\":\"%s\",\"hostname\":\"%s\",\"mac\":\"%s\",\"total\":%d,\"wan_marks\":\"%s\",\"by_proto\":[%s],\"by_state\":[%s],\"top_dst\":[%s],\"top_dport\":[%s],\"flags\":[%s]}", \
                ip, (host == "") ? "?" : host, (mac == "") ? "?" : mac, total, wan, pj, sj, dj, qj, flags
        }
    ' "$LEASES" "$CTF" 2>/dev/null
    ;;

# 反向 DNS 批量（最多 10 个）
ip_reverse_lookup)
    out_json
    P_into ips; IPS=$_PV
    RESULTS=""
    COUNT=0
    TMO=""
    command -v timeout >/dev/null 2>&1 && TMO="timeout 2"
    VALID_IPS=$(printf '%s' "$IPS" | awk -F',' '{
        for (i = 1; i <= NF && n < 10; i++)
            if ($i ~ /^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$/) { printf "%s ", $i; n++ }
    }')
    # 并发 nslookup 落私有目录按序号取首匹配，单 awk 汇总；mkdir 失败时回落串行
    _RD="/tmp/_wg_ping.rdns.$$"
    if [ -n "$VALID_IPS" ] && mkdir "$_RD" 2>/dev/null; then
        trap "rm -rf $_RD" EXIT
        _PIDS=""
        _FILES=""
        for ip in $VALID_IPS; do
            COUNT=$((COUNT + 1))
            $TMO nslookup "$ip" > "$_RD/$COUNT" 2>/dev/null &
            _PIDS="$_PIDS $!"
            _FILES="$_FILES $_RD/$COUNT"
        done
        wait $_PIDS
        RESULTS=$(awk -v ips="$VALID_IPS" '
            /name = |Name:/ {
                if (FILENAME in got) next
                n = $NF
                sub(/\.$/, "", n); gsub(/\r/, "", n)
                gsub(/\\/, "\\\\", n); gsub(/"/, "\\\"", n)
                gsub(/[\001-\037]/, "?", n)
                got[FILENAME] = n
            }
            END {
                split(ips, ip, " ")
                for (i = 1; i < ARGC; i++) {
                    n = (ARGV[i] in got) ? got[ARGV[i]] : ""
                    if (n == "") n = "?"
                    printf "%s{\"ip\":\"%s\",\"name\":\"%s\"}", (i > 1 ? "," : ""), ip[i], n
                }
            }' $_FILES 2>/dev/null)
        rm -rf "$_RD"
        trap - EXIT
    else
    for ip in $VALID_IPS; do
        NAME=$($TMO nslookup "$ip" 2>/dev/null | awk '
            /name = |Name:/ {
                n = $NF
                sub(/\.$/, "", n); gsub(/\r/, "", n)
                gsub(/\\/, "\\\\", n); gsub(/"/, "\\\"", n)
                gsub(/[\001-\037]/, "?", n)
                print n; exit
            }')
        [ -z "$NAME" ] && NAME="?"
        RESULTS="${RESULTS:+$RESULTS,}{\"ip\":\"$ip\",\"name\":\"$NAME\"}"
        COUNT=$((COUNT + 1))
    done
    fi
    printf '{"results":[%s],"count":%s}' "$RESULTS" "$COUNT"
    ;;

# ============ 默认 ============
*)
    out_json
    # 截断 + jesc — 防止巨型 action 名字反射放大 + 防止控制字符破 JSON
    # printf 精度截断与 cut -c1-64 同为字节语义（省 1 fork）；先截后转义保证转义序列完整
    SAFE_ACTION=$(printf '%.64s' "$ACTION" | jesc)
    printf '{"ok":false,"error":"未知 action: %s"}' "$SAFE_ACTION"
    ;;

esac
