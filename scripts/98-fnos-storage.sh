#!/system/bin/sh
# =============================================================================
# Magisk service.d / 98-fnos-storage.sh
# 开机自动恢复 fnOS 的 32G 存储池（宿主机侧）
#   1. 把 /data/local/Droidspaces/img/fnos-data.img 通过 LIO fileio + tcm_loop
#      导出成一块 SCSI 盘（fnOS 只认 SCSI 盘，不认 loop/dm）
#   2. 等 Droidspaces 的 fnos 容器起来
#   3. 在容器内组装 md/LVM、挂载 /vol1、修 /v1 网关、打 storage.hdl 补丁、
#      恢复 mount.state 与 user_storage
# 幂等 + 校验 + 重试：configfs 在开机早期可能尚未就绪，单次 ln -s 会静默
# 失败（表现为后端 DEACTIVATED、没有 FILEIO 盘），必须验证 ACTIVATED 与
# /sys/block/sd*/device/model 含 FILEIO 才算成功。
# 日志：/data/local/fnos-storage-boot.log
# =============================================================================

DS=/data/local/Droidspaces/bin/droidspaces
IMG=/data/local/Droidspaces/img/fnos-data.img
WWN=naa.5001405000000001
IN=/data/adb/fnos-storage-in.sh
LOG=/data/local/fnos-storage-boot.log

log() { echo "$(date '+%F %T') [host] $*" >> "$LOG" 2>/dev/null; }
if [ -f "$LOG" ] && [ "$(wc -l < "$LOG")" -gt 500 ]; then
    tail -250 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
fi
log "=== boot start uptime=$(cat /proc/uptime)"

# 等 Android 启动完成
i=0
while [ $i -lt 150 ]; do
    [ "$(getprop sys.boot_completed)" = "1" ] && break
    sleep 2
    i=$((i + 1))
done
sleep 10

# --- 定位 configfs ---
CFG=
for mp in /config /sys/kernel/config; do
    [ -d "$mp/target/core" ] && { CFG=$mp/target; break; }
done
if [ -z "$CFG" ]; then
    mount -t configfs none /sys/kernel/config 2>/dev/null
    CFG=/sys/kernel/config/target
fi
CTL=$CFG/core/fileio_0/vdisk0
TPGT=$CFG/loopback/$WWN/tpgt_1
LUN=$TPGT/lun/lun_0
log "configfs=$CFG"

lio_disk() {
    for d in /sys/block/sd*; do
        case "$(cat "$d/device/model" 2>/dev/null)" in
        *FILEIO*|*LIO-ORG*) basename "$d"; return 0 ;;
        esac
    done
    return 1
}
# 注意：DEACTIVATED 也含 "ACTIVATED" 子串，必须锚定行首
activated() { grep -q '^Status: ACTIVATED' "$CTL/info" 2>/dev/null; }

# --- LUN 导出：最多重试 20 次（约 2 分钟），每次都做完整校验 ---
ready=0
for attempt in $(seq 1 20); do
    if activated && lio_disk >/dev/null; then
        ready=1
        log "LUN already active: $(lio_disk)"
        break
    fi
    if [ ! -f "$IMG" ]; then
        log "attempt $attempt: img missing (data not decrypted yet?), wait"
        sleep 6
        continue
    fi

    mkdir -p "$CTL" "$LUN" 2>/dev/null
    # 顺序至关重要：先写 control，再 echo 1 > enable 激活后端，
    # 最后才能 ln 到 LUN。后端未激活时 symlink() 会返回 EPERM（ln rc=1），
    # 这正是 12-12 重启后虚拟盘消失的根因。
    if [ "$(cat "$CTL/enable" 2>/dev/null)" != "1" ]; then
        echo "fd_dev_name=$IMG" > "$CTL/control" 2>/dev/null
        echo "fd_dev_size=$(stat -c %s "$IMG")" > "$CTL/control" 2>/dev/null
        echo 1 > "$CTL/enable" 2>/dev/null
        log "attempt $attempt: backend enable rc=$? -> $(cat "$CTL/enable" 2>/dev/null)"
    fi
    echo "$WWN" > "$TPGT/nexus" 2>/dev/null

    # configfs 只接受相对路径符号链接，5 层回到 target 根；
    # 断链/错链要先 unlink，否则 ln 会以"已存在"失败。
    if [ -L "$LUN/vdisk0" ]; then
        case "$(readlink "$LUN/vdisk0" 2>/dev/null)" in
        *core/fileio_0/vdisk0*) : ;;
        *) rm -f "$LUN/vdisk0" 2>/dev/null ;;
        esac
    fi
    if [ ! -L "$LUN/vdisk0" ]; then
        (cd "$LUN" && ln -s ../../../../../core/fileio_0/vdisk0 vdisk0) 2>/dev/null
        log "attempt $attempt: ln rc=$? link=$(readlink "$LUN/vdisk0" 2>/dev/null)"
    fi

    for h in /sys/class/scsi_host/host*/scan; do echo "- - -" > "$h" 2>/dev/null; done
    sleep 4
    log "attempt $attempt: info=$(head -1 "$CTL/info" 2>/dev/null) disk=$(lio_disk) enable=$(cat "$CTL/enable" 2>/dev/null)"
    if activated && lio_disk >/dev/null; then ready=1; log "LUN activated on attempt $attempt"; break; fi
    sleep 5
done
[ "$ready" = "1" ] || log "WARNING: LUN not ready after retries"

# --- 手机 <-> fnOS 文件通道：宿主 2222 -> 容器 sshd(22) 端口转发 ---
# 手机 MT 管理器可连 127.0.0.1:2222 或 <手机IP>:2222（容器直连 172.28.248.164:22 也可，
# 但容器 IP 若变化则用转发更稳）。iptables 重启会丢，故每次开机重建，幂等。
CNAT=172.28.248.164
for spec in \
  "OUTPUT -p tcp --dport 2222 -j DNAT --to-destination $CNAT:22" \
  "PREROUTING -p tcp -m addrtype --dst-type LOCAL -m tcp --dport 2222 -j DNAT --to-destination $CNAT:22"; do
    iptables -t nat -C $spec 2>/dev/null || iptables -t nat -A $spec 2>/dev/null
done
iptables -C FORWARD -p tcp -d "$CNAT" --dport 22 -j ACCEPT 2>/dev/null || \
    iptables -A FORWARD -p tcp -d "$CNAT" --dport 22 -j ACCEPT 2>/dev/null
iptables -t nat -C POSTROUTING -s 127.0.0.0/8 -d "$CNAT" -p tcp --dport 22 -j MASQUERADE 2>/dev/null || \
    iptables -t nat -A POSTROUTING -s 127.0.0.0/8 -d "$CNAT" -p tcp --dport 22 -j MASQUERADE 2>/dev/null
log "filelink forward: $(iptables -t nat -S 2>/dev/null | grep -c 2222) rules"

# --- 等容器可用 ---
i=0
while [ $i -lt 150 ]; do
    $DS -n fnos run -- true >/dev/null 2>&1 && break
    sleep 3
    i=$((i + 1))
done
if [ ! -f "$IN" ]; then log "FATAL: $IN missing"; exit 1; fi

B=$(base64 "$IN" | tr -d '\n')
$DS -n fnos run -- sh -c "echo $B | base64 -d > /tmp/fnos-storage-in.sh; sh /tmp/fnos-storage-in.sh" >> "$LOG" 2>&1
log "=== boot done rc=$?"
