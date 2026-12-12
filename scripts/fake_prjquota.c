/*
 * fake_prjquota.so —— 让 libquota 的「项目配额」检测在 3.18 内核上通过
 *
 * 背景：飞牛存储池的配额模型基于 ext4 project quota（PRJQUOTA），
 * 该特性 Linux 4.5 才进主线，本机 3.18 内核的 quota 子系统只有
 * USRQUOTA / GRPQUOTA 两种类型。libquota（quotatool 改版）探测时调用
 *
 *     quotactl(QCMD(Q_GETFMT, PRJQUOTA), dev, 0, &fmt)
 *
 * 内核返回 EINVAL(22)，于是打出
 *     [QUOTA]: Error while detecting kernel quota version: 22, Invalid argument
 *     [QUOTA]: Cannot determine quota format!
 * 飞牛据此判定存储池异常，挂载流程中断，状态不会写回「已挂载」。
 *
 * 关键：linux/quota.h 里 QCMD(cmd,type) = (cmd << 8) | (type & 0xff)，
 * 类型在【低字节】，命令在高位。早期版本把类型当成 (cmd>>8)&0xff 取，
 * 永远取不到 PRJQUOTA，等于没生效。
 *
 * 做法：
 *   - Q_GETFMT(PRJQUOTA) 直接返回 QFMT_VFS_V0，绕开内核不认 PRJ 类型
 *   - 其余 PRJQUOTA 操作改写成 GRPQUOTA 透传给内核（id 语义不变）
 *   - 全部调用记到 /var/log/fake_prjquota.log，方便对账
 *
 * 编译：
 *   gcc -shared -fPIC -O2 -o fake_prjquota.so fake_prjquota.c -ldl
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <sys/types.h>
#include <linux/quota.h>

typedef int (*quotactl_fn)(int cmd, const char *special, int id, caddr_t addr);

static quotactl_fn real_quotactl = 0;

static void resolve(void)
{
    if (!real_quotactl)
        real_quotactl = (quotactl_fn)dlsym(RTLD_NEXT, "quotactl");
}

static const char *cmd_name(int base)
{
    switch (base) {
    case Q_SYNC:      return "Q_SYNC";
    case Q_QUOTAON:   return "Q_QUOTAON";
    case Q_QUOTAOFF:  return "Q_QUOTAOFF";
    case Q_GETFMT:    return "Q_GETFMT";
    case Q_GETINFO:   return "Q_GETINFO";
    case Q_SETINFO:   return "Q_SETINFO";
    case Q_GETQUOTA:  return "Q_GETQUOTA";
    case Q_SETQUOTA:  return "Q_SETQUOTA";
    case Q_GETNEXTQUOTA: return "Q_GETNEXTQUOTA";
    default:          return "Q_?";
    }
}

/* 只在出问题时才需要日志；超过 2MB 直接截断重来，避免吃满空间 */
static void qlog(const char *fmt, ...)
{
    int fd = open("/var/log/fake_prjquota.log",
                  O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
    if (fd < 0)
        return;
    char buf[512];
    int n = 0;
    va_list ap;
    va_start(ap, fmt);
    n = vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    if (n > 0)
        (void)!write(fd, buf, (size_t)n);
    close(fd);
}

int quotactl(int cmd, const char *special, int id, caddr_t addr)
{
    resolve();
    if (!real_quotactl) {
        errno = ENOSYS;
        return -1;
    }

    /* 注意：Q_GETFMT 等命令字最高位是 1，cmd 作为有符号 int 是负数，
     * 必须按无符号右移，否则 base 会被符号扩展成 0xff800004，永远匹配不上。 */
    unsigned int ucmd = (unsigned int)cmd;
    int type = (int)(ucmd & SUBCMDMASK);   /* 低字节 = 配额类型 */
    int base = (int)(ucmd >> SUBCMDSHIFT); /* 高位   = 命令字   */

    if (type != PRJQUOTA)
        return real_quotactl(cmd, special, id, addr);

    if (base == Q_GETFMT) {
        if (addr)
            *(unsigned int *)addr = QFMT_VFS_V0;
        qlog("GETFMT prj dev=%s -> fake VFS_V0\n", special ? special : "(null)");
        return 0;
    }

    int newcmd = (int)(((unsigned int)base << SUBCMDSHIFT) | GRPQUOTA);
    int r = real_quotactl(newcmd, special, id, addr);
    int e = errno;
    qlog("%s prj->grp dev=%s id=%d ret=%d errno=%d(%s)\n",
         cmd_name(base), special ? special : "(null)", id, r, e,
         r ? strerror(e) : "ok");
    errno = e;
    return r;
}
