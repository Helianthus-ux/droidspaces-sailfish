#!/bin/sh
# fnos-devwatch.sh — 容器内没有 udev，内核建好块设备后不会自动生成 /dev 节点。
# 这里每秒扫一次，补齐三类节点：
#   1) /proc/mdstat 里的 mdN   -> /dev/mdN   (块设备主号 9，次号 N)
#   2) LIO 导出的虚拟盘 sdX     -> /dev/sdX 及 sdX1..sdX8 (主号 8，次号连续递增)
#   3) LVM 逻辑卷 dmN           -> /dev/dmN  (主号/次号从 /sys/block/dmN/dev 读)
# 飞牛的建池流程会直接对 /dev/dm-0 调 mkfs.ext4，缺这个节点就会报
# "makefs_ext4_with_quota failed"。
while :; do
    for m in $(awk '/^md[0-9]+/ {print $1}' /proc/mdstat 2>/dev/null); do
        [ -e "/dev/$m" ] || mknod "/dev/$m" b 9 "${m#md}" 2>/dev/null
    done

    for d in /sys/block/sd*; do
        [ -r "$d/device/model" ] || continue
        case "$(cat "$d/device/model" 2>/dev/null)" in
        *FILEIO*|*LIO*|*Virtual*)
            dev=${d##*/}
            mm=$(cat "$d/dev" 2>/dev/null) || continue
            maj=${mm%:*}
            min=${mm#*:}
            [ -e "/dev/$dev" ] || mknod "/dev/$dev" b "$maj" "$min" 2>/dev/null
            i=1
            while [ "$i" -le 8 ]; do
                [ -e "/dev/$dev$i" ] || mknod "/dev/$dev$i" b "$maj" $((min + i)) 2>/dev/null
                i=$((i + 1))
            done
            ;;
        esac
    done

    for d in /sys/block/dm-*; do
        [ -d "$d" ] || continue
        dev=${d##*/}
        mm=$(cat "$d/dev" 2>/dev/null) || continue
        maj=${mm%:*}
        min=${mm#*:}
        [ -e "/dev/$dev" ] || mknod "/dev/$dev" b "$maj" "$min" 2>/dev/null
    done

    sleep 1
done
