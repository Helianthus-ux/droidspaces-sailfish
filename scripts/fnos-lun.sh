#!/system/bin/sh
# =============================================================================
# fnos-lun.sh — 把 /data 上的镜像文件导出成一块真 SCSI 盘，供 fnOS 容器使用
#
# 原理：LIO target core 的 fileio 后端 + tcm_loop 回环 fabric。
#       fnOS 存储管理只承认 /sys/block/<dev>/device 存在的块设备（真 SCSI 盘），
#       loop / nbd / dm 一律忽略；而 3.18 的 loop 驱动也没有 LO_FLAGS_PARTSCAN，
#       所以必须走 SCSI 这条路。
#
# 用法：
#   fnos-lun.sh            创建/修复虚拟盘（幂等）
#   fnos-lun.sh --status   查看状态与设备名
#   fnos-lun.sh --destroy  销毁（不动镜像文件）
# =============================================================================

IMG=${IMG:-/data/local/Droidspaces/img/fnos-data.img}
NAME=vdisk0
WWN=naa.5001405000000001
# Android 把 configfs 挂在 /config（不是 /sys/kernel/config）
CFG=
CFG_MP=
CTL=
LUN=

mount_cfgfs() {
    for mp in /config /sys/kernel/config; do
        if [ -d "$mp/target/core" ]; then
            CFG=$mp/target; CFG_MP=$mp; break
        fi
    done
    [ -n "$CFG" ] && return 0
    mountpoint -q /sys/kernel/config 2>/dev/null || \
        mount -t configfs none /sys/kernel/config 2>/dev/null
    [ -d /sys/kernel/config/target ] || return 1
    CFG=/sys/kernel/config/target; CFG_MP=/sys/kernel/config
}

set_paths() {
    CTL=$CFG/core/fileio_0/$NAME
    LUN=$CFG/loopback/$WWN/tpgt_1/lun/lun_0
}

# 找出 LIO 导出的那块盘（型号 LIO-ORG / 厂商含 LIO）
find_dev() {
    for d in /sys/block/sd*; do
        [ -e "$d/device/model" ] || continue
        case "$(cat "$d/device/model" 2>/dev/null)" in
        *LIO*|*FILEIO*|*Virtual*) basename "$d"; return 0 ;;
        esac
    done
    return 1
}

case "$1" in
--status)
    mount_cfgfs || { echo "configfs 未挂载 / target core 未编译进内核"; exit 1; }
    set_paths
    echo "configfs: $CFG_MP"
    echo "镜像: $IMG ($(stat -c %s "$IMG" 2>/dev/null || echo 缺失) 字节)"
    echo "LUN : $([ -e "$LUN/$NAME" ] && echo 已导出 || echo 未导出)"
    d=$(find_dev) && echo "设备: /dev/$d ($(cat /sys/block/$d/size) sectors)" || echo "设备: 未出现"
    exit 0
    ;;
--destroy)
    mount_cfgfs || exit 1
    set_paths
    rm -f "$LUN/$NAME" 2>/dev/null
    rmdir "$LUN" 2>/dev/null
    rmdir "$CFG/loopback/$WWN/tpgt_1/nexus" 2>/dev/null
    rmdir "$CFG/loopback/$WWN/tpgt_1" 2>/dev/null
    rmdir "$CFG/loopback/$WWN" 2>/dev/null
    echo 0 > "$CTL/enable" 2>/dev/null
    rmdir "$CTL" 2>/dev/null
    echo "已销毁（镜像文件保留）"
    exit 0
    ;;
esac

[ -f "$IMG" ] || { echo "镜像不存在: $IMG"; exit 1; }
SIZE=$(stat -c %s "$IMG") || exit 1

mount_cfgfs || { echo "configfs 挂载失败 — 内核是否带 TARGET_CORE？"; exit 1; }
set_paths
[ -d "$CFG/core" ] || { echo "target core 不可用 — 内核是否带 TARGET_CORE=y？"; exit 1; }

# --- fileio 后端 ---
mkdir -p "$CTL" 2>/dev/null
if [ ! -e "$CTL/control" ]; then
    echo "创建 fileio 后端失败: $CTL"
    exit 1
fi
# control 需要连写两行：先路径，再大小
echo "fd_dev_name=$IMG" > "$CTL/control" 2>/dev/null
if ! echo "fd_dev_size=$SIZE" > "$CTL/control" 2>/dev/null; then
    echo "设置 fd_dev_size 失败（SELinux 拦截？）"
    exit 1
fi
# --- loopback fabric ---
mkdir -p "$LUN" 2>/dev/null
echo "$WWN" > "$CFG/loopback/$WWN/tpgt_1/nexus" 2>/dev/null
# configfs 只接受相对路径符号链接（绝对路径会 EPERM）；
# 从 lun_0 往上 5 层回到 target 根
[ -e "$LUN/$NAME" ] || (cd "$LUN" && ln -s ../../../../../core/fileio_0/"$NAME" "$NAME")
# 后端必须在 LUN 挂上之后再 enable，否则 info 里一直是 DEACTIVATED
echo 1 > "$CTL/enable" 2>/dev/null

# 等 scsi 总线扫到新盘
i=0
while [ $i -lt 10 ]; do
    d=$(find_dev) && break
    sleep 1
    i=$((i + 1))
done

if [ -n "$d" ]; then
    echo "OK: /dev/$d ($(( $(cat /sys/block/$d/size) / 2097152 )) GiB)"
    echo "MAJOR_MINOR=$(cat /sys/block/$d/dev)"
else
    echo "LUN 已建立，但设备节点未出现；可手动触发扫描："
    echo "  for h in /sys/class/scsi_host/host*/scan; do echo '- - -' > \$h; done"
    exit 2
fi
