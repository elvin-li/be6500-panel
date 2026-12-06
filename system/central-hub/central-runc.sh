#!/bin/sh
# Copyright (c) 2026 Elvin Li (@elvin-li) — All Rights Reserved. Modification prohibited. See LICENSE.
# 2026-11-30 Tier 2: Run miot_central directly via /data/docker/runc (0 MB daemon overhead)
# + tmpfs overlayfs over read-only /data/other/central_rootfs (0 flash wear during runtime)
# + on-demand mi_docker only during OTA updates.
# Hardened for MiWiFi BE6500Pro boot timeline:
#   S19firewall(auto_start/auto_vlan) -> S50cron -> S91miio_central_base ->
#   S96mi_docker(verify_extra_mtd ~18s + 10-central 15s) -> S99boot_check(/tmp/boot_check_done)
#   -> auto_vlan network restart (~t=77..124s).

export PATH="/usr/sbin:/usr/bin:/sbin:/bin:/data/docker"

BASE="/data/usr/optimize"
ROOTFS="/data/other/central_rootfs"
VER_FILE="/data/other/central_rootfs.version"
RUNC="/data/docker/runc"
RUNC_ROOT="/tmp/runc_state"
RUN_BASE="/tmp/miot_central_runc"
BUNDLE="$RUN_BASE/bundle"
MERGED="$RUN_BASE/merged"
CONTAINER="miot_central"
IMAGE_NAME="micr.cloud.mioffice.cn/central_software_pack/central_software_pack"
DISABLE_FLAG="$BASE/.disable-runc-central"
ORIG_CHECK_BAK="$BASE/orig_02_check_central.sh"
LOCK_FILE="/tmp/central-runc.lock"
OTA_LOCK="/tmp/centralctl_update.lock"

logi() { logger -t central-runc "$*"; echo "[central-runc] $*"; }

read_uptime_sec() {
    UP_SEC=""
    { read -r UP_SEC _ < /proc/uptime; } 2>/dev/null
    UP_SEC=${UP_SEC%%.*}
    case "$UP_SEC" in ''|*[!0-9]*) UP_SEC=999 ;; esac
}

read_line() {
    _RL="$2"
    if [ -f "$1" ]; then
        _RL=""
        { read -r _RL < "$1"; } 2>/dev/null
    fi
}

is_running() {
    [ -x "$RUNC" ] || return 1
    "$RUNC" --root "$RUNC_ROOT" state "$CONTAINER" 2>/dev/null | grep -q '"status":[[:space:]]*"running"'
}

ota_in_progress() {
    [ -f "$OTA_LOCK" ] || return 1
    ( flock -s -n 200 ) 200<"$OTA_LOCK" 2>/dev/null && return 1 || return 0
}

mi_docker_boot_verifying() {
    pgrep -f "S96mi_docker" >/dev/null 2>&1
}

patch_mi_docker_gogc() {
    if [ -f /etc/init.d/mi_docker ] && ! grep -q 'GOGC=20' /etc/init.d/mi_docker; then
        sed -i 's|procd_set_param env PATH="$PATH:$DOCKER_BIN"|procd_set_param env PATH="$PATH:$DOCKER_BIN" GOGC=20|' /etc/init.d/mi_docker
        logi "patched /etc/init.d/mi_docker with GOGC=20"
    fi
}

install_hooks() {
    patch_mi_docker_gogc
    if [ -f /etc/periodic/02_check_central.sh ] && [ ! -f "$ORIG_CHECK_BAK" ] && ! grep -q "central-runc" /etc/periodic/02_check_central.sh 2>/dev/null; then
        cp -p /etc/periodic/02_check_central.sh "$ORIG_CHECK_BAK"
        logi "backed up factory /etc/periodic/02_check_central.sh"
    fi
    if [ -f "$BASE/02_check_central.sh" ] && ! cmp -s "$BASE/02_check_central.sh" /etc/periodic/02_check_central.sh; then
        cp -f "$BASE/02_check_central.sh" /etc/periodic/02_check_central.sh
        chmod 755 /etc/periodic/02_check_central.sh
        logi "installed runc-aware /etc/periodic/02_check_central.sh"
    fi
    for s in central_software_pack.sh miot_centralctld_hook.sh; do
        if [ -x "$BASE/$s" ] && ! grep -q " /usr/bin/$s " /proc/mounts 2>/dev/null; then
            mount --bind "$BASE/$s" "/usr/bin/$s" && logi "bind-mounted /usr/bin/$s"
        fi
    done
}

uninstall_hooks() {
    for s in central_software_pack.sh miot_centralctld_hook.sh; do
        if grep -q " /usr/bin/$s " /proc/mounts 2>/dev/null; then
            umount "/usr/bin/$s" 2>/dev/null || umount -l "/usr/bin/$s" 2>/dev/null || true
            logi "unmounted /usr/bin/$s"
        fi
    done
    if [ -f "$ORIG_CHECK_BAK" ]; then
        cp -f "$ORIG_CHECK_BAK" /etc/periodic/02_check_central.sh
        chmod 755 /etc/periodic/02_check_central.sh
        logi "restored factory /etc/periodic/02_check_central.sh"
    elif [ -f /rom/etc/periodic/02_check_central.sh ]; then
        cp -f /rom/etc/periodic/02_check_central.sh /etc/periodic/02_check_central.sh
        chmod 755 /etc/periodic/02_check_central.sh
        logi "restored /rom stock /etc/periodic/02_check_central.sh"
    fi
}

sync_rootfs_if_docker_newer() {
    # If dockerd is currently alive (e.g. after a MiWiFi ROM OTA updated default_image.tar.xz),
    # sync /data/other/central_rootfs when Docker's image tag differs from central_rootfs.version.
    [ -S /var/run/docker.sock ] || return 0
    dk_tag=$(/data/docker/docker image ls "$IMAGE_NAME" --format '{{.Tag}}' 2>/dev/null | head -n 1)
    [ -n "$dk_tag" ] || return 0
    read_line "$VER_FILE" ""; cur_tag="$_RL"
    if [ ! -x "$ROOTFS/bin/busybox" ] || [ "$dk_tag" != "$cur_tag" ]; then
        logi "docker image tag ($dk_tag) != rootfs ($cur_tag), syncing rootfs..."
        export_from_docker || logi "WARN: rootfs sync failed, keeping existing rootfs ($cur_tag)"
    fi
}

stop_docker_clean() {
    if [ -S /var/run/docker.sock ] && /data/docker/docker ps 2>/dev/null | grep -qsw "$CONTAINER"; then
        logi "stopping docker container $CONTAINER cleanly..."
        /data/docker/docker stop -t 6 "$CONTAINER" >/dev/null 2>&1 || true
    fi
    if pidof dockerd >/dev/null 2>&1 || pidof containerd >/dev/null 2>&1; then
        logi "stopping mi_docker (dockerd + containerd)..."
        /etc/init.d/mi_docker stop >/dev/null 2>&1 || true
        i=0
        while [ $i -lt 15 ]; do
            pidof dockerd >/dev/null 2>&1 || pidof containerd >/dev/null 2>&1 || break
            sleep 1
            i=$((i + 1))
        done
        for d in dockerd containerd; do
            P=$(pidof "$d" 2>/dev/null || true)
            [ -n "$P" ] && kill $P 2>/dev/null || true
        done
        sleep 1
    fi
}

start_docker_wait() {
    patch_mi_docker_gogc
    if ! pidof dockerd >/dev/null 2>&1; then
        logi "starting mi_docker temporarily..."
        /etc/init.d/mi_docker start >/dev/null 2>&1
    fi
    i=0
    while [ $i -lt 45 ]; do
        if [ -S /var/run/docker.sock ] && /data/docker/docker info >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
        i=$((i + 1))
    done
    logi "ERROR: dockerd did not become ready within 45s"
    return 1
}

export_from_docker() {
    IMG_LINE=$(/data/docker/docker image ls "$IMAGE_NAME" --format '{{.ID}} {{.Tag}}' 2>/dev/null | head -n 1)
    IMG_ID=${IMG_LINE%% *}
    IMG_TAG=${IMG_LINE#"$IMG_ID"}
    IMG_TAG=${IMG_TAG# }
    [ -n "$IMG_ID" ] || { logi "ERROR: no $IMAGE_NAME image in docker"; return 1; }
    logi "exporting image $IMG_ID ($IMG_TAG) -> $ROOTFS..."
    rm -rf "${ROOTFS}.new"
    mkdir -p "${ROOTFS}.new"
    CID=$(/data/docker/docker create "$IMG_ID" busybox init) || return 1
    /data/docker/docker export "$CID" | tar -xpf - -C "${ROOTFS}.new"
    RC=$?
    /data/docker/docker rm -f "$CID" >/dev/null 2>&1 || true
    if [ "$RC" -ne 0 ] || [ ! -x "${ROOTFS}.new/bin/busybox" ]; then
        rm -rf "${ROOTFS}.new"
        logi "ERROR: docker export failed (rc=$RC)"
        return 1
    fi
    rm -rf "${ROOTFS}.old"
    [ -d "$ROOTFS" ] && mv "$ROOTFS" "${ROOTFS}.old"
    mv "${ROOTFS}.new" "$ROOTFS"
    rm -rf "${ROOTFS}.old"
    echo "${IMG_TAG:-unknown}" > "$VER_FILE"
    logi "exported $IMG_TAG successfully"
    return 0
}

write_bundle_config() {
    cat > "$RUN_BASE/hostname" <<'EOF_H'
XiaoQiang
EOF_H
    cat > "$RUN_BASE/hosts" <<'EOF_HOSTS'
127.0.0.1 localhost

::1     localhost ip6-localhost ip6-loopback
ff02::1 ip6-allnodes
ff02::2 ip6-allrouters
EOF_HOSTS
    : > "$RUN_BASE/resolv.conf"

    cat > "$BUNDLE/config.json" <<'EOF_JSON'
{"ociVersion":"1.0.2-dev","process":{"user":{"uid":0,"gid":0,"additionalGids":[10]},"args":["busybox","init"],"env":["PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin","HOSTNAME=XiaoQiang","HOME=/root"],"cwd":"/","capabilities":{"bounding":["CAP_CHOWN","CAP_DAC_OVERRIDE","CAP_FSETID","CAP_FOWNER","CAP_MKNOD","CAP_NET_RAW","CAP_SETGID","CAP_SETUID","CAP_SETFCAP","CAP_SETPCAP","CAP_NET_BIND_SERVICE","CAP_SYS_CHROOT","CAP_KILL","CAP_AUDIT_WRITE"],"effective":["CAP_CHOWN","CAP_DAC_OVERRIDE","CAP_FSETID","CAP_FOWNER","CAP_MKNOD","CAP_NET_RAW","CAP_SETGID","CAP_SETUID","CAP_SETFCAP","CAP_SETPCAP","CAP_NET_BIND_SERVICE","CAP_SYS_CHROOT","CAP_KILL","CAP_AUDIT_WRITE"],"permitted":["CAP_CHOWN","CAP_DAC_OVERRIDE","CAP_FSETID","CAP_FOWNER","CAP_MKNOD","CAP_NET_RAW","CAP_SETGID","CAP_SETUID","CAP_SETFCAP","CAP_SETPCAP","CAP_NET_BIND_SERVICE","CAP_SYS_CHROOT","CAP_KILL","CAP_AUDIT_WRITE"]},"oomScoreAdj":0},"root":{"path":"/tmp/miot_central_runc/merged"},"hostname":"XiaoQiang","mounts":[{"destination":"/proc","type":"proc","source":"proc","options":["nosuid","noexec","nodev"]},{"destination":"/dev","type":"tmpfs","source":"tmpfs","options":["nosuid","strictatime","mode=755","size=65536k"]},{"destination":"/dev/pts","type":"devpts","source":"devpts","options":["nosuid","noexec","newinstance","ptmxmode=0666","mode=0620","gid=5"]},{"destination":"/sys","type":"sysfs","source":"sysfs","options":["nosuid","noexec","nodev","ro"]},{"destination":"/sys/fs/cgroup","type":"cgroup","source":"cgroup","options":["ro","nosuid","noexec","nodev"]},{"destination":"/dev/mqueue","type":"mqueue","source":"mqueue","options":["nosuid","noexec","nodev"]},{"destination":"/dev/shm","type":"tmpfs","source":"shm","options":["nosuid","noexec","nodev","mode=1777","size=67108864"]},{"destination":"/data","type":"bind","source":"/data/other/central","options":["rbind","rprivate"]},{"destination":"/tmp","type":"tmpfs","source":"tmpfs","options":["noexec","nosuid","nodev","rprivate"]},{"destination":"/run","type":"tmpfs","source":"tmpfs","options":["noexec","nosuid","nodev","rprivate"]},{"destination":"/etc/localtime","type":"bind","source":"/etc/localtime","options":["rbind","ro","rprivate"]},{"destination":"/etc/platform.conf","type":"bind","source":"/etc/central_software_pack/platform.conf","options":["rbind","ro","rprivate"]},{"destination":"/etc/resolv.conf","type":"bind","source":"/tmp/miot_central_runc/resolv.conf","options":["rbind","rprivate"]},{"destination":"/etc/hostname","type":"bind","source":"/tmp/miot_central_runc/hostname","options":["rbind","rprivate"]},{"destination":"/etc/hosts","type":"bind","source":"/tmp/miot_central_runc/hosts","options":["rbind","rprivate"]},{"destination":"/etc/timezone","type":"bind","source":"/etc/timezone","options":["rbind","ro","rprivate"]},{"destination":"/tmp/external","type":"bind","source":"/tmp/miot_central","options":["rbind","rprivate"]},{"destination":"/var/run/mdnsd","type":"bind","source":"/var/run/mdnsd","options":["rbind","rprivate"]}],"hooks":{},"linux":{"resources":{"devices":[{"allow":false,"access":"rwm"},{"allow":true,"type":"c","major":1,"minor":5,"access":"rwm"},{"allow":true,"type":"c","major":1,"minor":3,"access":"rwm"},{"allow":true,"type":"c","major":1,"minor":9,"access":"rwm"},{"allow":true,"type":"c","major":1,"minor":8,"access":"rwm"},{"allow":true,"type":"c","major":5,"minor":0,"access":"rwm"},{"allow":true,"type":"c","major":5,"minor":1,"access":"rwm"},{"allow":false,"type":"c","major":10,"minor":229,"access":"rwm"}],"memory":{"limit":268435456,"disableOOMKiller":false},"cpu":{"shares":0,"quota":100000,"period":100000},"blockIO":{"weight":0}},"cgroupsPath":"/miot_central_runc","namespaces":[{"type":"mount"},{"type":"uts"},{"type":"pid"},{"type":"ipc"}],"maskedPaths":["/proc/asound","/proc/acpi","/proc/kcore","/proc/keys","/proc/latency_stats","/proc/timer_list","/proc/timer_stats","/proc/sched_debug","/proc/scsi","/sys/firmware"],"readonlyPaths":["/proc/bus","/proc/fs","/proc/irq","/proc/sys","/proc/sysrq-trigger"]}}
EOF_JSON
}

cleanup_runc_state() {
    "$RUNC" --root "$RUNC_ROOT" delete -f "$CONTAINER" >/dev/null 2>&1 || true
    if grep -q " $MERGED " /proc/mounts 2>/dev/null; then
        umount "$MERGED" 2>/dev/null || umount -l "$MERGED" 2>/dev/null || true
    fi
    rm -rf "$RUN_BASE"
}

do_stop() {
    if is_running; then
        logi "stopping runc $CONTAINER..."
        "$RUNC" --root "$RUNC_ROOT" kill "$CONTAINER" SIGTERM >/dev/null 2>&1 || true
        i=0
        while [ $i -lt 5 ]; do
            is_running || break
            sleep 1
            i=$((i + 1))
        done
        if is_running; then
            "$RUNC" --root "$RUNC_ROOT" kill --all "$CONTAINER" SIGKILL >/dev/null 2>&1 || true
            sleep 1
        fi
    fi
    cleanup_runc_state
}

do_start() {
    if is_running; then
        return 0
    fi
    if [ ! -x "$ROOTFS/bin/busybox" ]; then
        logi "ERROR: $ROOTFS missing /bin/busybox"
        return 1
    fi
    for _hp in /etc/central_software_pack/platform.conf /etc/localtime /etc/timezone; do
        if [ ! -e "$_hp" ]; then
            logi "ERROR: missing host bind path $_hp (OTA layout may have changed)"
            return 1
        fi
    done
    mkdir -p /tmp/miot_central /data/other/central "$RUNC_ROOT"
    i=0
    while [ ! -S /var/run/mdnsd ] && [ $i -lt 20 ]; do
        sleep 1
        i=$((i + 1))
    done
    [ -S /var/run/mdnsd ] || { logi "ERROR: /var/run/mdnsd missing"; return 1; }

    cleanup_runc_state
    mkdir -p "$RUN_BASE/upper" "$RUN_BASE/work" "$MERGED" "$BUNDLE"

    mount -t overlay overlay -o "lowerdir=$ROOTFS,upperdir=$RUN_BASE/upper,workdir=$RUN_BASE/work" "$MERGED" || {
        logi "ERROR: overlayfs mount failed"
        return 1
    }

    write_bundle_config
    [ -f /sys/fs/cgroup/cgroup.clone_children ] && echo 1 > /sys/fs/cgroup/cgroup.clone_children 2>/dev/null || true

    if ! "$RUNC" --root "$RUNC_ROOT" run -d -b "$BUNDLE" "$CONTAINER" </dev/null >/dev/null 2>/tmp/central-runc-last.err 9>&- 200>&-; then
        logi "ERROR: runc run failed"
        do_stop
        return 1
    fi

    i=0
    while [ $i -lt 25 ]; do
        if is_running && [ -S /tmp/miot_central/bridge_service.sock ]; then
            read_line "$VER_FILE" ""
            logi "runc $CONTAINER UP after ${i}s (ver=$_RL)"
            return 0
        fi
        sleep 1
        i=$((i + 1))
    done
    if is_running; then
        logi "runc $CONTAINER running (sockets still initializing)"
        return 0
    fi
    logi "ERROR: runc $CONTAINER exited unexpectedly"
    do_stop
    return 1
}

do_ensure() {
    [ -f "$DISABLE_FLAG" ] && return 0
    [ "$(uci -q get miio_ot.ot.bound)" = "1" ] || return 0
    ota_in_progress && return 0

    install_hooks

    # Guard against */10 cron apply.sh firing mid-boot before S99boot_check,
    # S96mi_docker verify_extra_mtd, and auto_vlan network restart finish!
    read_uptime_sec
    if [ ! -f /tmp/boot_check_done ] || [ "$UP_SEC" -lt 135 ] 2>/dev/null || mi_docker_boot_verifying; then
        return 0
    fi

    if is_running; then
        if pidof dockerd >/dev/null 2>&1 || pidof containerd >/dev/null 2>&1; then
            sync_rootfs_if_docker_newer
            touch /tmp/central_normal_stop
            stop_docker_clean
            rm -f /tmp/central_normal_stop
        fi
        return 0
    fi

    touch /tmp/central_normal_stop
    if pidof dockerd >/dev/null 2>&1; then
        sync_rootfs_if_docker_newer
    elif [ ! -x "$ROOTFS/bin/busybox" ]; then
        start_docker_wait && export_from_docker || {
            logi "ERROR: could not export rootfs; keeping stock mi_docker"
            rm -f /tmp/central_normal_stop
            return 1
        }
    fi
    stop_docker_clean
    if do_start; then
        rm -f /tmp/central_normal_stop
        cnt=$(nvram get other_format_count 2>/dev/null || echo 0)
        if [ "${cnt:-0}" -gt 0 ] 2>/dev/null; then
            nvram set other_format_count=0
            nvram commit
        fi
        return 0
    else
        logi "FAIL-SAFE: runc start failed, restoring stock mi_docker!"
        uninstall_hooks
        /etc/init.d/mi_docker start >/dev/null 2>&1 || true
        sleep 10
        rm -f /tmp/central_normal_stop
        return 1
    fi
}

do_boot_ensure() {
    [ -f "$DISABLE_FLAG" ] && return 0
    # 1. Early patch mi_docker GOGC=20 & install hooks before S96mi_docker starts
    install_hooks

    # 2. Wait cleanly for ALL MiWiFi boot milestones:
    #    - /tmp/boot_check_done (S99boot_check finished, flag_boot_success=1, PHYs UP)
    #    - /tmp/central.digest non-empty & S96mi_docker verify_extra_mtd finished
    #    - /var/run/mdnsd & miotcentralctld alive (S91miio_central_base)
    #    - br-lan IPv4 ready & uptime >= 135s (after auto_vlan network restart + 10-central 15s)
    #    - no post-OTA update lock held
    i=0
    while [ $i -lt 180 ]; do
        read_uptime_sec
        if [ -f /tmp/boot_check_done ] && \
           [ -s /tmp/central.digest ] && \
           ! mi_docker_boot_verifying && \
           [ -S /var/run/mdnsd ] && \
           pidof miotcentralctld >/dev/null 2>&1 && \
           ip -4 addr show dev br-lan 2>/dev/null | grep -q 'inet ' && \
           [ "$UP_SEC" -ge 135 ] 2>/dev/null && \
           ! ota_in_progress; then
            break
        fi
        sleep 3
        i=$((i + 3))
    done

    exec 9>>"$LOCK_FILE"
    flock -w 60 9 || { logi "ERROR: lock busy (boot_ensure)"; return 1; }
    do_ensure
}

do_rollback() {
    logi "rolling back Tier 2 to stock mi_docker..."
    touch "$DISABLE_FLAG"
    touch /tmp/central_normal_stop
    do_stop
    uninstall_hooks
    /etc/init.d/mi_docker start >/dev/null 2>&1 || true
    i=0
    while [ $i -lt 45 ]; do
        if [ -S /var/run/docker.sock ] && /data/docker/docker ps 2>/dev/null | grep -qsw "$CONTAINER"; then
            logi "rollback complete: stock docker $CONTAINER UP after ${i}s"
            rm -f /tmp/central_normal_stop
            return 0
        fi
        sleep 1
        i=$((i + 1))
    done
    /usr/bin/central_software_pack.sh start >/dev/null 2>&1 || true
    sleep 5
    rm -f /tmp/central_normal_stop
    logi "rollback finished (check docker ps)"
    return 0
}

detect_mihub() {
    loc_run=false
    is_running && loc_run=true
    read_line "$VER_FILE" "unknown"; ver="$_RL"
    role=secondary
    active_ip=""
    if [ "$loc_run" = "true" ]; then
        if "$RUNC" --root "$RUNC_ROOT" exec "$CONTAINER" busybox ps </dev/null 2>/dev/null | awk '!/secondary/ && /\/usr\/sbin\/nginx -c/{f=1; exit} END{exit !f}'; then
            role=primary
            active_ip=127.0.0.1
        fi
    fi
    if [ -z "$active_ip" ]; then
        peer=$(netstat -nt 2>/dev/null | awk '$5 ~ /:18883$/ && $6 == "ESTABLISHED" { sub(/:.*/, "", $5); print $5; exit }')
        [ -n "$peer" ] && active_ip="$peer"
    fi
    if [ -z "$active_ip" ] && [ -f /tmp/mihub_last_primary_ip ]; then
        read_line /tmp/mihub_last_primary_ip ""; active_ip="$_RL"
    fi
    [ -z "$active_ip" ] && active_ip=127.0.0.1
    [ "$active_ip" != "127.0.0.1" ] && printf '%s\n' "$active_ip" > /tmp/mihub_last_primary_ip 2>/dev/null || true
    printf '%s %s %s %s\n' "$role" "$active_ip" "$loc_run" "$ver"
}

sync_mihub_upstream() {
    set -- $(detect_mihub)
    _role=$1; _aip=$2
    case "$_aip" in *[!0-9.]*|"") _aip=127.0.0.1 ;; esac
    LOC_F=/tmp/nginx-mihub-loc.conf
    read_line /tmp/mihub_active_upstream ""; CUR_TARGET="$_RL"
    if [ "$CUR_TARGET" = "$_aip:8086" ] && [ -s "$LOC_F" ]; then
        return 0
    fi
    cat > "${LOC_F}.tmp.$$" <<EOF_MLOC
location = /mihub {
    return 301 /mihub/;
}
location ^~ /mihub/ {
    set \$w2a_tok "__none__";
    if (\$http_cookie ~* "(?:^|;\\s*)w2a_tok=([0-9a-f]{40})(?:;|$)") {
        set \$w2a_tok \$1;
    }
    if (!-f /tmp/wan2admin_tokens/\$w2a_tok) {
        return 401;
    }
    set \$conn_hdr "";
    if (\$http_upgrade != "") {
        set \$conn_hdr "upgrade";
    }
    proxy_http_version 1.1;
    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header Connection \$conn_hdr;
    proxy_set_header Host $_aip:8086;
    proxy_read_timeout 86400s;
    proxy_send_timeout 86400s;
    proxy_buffering off;
    proxy_hide_header X-Frame-Options;
    add_header X-Frame-Options SAMEORIGIN always;
    add_header Content-Security-Policy "frame-ancestors 'self'" always;
    proxy_pass http://$_aip:8086/;
}
EOF_MLOC
    mv -f "${LOC_F}.tmp.$$" "$LOC_F"
    printf '%s\n' "$_aip:8086" > /tmp/mihub_active_upstream
    if [ -f /etc/nginx/conf.d/7777.conf ] && /usr/sbin/nginx -t >/dev/null 2>&1; then
        /usr/sbin/nginx -s reload >/dev/null 2>&1 || true
    fi
}

cmd="${1:-status}"
case "$cmd" in
    mihub_info)
        sync_mihub_upstream >/dev/null 2>&1 || true
        detect_mihub
        exit 0
        ;;
    sync_mihub_upstream)
        sync_mihub_upstream
        exit $?
        ;;
    is_running)
        is_running
        exit $?
        ;;
    boot_ensure)
        do_boot_ensure
        exit $?
        ;;
    status)
        if is_running; then
            read_line "$VER_FILE" ""
            echo "runc miot_central: RUNNING (ver=$_RL)"
            "$RUNC" --root "$RUNC_ROOT" exec "$CONTAINER" busybox ps </dev/null 2>/dev/null | head -n 40
        else
            echo "runc miot_central: STOPPED"
        fi
        echo "dockerd pid: $(pidof dockerd 2>/dev/null || echo none)"
        echo "containerd pid: $(pidof containerd 2>/dev/null || echo none)"
        ;;
    start|stop|restart|ensure|switch_to_runc|export_from_docker|rollback_to_docker|install_hooks)
        exec 9>>"$LOCK_FILE"
        flock -w 60 9 || { logi "ERROR: lock busy"; exit 1; }
        case "$cmd" in
            start) do_start ;;
            stop) do_stop ;;
            restart) do_stop; do_start ;;
            ensure|switch_to_runc) do_ensure ;;
            export_from_docker) export_from_docker ;;
            rollback_to_docker) do_rollback ;;
            install_hooks) install_hooks ;;
        esac
        ;;
    *)
        echo "Usage: $0 {start|stop|restart|status|is_running|boot_ensure|ensure|switch_to_runc|export_from_docker|rollback_to_docker}"
        exit 1
        ;;
esac
