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

centralctl_hook_compare_version(){
    _old_ifs="$IFS"
    IFS='.'
    set -- $1 $2
    IFS="$_old_ifs"
    [ "$1" -gt "$4" ] && { echo "1"; return; }
    [ "$4" -gt "$1" ] && { echo "-1"; return; }
    [ "$2" -gt "$5" ] && { echo "1"; return; }
    [ "$5" -gt "$2" ] && { echo "-1"; return; }
    [ "$3" -gt "$6" ] && { echo "1"; return; }
    [ "$6" -gt "$3" ] && { echo "-1"; return; }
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
        version_old=""
        { read -r version_old < "$VER_FILE"; } 2>/dev/null
    else
        version_old=$(docker image ls "$IMAGE_NAME" | sed -n '2s/\S\+\s\+\(\S\+\)\s\+.*/\1/p')
    fi

    package="$1"
    if [ "$2" != "host_path" ]; then
        case "$1" in
            /data/*) package="/data/other/central/${1#/data/}" ;;
        esac
    fi
    result=$(docker load -i "$package" -q)
    if [ $? -ne 0 ]; then
        echo "Can not load docker image"
        cleanup_temp_docker
        exit 1
    fi
    echo "$result"
    version=${result##*micr.cloud.mioffice.cn/central_software_pack/central_software_pack:}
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
