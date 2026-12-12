# Pixel 1 上运行 fnOS（Droidspaces 容器）部署与排障全记录

> 目标设备：Google Pixel 1（sailfish），crDroid 7.x（Android 11），内核 3.18.140
> 容器方案：Droidspaces OSS + 第三方 ARM64 fnOS rootfs
> 最终状态：内核 `3.18.140-Droidspaces+` 已刷入双槽、root 保留；fnOS 存储池 32G 正常、管理页可用、应用可安装、登录壁纸每日更新、系统更新已禁用、手机⇄fnOS 文件通道打通。

本文档分两部分：**第一部分**为内核/系统/存储/应用的部署与修复（已去掉试错过程，只保留可复现的核心步骤）；**第二部分**为手机⇄fnOS 文件通道，**保留完整搭建步骤与原理**，便于按图复现。

---

# 第一部分 内核、系统与功能修复（核心步骤）

## 1. 内核重编译（GitHub Actions）

- **为什么**：crDroid 7.x 的 3.18 内核默认关闭 namespace、cgroup device controller、devtmpfs、netfilter/NAT，以及 md(RAID)、LIO/tcm_loop，stock 内核跑不了 Droidspaces 与 fnOS 存储。
- **仓库**：`Helianthus-ux/droidspaces-sailfish`，构建配方 = GitHub Actions + config fragment + build.sh + AnyKernel3 打包。
- **关键事实**：
  - 源码 `blckbearx/android_kernel_google_marlin` @ `lineage-18.1-upstream`；defconfig `m1s1_defconfig`；镜像 `Image.lz4-dtb`。
  - 编译器必须 Linaro GCC 4.9.4（从 GitHub 镜像 clone，官网链接已下线）；3.18 用 GCC 9/12 能编但无法引导。
  - 3.18 是 cgroup v1，Droidspaces 官方 cgroup-v2 补丁不适用；xt_qtaguid panic 补丁已内置到 build.sh。
  - `HOSTCFLAGS` 加 `-fcommon` 解决 Ubuntu 22.04 上 dtc 链接报 `multiple definition`。
  - 必要配置：`CONFIG_BLK_DEV_MD/MD_RAID1/MD_RAID10`（存储池）、`CONFIG_TARGET_CORE/TCM_FILEIO/TCM_LOOP`（fileio 虚拟盘）。
- **产物**：`Droidspaces-Pixel1-sailfish.zip`（AnyKernel3 刷机包）、`Image.lz4-dtb`、`build.log`。
- 本地 Windows 无 Linux 工具链，编译只能在 GitHub Actions 完成。

## 2. 刷机与 root（Pixel 1 A/B 设备）

- bootloader 已 unlocked；当前槽位 `_b`；root 用 Kitsune Mask（io.github.huskydg.magisk）。
- 备份两槽 boot 到 `output/backup-boot_a.img`、`backup-boot_b.img`。
- `Image.lz4-dtb` 在第 13,165,687 字节处含 DTB magic，拆为 `kernel-lz4` + `kernel-dtb`。
- 用 magiskboot 重打包 boot_a；boot_b 因 `AVB1_SIGNED` 在设备 CPU 触发 SIGILL，改用 Python 重建 boot.img（保留原 ramdisk）。
- fastboot 刷入两槽，再用 Kitsune Mask 重新修补生成 `magisk_patched-*.img` 刷回，恢复 `/system/bin/su`。
- **验证**：`uname -a` = `3.18.140-Droidspaces+`，root `context=u:r:magisk:s0`，各 namespace 均启用。

## 3. fnOS rootfs 部署

- rootfs 来源：`Goldzxcbug/Droidspaces-rootfs-Desktop-builder` release，asset `fnOS-none-CLI-Droidspaces-rootfs-aarch64-v20261125-141015.tar.xz`。下载走 ghfast.top / gh-proxy.com / ghproxy.net 代理前缀。
- 解压到 `/data/local/Droidspaces/rootfs/fnos`（用 Magisk busybox tar，系统 toybox tar 不支持 xz）。
- 做 ext4 镜像：**必须正好 8 GiB**（`truncate -s 8G`），否则 Droidspaces resize 会带回 uninit_bg 导致 3.18 挂载失败；`e2fsck -fy` → `tune2fs -O ^uninit_bg` → `e2fsck -fy`。
- 启动：
  ```
  droidspaces --name=fnos --rootfs-img=.../fnos.img --hostname=fnos --net=nat \
    --force-cgroupv1 --privileged=nomask,nocaps --dns=223.5.5.5 start
  ```
- **注意**：停止容器必须先在容器内 `systemctl poweroff` 优雅关机；直接 SIGKILL 会触发 3.18 内核 `shmem_free_inode` panic。
- Web UI 在 **5666**（80 会 302 跳 5666）；NAT 下用 iptables DNAT 转发 5666，写进 `99-fnos-port.sh` + `container.config`（`port_forwards=8080:80/tcp,5666:5666/tcp`）。

## 4. 存储池创建与"挂载成功但状态 0B / 无限通知"根治

核心问题链与修复：

1. **无 md 设备**：内核已加 md 支持；`mdadm --assemble --scan` 后补 `/dev/mdN` 节点。
2. **无 udev**：LVM 只建 mapper 名，`/dev/dm-0` 缺失 → 补 `/dev/dm-N` 节点。
3. **3.18 ext4 无 project quota**：`mkfs.ext4` 垫片摘掉 `project` 特性，`mount` 垫片摘掉 `prjquota` 选项（usrquota/grpquota 可用）。
4. **quotactl/statx**：`fake_prjquota.c`（QCMD 类型在低字节、无符号移位、Q_GETFMT 返回 QFMT_VFS_V0）；`fnos-statx-shim.c`（3.18 无 statx，失败即用 fstatat 填充）。
5. **状态刷回 0 / StorageRestored 无限弹窗**：真凶是 `storage.hdl` 的 `storage_check_broken_degraded()` 每 5 秒巡检。把入口 `0x58e34` 的 4 字节改成 `c0 03 5f d6`（AArch64 `ret`），函数空转。**备份文件不能放 handlers 同目录**，否则被当模块加载导致补丁"看似无效"。
6. LD_PRELOAD 最终只留 `fnos-statx-shim.so`、`fake_prjquota.so`、官方 `fnacl_faccessat_hook.so`，配在 `trim_main.service.d/zz-quota-shim.conf`。
7. 用 busybox mount 挂 `/dev/dm-0` 到 `/vol1`，使 `/proc/mounts` 设备名与 fnOS 探测一致。

## 5. 开机自愈（关键持久化）

两个脚本，幂等 + 重试 + 日志：

- `98-fnos-storage.sh` → `/data/adb/service.d/98-fnos-storage.sh`（宿主，Magisk 开机脚本）：等 boot_completed → 建 LIO fileio 后端（configfs 在 `/config`，LUN 用相对符号链接 `../../../../../core/fileio_0/vdisk0`，**先 `echo 1 > enable` 再建 LUN**）→ `echo '- - -'` 扫 SCSI → 等容器 → base64 传容器内脚本执行 → 建 2222 转发。日志 `/data/local/fnos-storage-boot.log`。
- `fnos-storage-in.sh` → `/data/adb/fnos-storage-in.sh`（容器内）：等 FILEIO 盘 → md/LVM/挂载（md 名动态匹配 `md[0-9]+`）→ 网关软链 → storage.hdl 补丁（升级覆盖会自动重打）→ DB 状态/user_storage → Docker vfs → 应用目录 → ACL shim 自愈 → 壁纸/更新自愈 → **文件通道账号/sshd 自愈**。
- `/data/adb` 是 700，adb push 不能直接写：先推 `/data/local/tmp` 再 `su -c cp`。
- 两个致命 BUG 已修：`activated()` 用 `grep -q '^Status: ACTIVATED'`（避免 DEACTIVATED 假阳性）；网关软链无条件 `ln -sfn`（目标迟到也生效）。

## 6. 管理页 API 502

- 根因：nginx `trim_media.conf` 的 `location /v` 吞掉所有 `/v1/*`，指向不存在的 `trim_media.sock`；改 conf.d 会被 fnOS 从加密 zip 还原。
- 解法：`ln -sfn /var/run/trim_http_cgi.socket /var/run/trim_media.sock`（不动 conf，天然抗还原）。

## 7. 应用安装"初始化应用目录结构失败"（错误码 10231）

- **根因**：Android 3.18 ext4 无 POSIX ACL，`acl_get_file`/`acl_set_file` 在 /vol1 返回 ENOTSUP。真正错误在容器内 `/var/log/trim_app_center/error.log`（不是 journald）。
- 修复：`fnos-acl-getfile-shim.c` 编译成 `.so`（**不加 -lacl**，自声明 `acl_t=void*`、`acl_type_t=int`）；`acl_get_file` 失败时用 `acl_from_mode` 合成 ACL，`acl_set_file` 失败时吞掉。drop-in `trim_app_center.service.d/droidspaces-fnacl.conf` 里 LD_PRELOAD 保留官方 `fnacl_faccessat_hook.so`。
- 配套：Docker 存储驱动切 `vfs`（3.18 不支持 overlay2，dockerd 28 不认 fuse-overlayfs）；补 `/vol1/@app*` 六个目录与 `/fs/1000` 等。
- 验证：trim.photos 安装成功、状态 running；error.log 无新 10231。

## 8. 登录壁纸 + 禁用更新

- 登录背景 = `/usr/trim/www/static/bg/wallpaper-1.webp`；www 目录被完整性守护实时还原（~3s 轮询，chattr/rename 都无效）。
- 解法：inotify + 轮询守护 `fnos-wallpaper-keeper`（systemd `Restart=always`），检测到目标与源不同就原子 rename 覆盖回 Bing 图。
- 壁纸链：Bing API `HPImageArchive.aspx?...mkt=zh-CN` → 下 jpg → `cwebp -q 88` → `/vol1/@appmeta/bing/bing-wallpaper.webp`；timer 每天 08:00 + 开机 3min 更新。
- 禁用更新：`updatemgr.service` 移到备份后 `ln -sfn /dev/null`；apt 两个 daily timer 同样 mask（fnOS 升级会覆盖上述所有补丁）。
- 全部写进开机自愈脚本。

---

# 第二部分 手机 ⇄ fnOS 文件通道（完整搭建记录）

## 目标与最终方案

- **目标**：手机（MT 管理器等）与 fnOS 容器能相互查看目录、双向互传文件。
- **最终方案**：**SFTP（SSH 文件传输）**。fnOS 容器内 sshd 监听 22 端口，建专用账号 `fcguest`，共享目录 `/vol1/FileLink`；手机侧 SFTP 客户端直连容器 IP 的 22 端口，或经宿主 2222 端口转发连接。密码、密钥两种登录都可用。
- 已用 PC → adb forward → 手机 :2222 → 容器 sshd 做端到端验证：**上传、下载内容完全一致**。

## 为什么不用 SMB / WebDAV（关键决策依据）

1. fnOS 自带 Samba（smbd 445/139）在跑，但共享配置 `1000.share.conf` 为空、`fileshare` 表为空，没有配置任何共享。
2. 尝试新建独立 Samba 共享（专用账号 + 独立 smbd 实例、独立端口 1445、独立 pid 目录、最简配置）：认证均能通过（session setup 成功），但**任何文件操作都 ACCESS_DENIED**。
3. 定位：fnOS 的 Samba 是深度定制版，全局强制自定义 VFS 模块 `trim_perms`/`trim`，基于 `fileshare` 表做权限审计；手工建的共享不在表里，恒被拒。覆盖 VFS 配置无效（被 include 注入）。独立实例也一样被拒，判断为 trim 版 smbd 的编译期钩子/内核 VFS 限制。
4. 结论：放弃 Samba。改走 **sshd/SFTP**——标准 POSIX 权限，不经过 fnOS 的 VFS 钩子，稳定可靠，且 MT 管理器原生支持 SFTP。

## 容器网络前提

- 容器 NAT 模式，IP `172.28.248.164`（当前；重启可能变，故有 2222 转发兜底）。
- 手机可直连容器 `172.28.248.164:22` 并收到 `SSH-2.0-OpenSSH_9.2p1` banner。
- 宿主 iptables 已加转发：`PREROUTING/OUTPUT :2222 → 172.28.248.164:22`，加 FORWARD ACCEPT 与 POSTROUTING MASQUERADE。

## 搭建步骤（全部已写进开机脚本，开机自动执行）

### 步骤 1：建专用账号与共享目录（容器内）

```
FLUSER=fcguest                          # uid 2000，独立于 fnOS 的 Helianthus/1000
useradd -m -u 2000 -s /bin/bash fcguest
echo 'fcguest:<密码>' | chpasswd
mkdir -p /vol1/FileLink /home/fcguest/.ssh
chown -R fcguest:fcguest /vol1/FileLink /home/fcguest/.ssh
chmod 777 /vol1/FileLink               # 777 规避内核无 ACL 导致的权限问题
```

### 步骤 2：密钥登录（可选，密码登录已够用）

```
ssh-keygen -t ed25519 -N '' -f /home/fcguest/.ssh/id_ed25519
cat /home/fcguest/.ssh/id_ed25519.pub > /home/fcguest/.ssh/authorized_keys
chmod 700 /home/fcguest/.ssh; chmod 600 /home/fcguest/.ssh/authorized_keys /home/fcguest/.ssh/id_ed25519
chown -R fcguest:fcguest /home/fcguest/.ssh
```

### 步骤 3：开启 sshd 密码认证

```
mkdir -p /run/sshd; chmod 755 /run/sshd    # privilege separation 目录，缺了 sshd 起不来
mkdir -p /etc/ssh/sshd_config.d
# /etc/ssh/sshd_config.d/10-filelink.conf 内容：
#   PasswordAuthentication yes
#   KbdInteractiveAuthentication yes
#   UsePAM yes
systemctl restart ssh.service
```

> 踩坑：早期用 `echo -e` 通过 busybox echo 写配置，把 `-e` 当文本写坏文件，导致 sshd 起不来、2222 断开。改用 `printf` 修复。

### 步骤 4：宿主 2222 端口转发（开机脚本内，幂等）

```
CNAT=172.28.248.164
iptables -t nat -A OUTPUT -p tcp --dport 2222 -j DNAT --to-destination $CNAT:22
iptables -t nat -A PREROUTING -p tcp -m addrtype --dst-type LOCAL -m tcp --dport 2222 -j DNAT --to-destination $CNAT:22
iptables -A FORWARD -p tcp -d $CNAT --dport 22 -j ACCEPT
iptables -t nat -A POSTROUTING -s 127.0.0.0/8 -d $CNAT -p tcp --dport 22 -j MASQUERADE
```

### 步骤 5：手机 MT 管理器连接

- 协议：**SFTP**，主机 `127.0.0.1` 或 `<手机WiFi IP>`（当前 `192.168.60.168`），端口 **2222**；或直接连容器 `172.28.248.164` 端口 **22**。
- 账号 `fcguest`，密码认证，或导入私钥登录。
- 登录根路径即容器文件系统，共享目录 `/vol1/FileLink` 可读写，双向互传。
- 也可手机上用任意 SFTP 客户端；电脑侧可用 `sftp -P 2222 ...` 经 adb forward 连接。

## 验证记录

1. 手机侧 `nc 127.0.0.1 2222` 与 `nc 192.168.60.168 2222` 都返回 SSH banner。
2. 容器内 `sftp` 直连，列目录、上传、下载全部成功。
3. 密码登录与密钥登录都成功（曾因 `/run/sshd` 缺失导致密码登录卡住，补齐后正常）。
4. 端到端：PC → adb forward `tcp:22222 → tcp:2222` → 手机 → 宿主 DNAT → 容器 sshd：
   - 上传 `/vol1/FileLink/FROM_PC.txt`，容器侧 cat 内容一致；
   - 下载回 PC，`cat` 内容一致（`hello-from-PC-1797119073`）。
5. 测试残留（`FINAL_E2E.txt`、`E2E_WIFI.txt`、`filelink_key`、adb forward）已全部清理。

## 持久化

- 容器内账号/目录/sshd 配置自愈：写在 `fnos-storage-in.sh`（部署于 `/data/adb/fnos-storage-in.sh`）。
- 宿主 2222 转发自愈：写在 `98-fnos-storage.sh`（部署于 `/data/adb/service.d/98-fnos-storage.sh`）。
- 两者开机自动重建，重启后无需人工干预。

## 环境备注

- 手机 WiFi IP 会变（曾 10.8.8.173 → 192.168.60.168），故优先用 2222 转发而非直连容器 IP。
- 容器 IP 也可能是 `172.28.248.164` 或随重启变化，LUN 导出用 host 脚本每次重建。
- 某次重启后 adb `offline`（锁屏未解锁导致 CE 存储的 adb_keys 不可读），解锁一次屏幕即恢复。
- USB 断开可用 PowerShell `Disable/Enable-PnpDevice` 重置 `VID_18D1&PID_4EE2` 恢复。

---

## 附：关键文件清单

| 文件 | 作用 |
|---|---|
| `scripts/build.sh` / `.github/workflows/build.yml` | 内核编译与 AnyKernel3 打包 |
| `config/droidspaces.config` | 内核配置 fragment（namespace/cgroup/md/LIO） |
| `scripts/98-fnos-storage.sh` | 宿主开机：LIO 导出、端口转发、调容器内脚本 |
| `scripts/fnos-storage-in.sh` | 容器内开机：md/LVM/挂载、各补丁自愈、文件通道账号 |
| `scripts/99-fnos-port.sh` | 宿主 5666 管理页 DNAT |
| `scripts/fake_prjquota.c` / `fnos-statx-shim.c` | 3.18 兼容垫片 |
| `/root/fnos-backup/fnos-acl-getfile-shim.c` | 应用安装 ACL 垫片源码 |
| `/root/fnos-backup/wallpaper/keeper.c` | 壁纸守护源码 |
