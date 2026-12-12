#!/bin/sh
# fnOS 容器内：恢复 32G 存储池（开机自动执行，幂等 + 校验 + 重试）
# 依赖宿主机已把 /data/local/Droidspaces/img/fnos-data.img 通过 LIO/tcm_loop
# 导出为 model=FILEIO 的 SCSI 盘。输出由宿主追加到
# /data/local/fnos-storage-boot.log

echo "[in] begin $(date) uptime=$(cat /proc/uptime)"

# --- 等 trim_main / postgres 起来 ---
i=0
while [ $i -lt 60 ]; do
    systemctl is-active --quiet trim_main && break
    sleep 2
    i=$((i + 1))
done

# --- 等 FILEIO 盘出现（宿主 LUN 导出可能比容器启动晚）---
have_disk() {
    for d in /sys/block/sd*; do
        case "$(cat "$d/device/model" 2>/dev/null)" in *FILEIO*) return 0 ;; esac
    done
    return 1
}
i=0
while [ $i -lt 30 ]; do have_disk && break; sleep 3; i=$((i + 1)); done
echo "[in] FILEIO disk: $(have_disk && echo yes || echo NO)"

# --- 组装 md（容器无 udev，手工补节点），带重试 ---
i=0
while [ $i -lt 8 ]; do
    grep -qE '^md[0-9]+' /proc/mdstat 2>/dev/null && break
    mdadm --assemble --scan >/dev/null 2>&1
    sleep 2
    i=$((i + 1))
done
for m in $(awk '/^md[0-9]+/ {print $1}' /proc/mdstat 2>/dev/null); do
    [ -e "/dev/$m" ] || mknod "/dev/$m" b 9 "${m#md}" 2>/dev/null
done
echo "[in] md: $(grep -E '^md[0-9]+' /proc/mdstat 2>/dev/null)"

# --- 激活 LVM，补 /dev/dm-N ---
i=0
while [ $i -lt 8 ]; do
    [ -d /sys/block/dm-0 ] && break
    vgchange -ay >/dev/null 2>&1
    sleep 2
    i=$((i + 1))
done
for d in /sys/block/dm-*; do
    [ -d "$d" ] || continue
    dev=${d##*/}
    mm=$(cat "$d/dev" 2>/dev/null) || continue
    maj=${mm%:*}; min=${mm#*:}
    [ -e "/dev/$dev" ] || mknod "/dev/$dev" b "$maj" "$min" 2>/dev/null
done
echo "[in] dm-0: $(blkid /dev/dm-0 2>/dev/null)"

# --- 挂载 /vol1 ---
mkdir -p /vol1
i=0
while [ $i -lt 5 ]; do
    mountpoint -q /vol1 && break
    busybox mount -t ext4 -o rw,usrquota,grpquota /dev/dm-0 /vol1 2>/dev/null
    echo "[in] mount rc=$?"
    sleep 2
    i=$((i + 1))
done
echo "[in] df: $(df -h /vol1 2>/dev/null | tail -1)"

# --- 应用中心安装目录：fnOS 的 initAppDirectory 会在存储卷根建
#     @appcenter/@appconf/@appdata/@apphome/@appmeta/@apptemp 六个目录，
#     并从 /usr/local/apps 做软链。全新卷上缺这些目录会导致
#     「初始化应用目录结构失败」（前端错误码 10231）
for d in @appcenter @appconf @appdata @apphome @appmeta @apptemp; do
    [ -d /vol1 ] && { mkdir -p "/vol1/$d"; chmod 755 "/vol1/$d"; }
done

# --- ACL 降级 shim：Android 内核 ext4 未编译 POSIX ACL，
#     fnOS initAppDirectory 调系统 acl_get_file/acl_set_file 会 ENOTSUP(95)，
#     报 10231 导致所有应用装不上。shim 在失败时按 mode 合成 ACL /
#     吞掉 set 错误，让安装继续（不改真实权限）。源码与 .so 存在 /root/fnos-backup。
ACL_SRC=/root/fnos-backup/fnos-acl-getfile-shim.c
ACL_SO=/usr/local/lib/fnos-acl-getfile-shim.so
if [ -f "$ACL_SRC" ] && { [ ! -f "$ACL_SO" ] || [ "$ACL_SRC" -nt "$ACL_SO" ]; }; then
    gcc -shared -fPIC -o "$ACL_SO" "$ACL_SRC" -ldl 2>/dev/null && echo "[in] rebuilt ACL shim"
fi
ACONF=/etc/systemd/system/trim_app_center.service.d/droidspaces-fnacl.conf
if [ -f "$ACL_SO" ]; then
    mkdir -p "$(dirname "$ACONF")"
    cat > "$ACONF" <<'EOF'
[Service]
Environment="LD_PRELOAD=/usr/local/lib/fnos-acl-getfile-shim.so /opt/fnnas/fnacl_faccessat_hook.so"
EOF
    # 仅当配置刚变化时才 reload/restart，避免每次开机重启服务
    APID=$(pgrep -f /usr/trim/bin/trim_app_center | head -1)
    NEED_RESTART=1
    if [ -n "$APID" ] && tr '\0' '\n' < /proc/$APID/environ 2>/dev/null | grep -q fnos-acl-getfile-shim.so; then
        NEED_RESTART=0
    fi
    if [ "$NEED_RESTART" = "1" ]; then
        systemctl daemon-reload
        systemctl restart trim_app_center 2>/dev/null
    fi
fi
echo "[in] acl_shim=$(nm -D "$ACL_SO" 2>/dev/null | grep -c 'acl_get_file' | tr -d ' ') conf=$(grep -c fnos-acl-getfile-shim "$ACONF" 2>/dev/null)"

# --- Docker 存储驱动：3.18 内核既不支持 overlay2，dockerd 也不认
#     fuse-overlayfs（driver not supported），只有 vfs 可用。
DF=/etc/systemd/system/docker.service.d/droidspaces-storage-driver.conf
if [ -f "$DF" ] && ! grep -q -- '--storage-driver=vfs' "$DF" 2>/dev/null; then
    mkdir -p /root/fnos-backup
    cp "$DF" /root/fnos-backup/droidspaces-storage-driver.conf.orig 2>/dev/null
    echo "[in] switching docker storage driver to vfs"
fi
if [ -f "$DF" ] && ! grep -q -- '--storage-driver=vfs' "$DF" 2>/dev/null; then
    printf '[Service]\nExecStart=\nExecStart=/usr/bin/dockerd --log-level=error --tls=false --storage-driver=vfs -H unix:///var/run/docker.sock\n' > "$DF"
    systemctl daemon-reload
    systemctl reset-failed docker docker.socket 2>/dev/null
    systemctl restart docker 2>/dev/null
fi
echo "[in] docker=$(systemctl is-active docker 2>/dev/null) driver=$(docker info 2>/dev/null | awk '/Storage Driver/{print $3}')"

# --- /v1 API 网关：nginx 的 location /v 指向 trim_media.sock，
#     更新后该 socket 不再生成，直接链到 trim_http_cgi 网关 ---
# CGI socket 常比开机脚本晚出现；软链可先建好，目标就绪后自动生效
ln -sfn /var/run/trim_http_cgi.socket /var/run/trim_media.sock
echo "[in] gateway: $(readlink /var/run/trim_media.sock 2>/dev/null)"

# --- 打 storage.hdl 补丁：停掉 storage_check_broken_degraded 巡检，
#     否则每 5 秒把 mount.state 刷成 0 并狂发 StorageRestored 通知 ---
H=/usr/trim/bin/handlers/storage.hdl
first4=$(od -A n -t x1 -j $((0x58e34)) -N 4 "$H" 2>/dev/null | tr -d ' \n')
if [ "$first4" != "c0035fd6" ]; then
    mkdir -p /root/fnos-backup
    [ -f /root/fnos-backup/storage.hdl.orig ] || cp "$H" /root/fnos-backup/storage.hdl.orig
    printf '\300\003\137\326' | dd of="$H" bs=1 seek=$((0x58e34)) conv=notrunc 2>/dev/null
    echo "[in] patched storage.hdl"
    systemctl restart trim_main
    sleep 12
fi
echo "[in] patch: $(od -A n -t x1 -j $((0x58e34)) -N 4 "$H" 2>/dev/null | tr -d ' \n')"

# --- 恢复 UI 需要的数据库记录 ---
U='trim_0efca29d_73f7_45d5_a325_2e5b1e50f02a-0'
i=0
while [ $i -lt 30 ]; do
    if su postgres -c "psql -d trim -tAc 'select 1'" 2>/dev/null | grep -q 1; then break; fi
    sleep 2
    i=$((i + 1))
done
su postgres -c "psql -d trim -c \"update mount set state=1 where uuid='$U';\"" >/dev/null 2>&1
su postgres -c "psql -d trim -c \"insert into user_storage(uid,stor_uuid,disable) values (1000,'$U',0) on conflict do nothing;\"" >/dev/null 2>&1

echo "[in] state=$(su postgres -c "psql -d trim -tAc 'select state from mount'" 2>/dev/null | tr -d ' \n') notify=$(su postgres -c "psql -d trim -tAc 'select count(*) from notify'" 2>/dev/null | tr -d ' \n')"
mountpoint -q /vol1 && echo "[in] VOL1_OK" || echo "[in] VOL1_LOST"

# --- 永久禁用系统更新（fnOS updatemgr + apt 自动升级）---
# fnOS 升级会覆盖 storage.hdl 补丁/ACL shim，必须禁掉。
UF=/etc/systemd/system/updatemgr.service
if [ "$(readlink "$UF" 2>/dev/null)" != "/dev/null" ]; then
    [ -f "$UF" ] && [ ! -L "$UF" ] && mv "$UF" /root/fnos-backup/updatemgr.service.orig 2>/dev/null
    ln -sfn /dev/null "$UF" 2>/dev/null
fi
systemctl stop updatemgr 2>/dev/null
for t in apt-daily.timer apt-daily-upgrade.timer; do
    [ "$(readlink "/etc/systemd/system/$t" 2>/dev/null)" != "/dev/null" ] && ln -sfn /dev/null "/etc/systemd/system/$t" 2>/dev/null
    systemctl stop "$t" 2>/dev/null
done
echo "[in] updatemgr=$(systemctl is-enabled updatemgr 2>/dev/null) apt=$(systemctl is-enabled apt-daily-upgrade.timer 2>/dev/null)"

# --- Bing 壁纸：systemd 服务自愈（升级覆盖后从 /root/fnos-backup 恢复）---
BDIR=/vol1/@appmeta/bing
WBAK=/root/fnos-backup/wallpaper
mkdir -p "$BDIR" "$WBAK"
# 恢复下载脚本
if [ ! -x /usr/local/bin/fnos-bing-wallpaper.sh ] && [ -f "$WBAK/fnos-bing-wallpaper.sh" ]; then
    cp "$WBAK/fnos-bing-wallpaper.sh" /usr/local/bin/fnos-bing-wallpaper.sh
    chmod 755 /usr/local/bin/fnos-bing-wallpaper.sh
fi
# 恢复并编译 keeper 守护（cwebp 依赖：apt 安装 webp 包）
command -v cwebp >/dev/null 2>&1 || apt-get install -y --no-install-recommends webp >/dev/null 2>&1
if [ ! -x /usr/local/bin/fnos-wallpaper-keeper ] && [ -f "$WBAK/keeper.c" ]; then
    gcc -o /usr/local/bin/fnos-wallpaper-keeper "$WBAK/keeper.c" 2>/dev/null && echo "[in] rebuilt wallpaper keeper"
fi
# 重建 systemd unit（若升级清掉）
if [ -x /usr/local/bin/fnos-wallpaper-keeper ] && [ ! -f /etc/systemd/system/fnos-wallpaper-keeper.service ]; then
    cat > /etc/systemd/system/fnos-wallpaper-keeper.service <<'UNIT'
[Unit]
Description=fnOS Bing wallpaper keeper
After=local-fs.target trim_main.service
[Service]
Type=simple
ExecStart=/usr/local/bin/fnos-wallpaper-keeper
Restart=always
RestartSec=2
[Install]
WantedBy=multi-user.target
UNIT
fi
if [ -x /usr/local/bin/fnos-bing-wallpaper.sh ] && [ ! -f /etc/systemd/system/fnos-bing-wallpaper.service ]; then
    cat > /etc/systemd/system/fnos-bing-wallpaper.service <<'UNIT'
[Unit]
Description=Download daily Bing wallpaper
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=/bin/sh /usr/local/bin/fnos-bing-wallpaper.sh
UNIT
    cat > /etc/systemd/system/fnos-bing-wallpaper.timer <<'UNIT'
[Unit]
Description=Daily Bing wallpaper refresh
[Timer]
OnBootSec=3min
OnCalendar=*-*-* 08:00:00
Persistent=true
[Install]
WantedBy=timers.target
UNIT
fi
systemctl daemon-reload 2>/dev/null
systemctl enable fnos-wallpaper-keeper.service >/dev/null 2>&1
systemctl is-active --quiet fnos-wallpaper-keeper.service || systemctl start fnos-wallpaper-keeper.service 2>/dev/null
systemctl enable fnos-bing-wallpaper.timer >/dev/null 2>&1
systemctl is-active --quiet fnos-bing-wallpaper.timer || systemctl start fnos-bing-wallpaper.timer 2>/dev/null
echo "[in] wallpaper_keeper=$(systemctl is-active fnos-wallpaper-keeper.service 2>/dev/null) timer=$(systemctl is-active fnos-bing-wallpaper.timer 2>/dev/null) cwebp=$(command -v cwebp 2>/dev/null | head -1)"

# --- 手机 <-> fnOS 文件通道（SFTP）---
# 手机端 MT 管理器用 SFTP 连到本容器 sshd(22)，账号 fcguest，双向互传 /vol1/FileLink。
# 不用 Samba：fnOS 的定制 samba 强制 trim_perms VFS，非 fileshare 表的共享恒 ACCESS_DENIED；
# sshd 走标准 POSIX 权限，稳定可靠。宿主侧另有 2222 端口转发兜底（见 98-fnos-storage.sh）。
FLP=/vol1/FileLink
FLUSER=fcguest
FLPW=FileLink@2026
FLDIR=/home/$FLUSER/.ssh
# 用户（uid 2000，独立于 fnOS 的 Helianthus/1000）
id "$FLUSER" >/dev/null 2>&1 || useradd -m -u 2000 -s /bin/bash "$FLUSER"
echo "$FLUSER:$FLPW" | chpasswd
# 共享目录（777 避免 ACL 缺失导致的权限问题；密钥也放这里供手机端导入）
mkdir -p "$FLP" "$FLDIR"
chown -R "$FLUSER:$FLUSER" "$FLP" "$FLDIR"
chmod 777 "$FLP"
# 密钥登录：生成一次，pub 加入 authorized_keys
[ -f "$FLDIR/id_ed25519" ] || ssh-keygen -t ed25519 -N "" -f "$FLDIR/id_ed25519" >/dev/null 2>&1
cat "$FLDIR/id_ed25519.pub" > "$FLDIR/authorized_keys"
chmod 700 "$FLDIR"; chmod 600 "$FLDIR/authorized_keys" "$FLDIR/id_ed25519"
chown -R "$FLUSER:$FLUSER" "$FLDIR"
# 私钥副本放共享目录，手机 MT 可直接从这里导入（root 可读，MT 下载后导入）
cp -f "$FLDIR/id_ed25519" "$FLP/filelink_key" 2>/dev/null
chmod 600 "$FLP/filelink_key" 2>/dev/null; chown "$FLUSER:$FLUSER" "$FLP/filelink_key" 2>/dev/null
# sshd：允许密码认证 + 保证 privilege separation 目录存在
mkdir -p /run/sshd; chmod 755 /run/sshd
mkdir -p /etc/ssh/sshd_config.d
if ! grep -q "PasswordAuthentication yes" /etc/ssh/sshd_config.d/10-filelink.conf 2>/dev/null; then
    printf 'PasswordAuthentication yes\nKbdInteractiveAuthentication yes\nUsePAM yes\n' > /etc/ssh/sshd_config.d/10-filelink.conf
    NEED_SSH_RESTART=1
fi
if ! systemctl is-active --quiet ssh.service 2>/dev/null || [ "$NEED_SSH_RESTART" = "1" ]; then
    systemctl restart ssh.service 2>/dev/null
fi
echo "[in] filelink: user=$(id -u "$FLUSER" 2>/dev/null) sshd=$(systemctl is-active ssh.service 2>/dev/null) ssh_port=$(netstat -tlnp 2>/dev/null | grep -c ':22 ')"

echo "[in] done"
