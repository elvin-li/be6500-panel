#!/bin/sh
# Copyright (c) 2026 Elvin Li (@elvin-li) — All Rights Reserved. Modification prohibited. See LICENSE.
# Called with the panel's subscription lock held by the caller.
set -eu
umask 077
detect_crash_dir() {
    if [ -n "${CRASHDIR:-}" ] && [ -d "$CRASHDIR" ]; then echo "$CRASHDIR"; return; fi
    if [ -f /etc/profile ]; then
        _cd=$(awk -F'=' '/^export CRASHDIR=|^CRASHDIR=/{v=$2; gsub(/['\''" ]/,"",v); print v; exit}' /etc/profile 2>/dev/null)
        [ -n "$_cd" ] && [ -d "$_cd" ] && { echo "$_cd"; return; }
    fi
    for _d in /data/other_vol/ShellCrash /data/ShellCrash /etc/ShellCrash /usr/share/ShellCrash; do
        [ -d "$_d" ] && { echo "$_d"; return; }
    done
    echo "/data/other_vol/ShellCrash"
}
s=$(detect_crash_dir)
compiler=/data/usr/bin/provider-sync
api="http://127.0.0.1:$1"
work=$(mktemp -d /tmp/shellcrash-align.XXXXXX)
base=$s/yamls/config.yaml
runtime=$(readlink -f "$s/config.yaml")
overlay=$s/yamls/proxy-groups.yaml
saved=$s/configs/web_save
core_bin=/tmp/ShellCrash/CrashCore
[ -x "$core_bin" ] || core_bin="$s/CrashCore"

path_for() {
    case "$1" in
        base) echo "$base";; runtime) echo "$runtime";;
        overlay) echo "$overlay";; saved) echo "$saved";;
    esac
}

install_copy() {
    cp "$1" "$2.sync.$$" && chmod 600 "$2.sync.$$" && mv -f "$2.sync.$$" "$2"
}

load_config() {
    curl -fsS -m 90 -X PUT -H 'Content-Type: application/json' \
        --data-binary "@$1" "$api/configs?force=true" >/dev/null 2>&1
}

installed=
reload_attempted=
cleanup() {
    status=$?
    trap - EXIT HUP INT TERM
    set +e
    if [ "$status" -ne 0 ]; then
        for name in $installed; do
            path=$(path_for "$name")
            if [ -f "$work/$name.absent" ]; then rm -f "$path"
            else install_copy "$work/$name" "$path" || echo "恢复 $name 失败"; fi
        done
        if [ -n "$reload_attempted" ]; then
            load_config "$work/rollback.json" || echo "内核回退失败，请检查 ShellCrash 服务"
        fi
        echo "同步失败，查看上方出错步骤。"
    fi
    for name in base runtime overlay saved; do rm -f "$(path_for "$name").sync.$$"; done
    rm -rf "$work"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

snapshot_core() {
    curl -fsS -m 8 "$api/proxies" -o "$work/groups.json" &&
    curl -fsS -m 8 "$api/providers/proxies" -o "$work/providers.json"
}

cp "$s/configs/providers.cfg" "$work/catalog"
for name in base runtime overlay saved; do
    path=$(path_for "$name")
    if [ -f "$path" ]; then cp "$path" "$work/$name"
    else
        case "$name" in base|runtime) echo "找不到配置 $name"; exit 1;; esac
        : > "$work/$name.absent"; : > "$work/$name"
    fi
done
snapshot_core || { echo "无法读取内核订阅和策略组"; exit 1; }
"$compiler" prepare "$work"
changed=
for name in base runtime overlay saved; do
    cmp -s "$work/$name" "$work/next-$name" || changed="$changed $name"
done
if [ -z "$changed" ] && "$compiler" verify "$work"; then
    echo "已核对保存的订阅和内核策略组，配置一致。"
    exit 0
fi
"$core_bin" -t -d "$s" -f "$work/next-runtime" >"$work/check.log" 2>&1 ||
    { echo "内核校验未通过，保留原配置"; exit 1; }
cmp -s "$s/configs/providers.cfg" "$work/catalog" || { echo "订阅刚刚被改动，请重试"; exit 1; }
for name in base runtime overlay saved; do
    path=$(path_for "$name")
    if [ -f "$work/$name.absent" ]; then [ ! -e "$path" ] || exit 1
    else cmp -s "$work/$name" "$path" || { echo "配置 $name 在校验期间发生变化，请重试"; exit 1; }; fi
done
for name in $changed; do
    install_copy "$work/next-$name" "$(path_for "$name")" || { echo "写入 $name 失败"; exit 1; }
    installed="$name $installed"
done
reload_attempted=1
load_config "$work/reload.json" || { echo "内核未接受热加载"; exit 1; }
snapshot_core && "$compiler" verify "$work" || { echo "热加载后的订阅与策略组未通过复核"; exit 1; }
echo "订阅配置已同步并通过内核复核。"
