#!/bin/sh
# mount 垫片（fnOS 专用）
#
# 处理两类内核不支持的调用：
#
# 1) 飞牛优先按 btrfs 挂载存储池：
#        mount -t btrfs -o trimacl /dev/dm-0 /vol1
#    但 3.18 内核没有 btrfs，直接返回 32；若此时目录已被挂上，就报
#    「挂载点已存在」。这里改成按设备真实文件系统类型挂载
#    （blkid 探测，通常为 ext4），使这一步正常成功。
#
# 2) 飞牛挂载时带 prjquota（project quota），3.18 的 ext4 不支持，
#    mount 报 bad option；而飞牛的配额管理只要挂载上没有启用任何配额，
#    就报 [QUOTA]: Cannot determine quota format!，导致创建文件夹、
#    安装应用失败。这里把 prjquota 换成 usrquota,grpquota。
#
# 其余参数原样透传。

REAL=/bin/mount
[ -x "$REAL" ] || REAL=/usr/bin/mount
LOG=/var/log/fnos-mount-shim.log

# 目标设备
dev=""
for a in "$@"; do
    case "$a" in
    /dev/*) dev=$a ;;
    esac
done

# 真实文件系统类型
real_fs=""
if [ -n "$dev" ] && [ -b "$dev" ]; then
    real_fs=$(blkid -o value -s TYPE "$dev" 2>/dev/null | head -1)
fi

fix_opts() {
    n=""
    had_prj=0
    oldifs=$IFS
    IFS=,
    for f in $1; do
        case "$f" in
        prjquota|+prjquota) had_prj=1 ;;
        *) n=${n:+$n,}$f ;;
        esac
    done
    IFS=$oldifs
    if [ "$had_prj" = "1" ]; then
        case ",$n," in *,usrquota,*) ;; *) n=${n:+$n,}usrquota ;; esac
        case ",$n," in *,grpquota,*) ;; *) n=${n:+$n,}grpquota ;; esac
    fi
    printf '%s' "$n"
}

# ---- 第一遍：把 -t btrfs 改写为真实类型 ----
p1=""
want_type=0
for a in "$@"; do
    if [ "$want_type" = "1" ]; then
        want_type=0
        t=$a
        case ",$t," in
        *,btrfs,*)
            if [ -n "$real_fs" ] && [ "$real_fs" != "btrfs" ]; then
                nt=$(printf '%s' "$t" | sed 's/btrfs//g; s/,,*/,/g; s/^,//; s/,$//')
                nt=${nt:-$real_fs}
                echo "$(date '+%F %T') rewrite -t $t -> $nt ($dev)" >>"$LOG" 2>/dev/null
                t=$nt
            fi
            ;;
        esac
        p1=${p1:+$p1
}$t
        continue
    fi
    case "$a" in
    -t|--types)
        p1=${p1:+$p1
}$a
        want_type=1
        ;;
    -t*)
        t=${a#-t}
        case ",$t," in
        *,btrfs,*)
            if [ -n "$real_fs" ] && [ "$real_fs" != "btrfs" ]; then
                nt=$(printf '%s' "$t" | sed 's/btrfs//g; s/,,*/,/g; s/^,//; s/,$//')
                nt=${nt:-$real_fs}
                echo "$(date '+%F %T') rewrite ${a} -> -t${nt} ($dev)" >>"$LOG" 2>/dev/null
                t=$nt
            fi
            ;;
        esac
        p1=${p1:+$p1
}-t$t
        ;;
    *)
        p1=${p1:+$p1
}$a
        ;;
    esac
done

# ---- 第二遍：改写 -o 里的 prjquota ----
oldifs=$IFS
IFS='
'
set -- $p1
IFS=$oldifs

p2=""
while [ $# -gt 0 ]; do
    a=$1
    shift
    case "$a" in
    -o)
        v=""
        if [ $# -gt 0 ]; then
            v=$(fix_opts "$1")
            shift
        fi
        [ -n "$v" ] && p2=${p2:+$p2
}-o
        [ -n "$v" ] && p2=${p2:+$p2
}$v
        ;;
    -o*)
        v=$(fix_opts "${a#-o}")
        [ -n "$v" ] && p2=${p2:+$p2
}-o$v
        ;;
    *)
        p2=${p2:+$p2
}$a
        ;;
    esac
done

oldifs=$IFS
IFS='
'
set -- $p2
IFS=$oldifs

exec "$REAL" "$@"
