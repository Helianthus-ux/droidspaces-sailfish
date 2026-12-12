#!/bin/sh
# mkfs.ext4 垫片（fnOS 专用）
#
# 飞牛建存储池时执行：
#     mkfs.ext4 -O project,quota,bigalloc -F /dev/dm-0
#
# 但本机内核是 3.18，ext4 的 project quota（RO_COMPAT 0x2000）是 Linux 4.5
# 才进主线的，挂载时会直接失败：
#     EXT4-fs (dm-0): couldn't mount RDWR because of unsupported optional
#                     features (2000)
# 所以这里把 -O 列表里的 project / ^project 去掉，其余参数原样透传。
# 代价：飞牛的按用户配额功能不可用，存储池本身读写正常。
REAL=/usr/sbin/mkfs.ext4

[ -x "$REAL" ] || REAL=/sbin/mkfs.ext4

strip() {
    while [ $# -gt 0 ]; do
        cur=$1
        shift
        case $cur in
        -O)
            [ $# -gt 0 ] || { printf '%s\n' "$cur"; break; }
            opt=$1
            shift
            new=""
            IFS=,
            for f in $opt; do
                case $f in
                project|^project|+project) ;;
                *) new=${new:+$new,}$f ;;
                esac
            done
            unset IFS
            if [ -n "$new" ]; then
                printf '%s\n' "-O"
                printf '%s\n' "$new"
            fi
            ;;
        -O*)
            opt=${cur#-O}
            new=""
            IFS=,
            for f in $opt; do
                case $f in
                project|^project|+project) ;;
                *) new=${new:+$new,}$f ;;
                esac
            done
            unset IFS
            [ -n "$new" ] && printf '%s\n' "-O$new"
            ;;
        *)
            printf '%s\n' "$cur"
            ;;
        esac
    done
}

oldifs=$IFS
IFS='
'
set -- $(strip "$@")
IFS=$oldifs

exec "$REAL" "$@"
