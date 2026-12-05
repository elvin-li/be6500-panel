#!/bin/sh
# 2026-11-30 Tier 2 wrapper bind-mounted over /usr/bin/central_software_pack.sh

export PATH="$PATH:/data/docker"
CONTAINER_NAME=miot_central
IMAGE_NAME=micr.cloud.mioffice.cn/central_software_pack/central_software_pack
DEFAULT_IMAGE=/data/central/default_image.tar.xz
PLATFORM_CONFIG=/etc/central_software_pack/platform.conf
EXTERNAL_SOCK_DIR=/tmp/miot_central
CONTAINER_DATA_DIR=/data/other/central
FIRST_START_AFTER_OTA=$([ -f /tmp/.post_ota_boot ] && [ ! -f /tmp/.central_software_pack_tried_update ] && echo "Y")
EXTRA_CONTINAER_OPTIONS="--memory=256m --cpus=1"
RUNC_MGR="/data/usr/optimize/central-runc.sh"
DISABLE_FLAG="/data/usr/optimize/.disable-runc-central"
OTA_LOCK="/tmp/centralctl_update.lock"

use_runc() {
    [ ! -f "$DISABLE_FLAG" ] && [ -x "$RUNC_MGR" ]
}

ota_locked() {
    [ -f "$OTA_LOCK" ] || return 1
    ( flock -s -n 200 ) 200<"$OTA_LOCK" 2>/dev/null && return 1 || return 0
}

central_software_pack_start() {
    if [ -n "$1" ]; then
        sleep "$1"
    fi
    mkdir -p "$EXTERNAL_SOCK_DIR" "$CONTAINER_DATA_DIR"
    if [ -n "$FIRST_START_AFTER_OTA" ]; then
        touch /tmp/.central_software_pack_tried_update
        echo "Try update image after ota reboot"
        miot_centralctld_hook.sh update "$DEFAULT_IMAGE" host_path && exit 0
    fi
    if use_runc; then
        # If an OTA update is currently running (temporarily started mi_docker), skip 10-central.sh race!
        if ota_locked; then
            echo "OTA update in progress, skipping central_software_pack_start"
            exit 0
        fi
        "$RUNC_MGR" start
        exit $?
    fi
    # Stock docker fallback
    container_id=$(docker ps --filter "name=$CONTAINER_NAME" -q)
    [ -n "$container_id" ] && { echo "Central software pack is already running"; exit 1; }
    container_id=$(docker ps -a --filter "name=$CONTAINER_NAME" -q -l)
    [ -n "$container_id" ] && { echo "Restart stopped central software pack"; docker restart "$container_id"; exit 0; }
    image_id=$(docker image ls "$IMAGE_NAME" -q)
    if [ -z "$image_id" ]; then
        docker load -i "$DEFAULT_IMAGE" || { echo "Can not load the default image"; exit 1; }
    fi
    image_id=$(docker image ls "$IMAGE_NAME" -q | head -n 1)
    docker run -d $EXTRA_CONTINAER_OPTIONS --restart=unless-stopped --network=host --tmpfs /tmp --tmpfs /run -v /etc/timezone:/etc/timezone:ro -v /etc/localtime:/etc/localtime:ro -v "$PLATFORM_CONFIG:/etc/platform.conf:ro" -v "$EXTERNAL_SOCK_DIR:/tmp/external" -v /var/run/mdnsd:/var/run/mdnsd -v "$CONTAINER_DATA_DIR:/data" --name "$CONTAINER_NAME" "$image_id" busybox init
}

central_software_pack_stop() {
    if use_runc; then
        "$RUNC_MGR" stop
        return $?
    fi
    container_id=$(docker ps --filter "name=$CONTAINER_NAME" -q)
    [ -n "$container_id" ] && docker stop "$container_id"
}

central_software_pack_rm() {
    if use_runc; then
        "$RUNC_MGR" stop
    fi
    if [ -S /var/run/docker.sock ]; then
        container_id=$(docker ps --filter "name=$CONTAINER_NAME" -a -q 2>/dev/null)
        [ -n "$container_id" ] && docker rm -f "$container_id"
    fi
    rm -rf "$CONTAINER_DATA_DIR"
}

case "$1" in
    start) shift; central_software_pack_start "$@" ;;
    stop)  shift; central_software_pack_stop "$@" ;;
    rm)    shift; central_software_pack_rm "$@" ;;
    *)     echo "Unsupported method $1"; exit 1 ;;
esac
