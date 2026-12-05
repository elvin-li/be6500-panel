#!/bin/sh
# 2026-11-30 Tier 2 OTA-aware hook bind-mounted over /usr/bin/miot_centralctld_hook.sh
# Spins up mi_docker on-demand ONLY during central hub OTA updates, exports the new
# rootfs to /data/other/central_rootfs, shuts down mi_docker, and starts runc miot_central.

export PATH="$PATH:/data/docker"
CONTAINER_NAME=miot_central
IMAGE_NAME=micr.cloud.mioffice.cn/central_software_pack/central_software_pack
RUNC_MGR="/data/usr/optimize/central-runc.sh"
VER_FILE="/data/other/central_rootfs.version"
DISABLE_FLAG="/data/usr/optimize/.disable-runc-central"

centralctl_hook_parse_version(){
    echo "$1" | sed -n 's/^[^0-9]*\([0-9]\+\.[0-9]\+\.[0-9]\+\).*$/\1/p'
}
centralctl_hook_version_get_major(){ echo "$1" | sed -n 's/^\([0-9]\+\)\.[0-9]\+\.[0-9]\+$/\1/p'; }
centralctl_hook_version_get_minor(){ echo "$1" | sed -n 's/^[0-9]\+\.\([0-9]\+\)\.[0-9]\+$/\1/p'; }
centralctl_hook_version_get_revision(){ echo "$1" | sed -n 's/^[0-9]\+\.[0-9]\+\.\([0-9]\+\)$/\1/p'; }

centralctl_hook_compare_version(){
    v1_maj=$(centralctl_hook_version_get_major "$1"); v2_maj=$(centralctl_hook_version_get_major "$2")
    [ "$v1_maj" -gt "$v2_maj" ] && echo "1" && return
    [ "$v2_maj" -gt "$v1_maj" ] && echo "-1" && return
    v1_min=$(centralctl_hook_version_get_minor "$1"); v2_min=$(centralctl_hook_version_get_minor "$2")
    [ "$v1_min" -gt "$v2_min" ] && echo "1" && return
    [ "$v2_min" -gt "$v1_min" ] && echo "-1" && return
    v1_rev=$(centralctl_hook_version_get_revision "$1"); v2_rev=$(centralctl_hook_version_get_revision "$2")
    [ "$v1_rev" -gt "$v2_rev" ] && echo "1" && return
    [ "$v2_rev" -gt "$v1_rev" ] && echo "-1" && return
    echo "0"
}

centralctl_hook_set_ui(){
    [ -z "$1" ] && { echo "UI state not provided for set_ui"; exit 1; }
    if [ "$1" = "ota" ]; then
        /usr/sbin/xqled sys_ota > /dev/null 2>&1
    elif [ "$1" = "normal" ]; then
        /usr/sbin/xqled sys_ok > /dev/null 2>&1
    fi
}

centralctl_hook_update(){
(
flock -x -n 200
if [ "$?" -eq "0" ]; then
    [ -z "$1" ] && { echo "Package not provided for update"; exit 1; }
    killall -9 02_check_central.sh 2>/dev/null

    runc_mode=0
    [ ! -f "$DISABLE_FLAG" ] && [ -x "$RUNC_MGR" ] && runc_mode=1

    touch /tmp/central_normal_stop
    STARTED_DOCKER_TEMP=0
    if [ "$runc_mode" = "1" ] && ! pidof dockerd >/dev/null 2>&1; then
        logger -t central-ota "starting mi_docker temporarily for OTA update..."
        /etc/init.d/mi_docker start >/dev/null 2>&1
        STARTED_DOCKER_TEMP=1
        i=0
        while [ $i -lt 45 ]; do
            [ -S /var/run/docker.sock ] && docker info >/dev/null 2>&1 && break
            sleep 1
            i=$((i + 1))
        done
    fi

    cleanup_temp_docker() {
        if [ "$runc_mode" = "1" ] && [ "$STARTED_DOCKER_TEMP" = "1" ]; then
            /etc/init.d/mi_docker stop >/dev/null 2>&1 || true
            sleep 2
            for d in dockerd containerd; do
                P=$(pidof "$d" 2>/dev/null || true)
                [ -n "$P" ] && kill $P 2>/dev/null || true
            done
        fi
        rm -f /tmp/central_normal_stop
    }

    if [ "$runc_mode" = "1" ] && [ -s "$VER_FILE" ]; then
        version_old=$(cat "$VER_FILE")
    else
        version_old=$(docker image ls "$IMAGE_NAME" | sed -n '2s/\S\+\s\+\(\S\+\)\s\+.*/\1/p')
    fi

    package="$1"
    if [ "$2" != "host_path" ]; then
        package=$(echo "$1" | sed "s/^\/data\//\/data\/other\/central\//")
    fi
    result=$(docker load -i "$package" -q)
    if [ $? -ne 0 ]; then
        echo "Can not load docker image"
        cleanup_temp_docker
        exit 1
    fi
    echo "$result"
    version=$(echo "$result" | sed "s/^.*micr\.cloud\.mioffice\.cn\/central_software_pack\/central_software_pack://")
    if [ "$2" != "host_path" ]; then
        rm -f "$package"
    fi

    version_clean=$(centralctl_hook_parse_version "$version")
    version_old_clean=$(centralctl_hook_parse_version "$version_old")
    if [ -n "$version_clean" ] && [ -n "$version_old_clean" ]; then
        compare_result=$(centralctl_hook_compare_version "$version_clean" "$version_old_clean")
        if [ ! "$compare_result" -gt 0 ]; then
            echo "The image is not newer, abort."
            docker image rm "$IMAGE_NAME:$version" >/dev/null 2>&1 || true
            docker image prune -f >/dev/null 2>&1 || true
            cleanup_temp_docker
            exit 1
        fi
    fi

    miotcentralctl reboot 2>/dev/null || true
    sleep 4

    if [ "$runc_mode" = "1" ]; then
        "$RUNC_MGR" stop || true
    fi
    container_ids=$(docker ps -a --filter "name=$CONTAINER_NAME" -q 2>/dev/null)
    [ -n "$container_ids" ] && docker rm -f $container_ids >/dev/null 2>&1 || true

    image_ids=$(docker image ls "$IMAGE_NAME" --filter "before=$IMAGE_NAME:$version" -q)
    [ -n "$image_ids" ] && docker image rm $image_ids >/dev/null 2>&1 || true
    image_ids=$(docker image ls "$IMAGE_NAME" --filter "since=$IMAGE_NAME:$version" -q)
    [ -n "$image_ids" ] && docker image rm $image_ids >/dev/null 2>&1 || true
    docker image prune -f >/dev/null 2>&1 || true

    if [ "$runc_mode" = "1" ]; then
        "$RUNC_MGR" export_from_docker || {
            logger -t central-ota "ERROR: rootfs export failed during OTA"
            cleanup_temp_docker
            exit 1
        }
        cleanup_temp_docker
        touch /tmp/.central_software_pack_tried_update
        "$RUNC_MGR" start
    else
        touch /tmp/.central_software_pack_tried_update
        central_software_pack.sh start
        rm -f /tmp/central_normal_stop
    fi

    if [ "$2" != "host_path" ]; then
        centralctl_hook_set_ui normal
    fi
fi
) 200>/tmp/centralctl_update.lock
}

centralctl_hook_wait_update(){
(
    if [ -n "$1" ]; then
        flock -s -w "$1" 200
    else
        flock -s -n 200
    fi
    if [ "$?" = "0" ]; then
        echo "Wait update lock acquired"
    else
        echo "Wait update failed"
        exit 1
    fi
) 200>/tmp/centralctl_update.lock
}

case "$1" in
    set_ui)      shift; centralctl_hook_set_ui "$@" ;;
    update)      shift; centralctl_hook_update "$@" ;;
    wait_update) shift; centralctl_hook_wait_update "$@" ;;
    *)           echo "Unsupported method $1"; exit 1 ;;
esac
