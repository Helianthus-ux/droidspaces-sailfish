/*
 * fnos-statx-shim.so —— 让飞牛在 3.18 内核上正确判断「卷是否已挂载」
 *
 * 现象：/vol1 明明挂好了（/proc/mounts 里能看到），网页仍显示「未挂载」，
 * 设备信息存储空间 0B；手工把 mount.state 改成 1，几秒内又被改回 0。
 *
 * 根因（追踪 + 反汇编 storage.hdl 定位）：
 *   find_vol_mount_info(uuid, cache, n) 先调用 get_rdev(dev) 取设备号，
 *   get_rdev() 内部用 statx(2) 取 stx_rdev。statx 是 Linux 4.11 才有的
 *   系统调用，本机 3.18 内核直接返回 ENOSYS，于是 get_rdev 恒为 0；
 *   退化成 strcmp(挂载源, uuid) 又不相等（挂载源带 /dev/mapper/ 前缀），
 *   最终判定「卷未挂载」，并周期性把 mount.state 刷回 0。
 *
 * 做法：拦截 statx，内核不支持时用 fstatat(2) 的结果填充 struct statx，
 * 其中 stx_rdev_major/minor 按 3.18 的 new_encode_dev 规则还原，
 * 保证 get_rdev 与挂载表里的 rdev 一致。
 * 另外顺手处理「裸 LVM 名」：不含斜杠且以 trim_ 开头时补 /dev/mapper/。
 *
 * 编译：
 *   gcc -shared -fPIC -O2 -o fnos-statx-shim.so fnos-statx-shim.c -ldl
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <sys/types.h>
#include <unistd.h>

typedef int (*statx_fn)(int dirfd, const char *pathname, int flags,
                        unsigned int mask, struct statx *statxbuf);

static statx_fn real_statx;

static void qlog(const char *fmt, ...)
{
    /* 日志只用于排障：超过 256KB 就不再写，避免长期运行把分区写满 */
    struct stat ls;
    if (stat("/var/log/fnos-statx-shim.log", &ls) == 0 && ls.st_size > 262144)
        return;

    int fd = open("/var/log/fnos-statx-shim.log",
                  O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
    if (fd < 0)
        return;
    char buf[512];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    if (n > 0)
        (void)!write(fd, buf, (size_t)n);
    close(fd);
}

/* 3.18 的 huge_encode_dev：minor 低 8 位 + major 12 位 + minor 高 12 位 */
static unsigned int enc_major(unsigned long long dev)
{
    return (unsigned int)(((dev >> 8) & 0xfff) | ((dev >> 32) & ~0xfffULL));
}

static unsigned int enc_minor(unsigned long long dev)
{
    return (unsigned int)((dev & 0xff) | ((dev >> 12) & ~0xffULL));
}

static int emulate_statx(int dirfd, const char *path, int flags,
                         unsigned int mask, struct statx *sx)
{
    struct stat st;
    int f = 0;
    if (flags & AT_SYMLINK_NOFOLLOW)
        f |= AT_SYMLINK_NOFOLLOW;

    if (fstatat(dirfd, path, &st, f) != 0)
        return -1;

    memset(sx, 0, sizeof(*sx));
    sx->stx_mask = STATX_BASIC_STATS;
    sx->stx_blksize = (unsigned int)st.st_blksize;
    sx->stx_nlink = (unsigned int)st.st_nlink;
    sx->stx_uid = st.st_uid;
    sx->stx_gid = st.st_gid;
    sx->stx_mode = (unsigned short)st.st_mode;
    sx->stx_ino = st.st_ino;
    sx->stx_size = (unsigned long long)st.st_size;
    sx->stx_blocks = (unsigned long long)st.st_blocks;
    sx->stx_atime.tv_sec = st.st_atim.tv_sec;
    sx->stx_atime.tv_nsec = st.st_atim.tv_nsec;
    sx->stx_mtime.tv_sec = st.st_mtim.tv_sec;
    sx->stx_mtime.tv_nsec = st.st_mtim.tv_nsec;
    sx->stx_ctime.tv_sec = st.st_ctim.tv_sec;
    sx->stx_ctime.tv_nsec = st.st_ctim.tv_nsec;
    sx->stx_dev_major = major(st.st_dev);
    sx->stx_dev_minor = minor(st.st_dev);
    sx->stx_rdev_major = major(st.st_rdev);
    sx->stx_rdev_minor = minor(st.st_rdev);
    /* extra fields not covered by BASIC_STATS are masked off */
    sx->stx_mask &= ~(STATX_BTIME);
    return 0;
}

static int should_fix(const char *p)
{
    if (!p || p[0] == '/')
        return 0;
    if (strncmp(p, "trim_", 5) != 0)
        return 0;
    size_t n = strlen(p);
    return n > 5 && n < 200;
}

int statx(int dirfd, const char *pathname, int flags, unsigned int mask,
          struct statx *statxbuf)
{
    if (!real_statx)
        real_statx = (statx_fn)dlsym(RTLD_NEXT, "statx");

    char tmp[256];
    const char *path = pathname;
    if (should_fix(pathname)) {
        snprintf(tmp, sizeof(tmp), "/dev/mapper/%s", pathname);
        path = tmp;
    }

    int r = 0;
    int saved = 0;

    if (real_statx) {
        r = real_statx(dirfd, path, flags, mask, statxbuf);
        if (r == 0)
            return 0;
        saved = errno; /* 3.18: 无 statx 系统调用，返回 ENOSYS/EINVAL */
    }

    if (emulate_statx(dirfd, path, flags, mask, statxbuf) == 0) {
        qlog("statx-emul %s rdev=%u:%u\n", path, statxbuf->stx_rdev_major,
             statxbuf->stx_rdev_minor);
        return 0;
    }

    errno = saved ? saved : ENOSYS;
    return -1;

    if (path != pathname)
        qlog("statx %s -> %s ret=%d\n", pathname, path, r);
    return r;
}
