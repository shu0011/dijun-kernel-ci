#!/usr/bin/env bash
# 编译期移植 SukiSU builtin 分支的 SELinux 隐藏策略（G2~G6）。
# sukisu 与 finasu 两个变体共用，保证两边行为与时序修复一致：
#   G2 selinux_hide enable() 入口早退，不运行期 patch write_op[] / LSM hook
#   G3 fake status 按需初始化 + 固定 enforcing=1/sequence=4/policyload=1
#   G4 动态隐藏名单/过滤器/毒化 helper + rules.c 登记 sepolicy 命令
#   G5 selinuxfs 事务写毒化 + validatetrans + /access seqNo=1
#   G6 hooks.c setprocattr/setselfattr/inode_setxattr 单次毒化（不再重复扫描）
set -euo pipefail

SRC="$(cd "${1:?用法: selinux_hide_builtin.sh <kernel-src-root>}" && pwd)"
HERE="$(cd "${2:-$(dirname "${BASH_SOURCE[0]}")/..}" && pwd)"

echo "==> G2 让 KSU 的 selinux_hide 不再运行期改 write_op[] / 挂 LSM hook"
# ksu_selinux_hide_enable() 会运行期 patch const 的 write_op[]（.rodata）
# 并 ksu_lsm_hook(my_setprocattr / my_inode_setxattr)。玄戒 EL2 下写只读页、
# 改 text 一律 -EFAULT，built-in 下还会写坏只读页 → 开机崩溃。
# 现在隐藏完全由 G4~G6 的编译期过滤器（builtin 分支策略）承担，这里在函数
# 入口直接返回 0，只保留 backup_sepolicy 不被 drop；manager 打开开关后
# feature_set 会把 ksu_selinux_hide_running 置 true。
python3 - "$SRC/drivers/kernelsu/feature/selinux_hide.c" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p).read()
needle = """    if (!backup_sepolicy) {
        pr_err("no backup sepolicy available, please save feature and reboot to retry!\\n");
        return -EAGAIN;
    }
"""
assert s.count(needle) == 1, "selinux_hide.c 里找不到 backup_sepolicy 检查"
early = """#ifdef CONFIG_KSU_SUSFS
    /* builtin 策略：隐藏不依赖 backup_policy，也不需要运行期 hook。 */
    ksu_selinux_hide_keep_backup = true;
    pr_info("selinux_hide: CONFIG_KSU_SUSFS=y, skip runtime hooks (compile-time filter)\\n");
    return 0;
#endif
"""
assert "skip runtime hooks (compile-time filter)" not in s, "G2 早退已存在"
s = s.replace(needle, early + needle, 1)
open(p, "w").write(s)
print("    selinux_hide.c: 入口早退分支已插入（不再依赖 backup_policy）")
PYEOF

echo "==> G3 fake status 按需初始化 + 固定 builtin 状态值"
# 1) 原上游 fake_status 初始化有两处时机陷阱：second_stage 时 policy 可能还没
#    enforce → 直接跳过；随后 post-fs-data 把 fake_status_initialize_key 关掉，
#    导致 selinuxfs 里那段「key 开着才初始化」永远不再执行。改为首次打开
#    /status 时按需初始化。
# 2) builtin 的 fake 页对外固定 enforcing=1、sequence=4、policyload=1(>=6.12)，
#    与 stock 开机收尾状态一致，不随加载/切换顺序漂移。
python3 - "$SRC/security/selinux/selinuxfs.c" "$SRC/drivers/kernelsu/feature/selinux_hide.c" <<'PYEOF'
import sys
sf, sh = sys.argv[1], sys.argv[2]
s = open(sf).read()

old_head = """\tstruct page    *status = selinux_kernel_status_page();

#ifdef CONFIG_KSU_SUSFS
\tif (likely(current_uid().val >= 10000 && ksu_selinux_hide_running)) {"""
new_head = """\tstruct page    *status = selinux_kernel_status_page();

#ifdef CONFIG_KSU_SUSFS
\t/* 按需初始化：不依赖 second_stage 的时机，也不看 static key。 */
\tif (!fake_status)
\t\tinitialize_fake_status();
\tif (likely(ksu_selinux_hide_app_gate())) {"""
assert s.count(old_head) == 1, "status open 头部没匹配上"
s = s.replace(old_head, new_head, 1)

old_ext = "extern void initialize_fake_status(void);"
assert s.count(old_ext) == 1, "selinuxfs.c: initialize_fake_status extern 没匹配上"
s = s.replace(old_ext, old_ext + "\nextern bool ksu_selinux_hide_app_gate(void);", 1)

old_key = """
#ifdef CONFIG_KSU_SUSFS
\tif (static_branch_unlikely(&fake_status_initialize_key)) {
\t\tif (!fake_status)
\t\t\tinitialize_fake_status();
\t}
#endif // #ifdef CONFIG_KSU_SUSFS
"""
assert s.count(old_key) == 1, "static key 初始化块没匹配上"
s = s.replace(old_key, "\n", 1)
open(sf, "w").write(s)

t = open(sh).read()
# 兼容 SukiSU main（void initialize_fake_status(void)）与 FinaSU（函数定义前带
# #ifdef CONFIG_KSU_SUSFS/#else 分支）：只改共享函数体。
old_guard = """    struct selinux_kernel_status *status = page_address(selinux_state.status_page);
    if (!status->enforcing && !ksu_late_loaded) {
        pr_warn("initialize_fake_status: skip not enforcing\\n");
        goto out;
    }
"""
new_guard = """    struct selinux_kernel_status *status = page_address(selinux_state.status_page);
"""
assert t.count(old_guard) == 1, "selinux_hide.c: enforcing 门槛锚点 %d" % t.count(old_guard)
t = t.replace(old_guard, new_guard, 1)
mem = "    memcpy(new_status, status, sizeof(*status));\n"
assert t.count(mem) == 1, "selinux_hide.c: new_status memcpy 锚点 %d" % t.count(mem)
a = t.index(mem) + len(mem)
b = t.index("\n    fake_status = new_page;\n", a)
fixed = """    /* builtin: 对外固定成 stock 开机收尾时的状态页 */
    new_status->enforcing = 1;
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 12, 0)
    new_status->sequence = 4;
    new_status->policyload = 1;
#else
    new_status->sequence = 0;
    new_status->policyload = 0;
#endif

"""
t = t[:a] + fixed + t[b+1:]
open(sh, "w").write(t)
print("    selinuxfs.c + selinux_hide.c: fake status 按需初始化并固定 builtin 状态值")
PYEOF

echo "==> G4 移植 builtin 策略：动态隐藏名单 + 过滤器 + sepolicy 登记"
# 上游 builtin 分支（gitea 5803ed42）与 main 的 selinux_hide 不是单点差别，而是
# 整套机制：
#   1) 隐藏对象是动态名单：init 预置 ksu / ksu_file / init->adb_data_file；
#      rules.c 每次「成功 apply」的 sepolicy 命令，把 type 或 (src,tgt) 规则对
#      登记进名单（manager 注入的规则正是检测软件 DirtySepolicy 的探针点）；
#   2) 命中名单不直接返回错误，而是把正在解析的 type 名就地改写成非法名，再交给
#      原生解析器走与「未知 type」完全相同的失败路径（错误码、事务状态、审计、
#      失败时序一致）；玄戒 EL2 不允许运行期写 text/rodata，这里全部编译期实现；
#   3) 名单用 RCU 发布：读取端 rcu_read_lock 内只读扫描；写入端（init/sepolicy
#      apply，均为进程上下文）互斥后整体复制新缓冲再 rcu_assign_pointer + kfree_rcu。
SH="$SRC/drivers/kernelsu/feature/selinux_hide.c"
RC="$SRC/drivers/kernelsu/selinux/rules.c"
python3 - "$SH" "$RC" <<'PYEOF'
import re, sys
sh, rc = sys.argv[1], sys.argv[2]

s = open(sh).read()
assert "ksu_selinux_hide_tx_filter" not in s, "builtin hide machinery 已存在"
code = r'''
/* ---- builtin SELinux 隐藏策略（编译期移植，CONFIG_KSU_SUSFS）------------
 * 对齐上游 builtin 分支 feature/selinux_hide.{c,h}：
 *   1) 隐藏名单动态维护：init 预置 ksu / ksu_file / init->adb_data_file，
 *      rules.c 每次成功 apply 的 sepolicy 命令再登记 type 或 (src,tgt) 规则对；
 *   2) 查询命中名单时把 type 名就地改写成非法名，让原生解析器按「未知 type」
 *      失败（错误码/事务状态/审计/失败时序与 stock 一致）；
 *   3) 不依赖 backup_sepolicy，不在运行期 patch text/rodata，也不注册 kprobe。
 * ------------------------------------------------------------------------ */
#include <linux/rcupdate.h>
#include <linux/sched.h>
#include <linux/seccomp.h>
#include <linux/thread_info.h>
#include <linux/threads.h>
#include <linux/delay.h>
#include <linux/dcache.h>
#include <linux/path.h>
#include <linux/lockdep.h>

/* 与 uapi/selinux.h 的 KSU_SEPOLICY_CMD_* 数值一致；不直接 include 该头，
 * 避免 FinaSU 的 header 用 static const 定义在 --Werror 下引入未用常量。 */
enum {
    KSU_HIDE_CMD_NORMAL_PERM = 1,
    KSU_HIDE_CMD_TYPE_STATE = 3,
    KSU_HIDE_CMD_TYPE = 4,
    KSU_HIDE_CMD_TYPE_ATTR = 5,
    KSU_HIDE_CMD_ATTR = 6,
};

void ksu_selinux_hide_track_cmd(u32 cmd, const char *args[], int argc);
bool ksu_selinux_hide_app_gate(void);
bool ksu_selinux_hide_tx_filter(struct file *file, char *data, size_t size, bool *is_access);
ssize_t ksu_selinux_hide_tx_result(struct file *file, char *data, ssize_t rv, bool hidden, bool is_access);
ssize_t ksu_selinux_hide_validatetrans_result(const char __user *buf, size_t count, ssize_t ret);
void ksu_selinux_hide_setprocattr_filter(void *value, size_t size);
void ksu_selinux_hide_setxattr_filter(const char *name, const void *value, size_t size);

struct ksu_hide_buf {
    struct rcu_head rcu;
    size_t len;
    char data[];
};

static struct ksu_hide_buf __rcu *ksu_hide_type_list;
static struct ksu_hide_buf __rcu *ksu_hide_rule_list;
static DEFINE_MUTEX(ksu_hide_list_mutex);

enum ksu_hide_query_mode {
    KSU_HIDE_QUERY_LABEL,
    KSU_HIDE_QUERY_ACCESS,
    KSU_HIDE_QUERY_PAIR,
    KSU_HIDE_QUERY_TRANS,
    KSU_HIDE_QUERY_LABEL_STRICT,
};

struct ksu_hide_token {
    const char *start;
    size_t len;
};

static inline bool ksu_hide_seccomp_enabled(void)
{
    return test_thread_flag(TIF_SECCOMP);
}

/* 所有 hook 的统一闸门：manager 已打开隐藏 + app-uid + 进程开着 seccomp。
 * builtin 的所有入口都带 ksu_is_seccomp_enabled() 判断（见 kernel_compat.h）。 */
bool ksu_selinux_hide_app_gate(void)
{
    return ksu_selinux_hide_running && ksu_selinux_hide_enabled &&
           ksu_hide_seccomp_enabled() && current_uid().val >= 10000;
}

static inline bool ksu_hide_is_space(char ch)
{
    return ch == ' ' || ch == '\t' || ch == '\n' || ch == '\v' ||
           ch == '\f' || ch == '\r';
}

/* 与 sscanf("%s") / context parser 相同的 token 边界：跳过前导空白，
 * 到空白或 NUL 为止；边界后的字节不参与判定。 */
static bool ksu_hide_next_token(const char *str, size_t limit, size_t *cursor,
                                struct ksu_hide_token *token)
{
    size_t pos = *cursor;

    while (pos < limit && ksu_hide_is_space(str[pos]))
        pos++;

    if (pos >= limit || str[pos] == '\0')
        return false;

    token->start = str + pos;
    while (pos < limit && str[pos] != '\0' && !ksu_hide_is_space(str[pos]))
        pos++;

    token->len = (size_t)((str + pos) - token->start);
    *cursor = pos;
    return token->len > 0;
}

/* 固定工作量窗口搜索：不因命中位置提前退出，命中/未命中扫描量一致。 */
static size_t ksu_hide_find(const struct ksu_hide_token *token,
                            const char *entry, size_t entry_len)
{
    const unsigned char *s = (const unsigned char *)token->start;
    const unsigned char *p = (const unsigned char *)entry;
    size_t found = (size_t)-1;
    size_t windows;
    size_t i, j;

    if (!entry_len || token->len < entry_len)
        return found;

    windows = token->len - entry_len + 1;
    for (i = 0; i < windows; i++) {
        unsigned int acc = 0;

        for (j = 0; j < entry_len; j++)
            acc |= (unsigned int)(s[i + j] ^ p[j]);

        found = acc ? found : i;
    }

    return found;
}

/* 把命中的 type 名就地改写成非法名（builtin 语义）：
 *   CONFIG_KSU_SUSFS：前两个字符改 '_'（ksu -> __u，ksu_file -> __u_file），
 *     与之配套的解析器不可能把 "__u" 当合法 type；
 *   非 SUSFS：ksu -> inv、ksu_file -> inv_file，其余把首字符 x <-> q。
 * 未命中时也执行同样次数的自拷贝存储，避免命中/未命中产生存储侧时序差。 */
static void ksu_hide_rewrite(struct ksu_hide_token *token, size_t off,
                             const char *entry, size_t entry_len)
{
    size_t name_len;
    char name[64];
    char *dst = (char *)token->start;
    const char *src = dst;
    size_t i;

    if (entry_len < 3)
        return;
    name_len = entry_len - 2;
    if (name_len > sizeof(name))
        return;

    for (i = 0; i < name_len; i++)
        name[i] = entry[i + 1];

#ifdef CONFIG_KSU_SUSFS
    name[0] = '_';
    if (name_len > 1)
        name[1] = '_';
#else
    if (name_len == sizeof("ksu") - 1 &&
        !memcmp(name, "ksu", sizeof("ksu") - 1))
        memcpy(name, "inv", sizeof("inv") - 1);
    else if (name_len == sizeof("ksu_file") - 1 &&
             !memcmp(name, "ksu_file", sizeof("ksu_file") - 1))
        memcpy(name, "inv_file", sizeof("inv_file") - 1);
    else
        name[0] = name[0] == 'x' ? 'q' : 'x';
#endif

    if (off != (size_t)-1 && off + 1 + name_len <= token->len) {
        dst = (char *)token->start + off + 1;
        src = name;
    } else if (name_len > token->len) {
        name_len = token->len;
    }

    for (i = 0; i < name_len; i++)
        dst[i] = src[i];
}

static bool ksu_hide_type_filter(struct ksu_hide_token *token, bool poison)
{
    struct ksu_hide_buf *type_buf;
    const char *hit_entry = NULL;
    size_t hit_len = 0;
    size_t hit_off = (size_t)-1;
    size_t offset = 0;

    rcu_read_lock();
    type_buf = rcu_dereference(ksu_hide_type_list);
    if (unlikely(!type_buf)) {
        rcu_read_unlock();
        return false;
    }

    while (offset < type_buf->len) {
        const char *entry = type_buf->data + offset;
        size_t entry_len = strlen(entry);
        size_t off = ksu_hide_find(token, entry, entry_len);

        if (off != (size_t)-1 && !hit_entry) {
            hit_entry = entry;
            hit_len = entry_len;
            hit_off = off;
        }
        offset += entry_len + 1;
    }

    if (poison)
        ksu_hide_rewrite(token, hit_off,
                         hit_entry ? hit_entry : ":ksu:",
                         hit_entry ? hit_len : sizeof(":ksu:") - 1);
    rcu_read_unlock();
    return !!hit_entry;
}

static bool ksu_hide_rule_filter(struct ksu_hide_token *src,
                                 struct ksu_hide_token *tgt, bool poison)
{
    struct ksu_hide_buf *rule_buf;
    const char *hit_entry = NULL;
    size_t hit_len = 0;
    size_t hit_off = (size_t)-1;
    size_t offset = 0;
    bool hit = false;

    rcu_read_lock();
    rule_buf = rcu_dereference(ksu_hide_rule_list);
    if (unlikely(!rule_buf)) {
        rcu_read_unlock();
        return false;
    }

    while (offset < rule_buf->len) {
        const char *src_rule = rule_buf->data + offset;
        size_t src_sz = strlen(src_rule);
        const char *tgt_rule = src_rule + src_sz + 1;
        size_t tgt_sz = strlen(tgt_rule);
        size_t src_off = ksu_hide_find(src, src_rule, src_sz);
        size_t tgt_off = ksu_hide_find(tgt, tgt_rule, tgt_sz);

        if (src_off != (size_t)-1 && tgt_off != (size_t)-1 && !hit) {
            hit = true;
            hit_off = src_off;
            hit_entry = src_rule;
            hit_len = src_sz;
        }
        offset += src_sz + 1 + tgt_sz + 1;
    }

    if (poison)
        ksu_hide_rewrite(src, hit_off,
                         hit_entry ? hit_entry : ":ksu:",
                         hit_entry ? hit_len : sizeof(":ksu:") - 1);
    rcu_read_unlock();
    return hit;
}

/* 返回 true = 这次查询涉及隐藏对象；poison=true 时已把它改写成非法 type。 */
static bool ksu_hide_filter(const char *str, size_t limit,
                            enum ksu_hide_query_mode mode, bool poison)
{
    struct ksu_hide_token src, tgt, cls, task;
    size_t cursor = 0;
    size_t index = 0;
    bool hit;

    if (!str || !limit)
        return false;

    if (mode == KSU_HIDE_QUERY_LABEL_STRICT) {
        struct ksu_hide_token whole;

        whole.start = str;
        whole.len = strnlen(str, limit);
        if (!whole.len)
            return false;
        return ksu_hide_type_filter(&whole, poison);
    }

#ifdef CONFIG_KSU_SUSFS
    /* SUSFS 内联路径只处理首个空白前 token，与 builtin 一致 */
    if (mode == KSU_HIDE_QUERY_LABEL) {
        struct ksu_hide_token label;

        if (!ksu_hide_next_token(str, limit, &cursor, &label))
            return false;
        return ksu_hide_type_filter(&label, poison);
    }
#else
    if (mode == KSU_HIDE_QUERY_LABEL) {
        struct ksu_hide_token whole;

        whole.start = str;
        whole.len = strnlen(str, limit);
        if (!whole.len)
            return false;
        return ksu_hide_type_filter(&whole, poison);
    }
#endif

    if (!ksu_hide_next_token(str, limit, &cursor, &src))
        return false;
    if (!ksu_hide_next_token(str, limit, &cursor, &tgt))
        return false;

    if (mode == KSU_HIDE_QUERY_ACCESS || mode == KSU_HIDE_QUERY_TRANS) {
        if (!ksu_hide_next_token(str, limit, &cursor, &cls))
            return false;

        /* sscanf("%hu") 要求可选符号 + 十进制数字；否则 stock 在解析
         * context 之前就已失败，这里也无需隐藏任何东西。 */
        if (cls.start[0] == '+' || cls.start[0] == '-')
            index++;
        if (index >= cls.len || cls.start[index] < '0' ||
            cls.start[index] > '9')
            return false;
    }

    /* /validatetrans 参数顺序 old, new, class, task；第四个 token 也要查。 */
    if (mode == KSU_HIDE_QUERY_TRANS &&
        !ksu_hide_next_token(str, limit, &cursor, &task))
        return false;

    hit = ksu_hide_type_filter(&src, poison);
    hit |= ksu_hide_type_filter(&tgt, poison);

    if (mode == KSU_HIDE_QUERY_TRANS) {
        hit |= ksu_hide_type_filter(&task, poison);
    } else if (mode == KSU_HIDE_QUERY_ACCESS) {
        hit |= ksu_hide_rule_filter(&src, &tgt, poison);
    }

    return hit;
}

static void ksu_hide_add_type_locked(const char *name)
{
    struct ksu_hide_buf *old, *newp;
    size_t needed = strlen(name) + 3;
    size_t old_len;
    char *w;

    old = rcu_dereference_protected(ksu_hide_type_list,
                                    lockdep_is_held(&ksu_hide_list_mutex));
    if (old) {
        size_t offset = 0;

        while (offset < old->len) {
            const char *cur = old->data + offset;
            char tmp[64];

            snprintf(tmp, sizeof(tmp), ":%s:", name);
            if (!strcmp(cur, tmp))
                return;
            offset += strlen(cur) + 1;
        }
    }

    old_len = old ? old->len : 0;
    newp = kmalloc(sizeof(*newp) + old_len + needed, GFP_KERNEL | __GFP_NOFAIL);
    newp->len = old_len + needed;
    if (old && old_len)
        memcpy(newp->data, old->data, old_len);
    w = newp->data + old_len;
    sprintf(w, ":%s:", name);
    rcu_assign_pointer(ksu_hide_type_list, newp);
    if (old)
        kfree_rcu(old, rcu);
    pr_info("selinux_hide: tracking type: %s\n", w);
}

static void ksu_hide_add_rule_locked(const char *src, const char *tgt)
{
    struct ksu_hide_buf *old, *newp;
    size_t needed = (strlen(src) + 3) + (strlen(tgt) + 3);
    size_t old_len;
    char *w_src, *w_tgt;

    old = rcu_dereference_protected(ksu_hide_rule_list,
                                    lockdep_is_held(&ksu_hide_list_mutex));
    if (old) {
        size_t offset = 0;

        while (offset < old->len) {
            const char *src_chk = old->data + offset;
            size_t src_sz = strlen(src_chk) + 1;
            const char *tgt_chk = src_chk + src_sz;
            size_t tgt_sz = strlen(tgt_chk) + 1;
            char src_buf[64], tgt_buf[64];

            snprintf(src_buf, sizeof(src_buf), ":%s:", src);
            snprintf(tgt_buf, sizeof(tgt_buf), ":%s:", tgt);
            if (!strcmp(src_chk, src_buf) && !strcmp(tgt_chk, tgt_buf))
                return;
            offset += src_sz + tgt_sz;
        }
    }

    old_len = old ? old->len : 0;
    newp = kmalloc(sizeof(*newp) + old_len + needed, GFP_KERNEL | __GFP_NOFAIL);
    newp->len = old_len + needed;
    if (old && old_len)
        memcpy(newp->data, old->data, old_len);
    w_src = newp->data + old_len;
    sprintf(w_src, ":%s:", src);
    w_tgt = w_src + strlen(w_src) + 1;
    sprintf(w_tgt, ":%s:", tgt);
    rcu_assign_pointer(ksu_hide_rule_list, newp);
    if (old)
        kfree_rcu(old, rcu);
    pr_info("selinux_hide: tracking rule: %s %s\n", w_src, w_tgt);
}

/* rules.c 在 apply_one_sepolicy_cmd 成功后调用（expected_argc 为实际参数个数）。 */
void ksu_selinux_hide_track_cmd(u32 cmd, const char *args[], int argc)
{
    if (!args || !args[0])
        return;

    mutex_lock(&ksu_hide_list_mutex);
    if (cmd == KSU_HIDE_CMD_TYPE || cmd == KSU_HIDE_CMD_TYPE_ATTR ||
        cmd == KSU_HIDE_CMD_TYPE_STATE || cmd == KSU_HIDE_CMD_ATTR) {
        ksu_hide_add_type_locked(args[0]);
    } else if (argc >= 2 && args[1]) {
        ksu_hide_add_rule_locked(args[0], args[1]);
    }
    mutex_unlock(&ksu_hide_list_mutex);
}

/* selinuxfs 事务写入口：按文件名选与 builtin 相同的查询模式并毒化缓冲。 */
bool ksu_selinux_hide_tx_filter(struct file *file, char *data, size_t size,
                                bool *is_access)
{
    const char *name;
    enum ksu_hide_query_mode mode;

    *is_access = false;
    if (!ksu_selinux_hide_app_gate())
        return false;
    if (!data || !size || size > SIMPLE_TRANSACTION_LIMIT - 1)
        return false;

    name = (const char *)file->f_path.dentry->d_name.name;
    if (!strcmp(name, "context")) {
        mode = KSU_HIDE_QUERY_LABEL_STRICT;
    } else if (!strcmp(name, "access")) {
        mode = KSU_HIDE_QUERY_ACCESS;
        *is_access = true;
    } else if (!strcmp(name, "create") || !strcmp(name, "relabel") ||
               !strcmp(name, "user") || !strcmp(name, "member")) {
        mode = KSU_HIDE_QUERY_PAIR;
    } else {
        *is_access = false;
        return false;
    }

    return ksu_hide_filter(data, size, mode, true);
}

/* 事务写收尾（builtin ksu_selinux_transaction_write 的后半段）：
 *  - hidden 但原生解析仍返回成功：清空 argresp 并改成 -EINVAL；
 *  - 非隐藏 /access：把 avdSeqNo 固定回 1，与假 status 页自洽。 */
ssize_t ksu_selinux_hide_tx_result(struct file *file, char *data, ssize_t rv,
                                   bool hidden, bool is_access)
{
    if (hidden && rv > 0) {
        struct simple_transaction_argresp *ar = file->private_data;

        if (ar) {
            ar->size = 0;
            ar->data[0] = '\0';
        }
        return -EINVAL;
    }

    if (rv > 0 && is_access) {
        u32 avd_allowed, ff, avd_auditallow, avd_auditdeny, avd_seqno, avd_flags;

        if (sscanf(data, "%x %x %x %x %u %x",
                   &avd_allowed, &ff, &avd_auditallow, &avd_auditdeny,
                   &avd_seqno, &avd_flags) == 6) {
            avd_seqno = 1;
            rv = scnprintf(data, SIMPLE_TRANSACTION_LIMIT,
                           "%x %x %x %x %u %x",
                           avd_allowed, ff, avd_auditallow, avd_auditdeny,
                           avd_seqno, avd_flags);
        }
    }
    return rv;
}

/* /validatetrans：builtin ksu_sel_write_validatetrans 的判定。 */
ssize_t ksu_selinux_hide_validatetrans_result(const char __user *buf,
                                              size_t count, ssize_t ret)
{
    char *kbuf;
    bool hidden;

    if (!ksu_selinux_hide_app_gate())
        return ret;
    if (!count || count >= PAGE_SIZE)
        return ret;

    kbuf = kmalloc(count + 1, GFP_KERNEL);
    if (!kbuf)
        return ret;
    if (copy_from_user(kbuf, buf, count)) {
        kfree(kbuf);
        return ret;
    }
    kbuf[count] = '\0';
    hidden = ksu_hide_filter(kbuf, count, KSU_HIDE_QUERY_TRANS, true);
    kfree(kbuf);

    if (hidden && (ret > 0 || ret == -EPERM))
        ret = -EINVAL;
    return ret;
}

/* setprocattr：builtin ksu_hide_setprocattr_inline。所有属性名统一过滤，
 * 不只 "current"（attr/exec、fscreate、keycreate、sockcreate 同为 oracle）。 */
void ksu_selinux_hide_setprocattr_filter(void *value, size_t size)
{
    char *str = value;

    if (!ksu_selinux_hide_app_gate())
        return;
    if (!str || !size || !str[0])
        return;

#ifndef CONFIG_KSU_SUSFS
    /* builtin：以换行开头的写法让 stock 跳过 context 解析直达 prepare_creds
     * 后的 sid==0 失败分支，与「非法 type」分支耗时不均；补 2us 对齐。
     * SUSFS 路径不参与该时序约束。 */
    if (str[0] == '\n') {
        udelay(2);
        return;
    }
#endif

    ksu_hide_filter(str, size, KSU_HIDE_QUERY_LABEL, true);
}

/* inode_setxattr：builtin ksu_hide_setxattr_inline。name 必须精确为
 * "security.selinux"；命中隐藏 type 时毒化 value，随后原生
 * selinux_inode_setxattr 按未知 type 失败（堵 Socket/NETLINK 侧信道）。 */
void ksu_selinux_hide_setxattr_filter(const char *name, const void *value,
                                      size_t size)
{
    char *str = (char *)value;

    if (!ksu_selinux_hide_app_gate())
        return;
    if (!name || !size || !str || !str[0])
        return;
    if (strcmp(name, "security.selinux"))
        return;

    ksu_hide_filter(str, size, KSU_HIDE_QUERY_LABEL, true);
}

/* init 预置（builtin ksu_selinux_hide_init_thread 的前 3 条登记）。 */
static int __init ksu_hide_seed_init(void)
{
    const char *args_ksu[] = { "ksu", NULL };
    const char *args_ksu_file[] = { "ksu_file", NULL };
    const char *args_init_adb[] = { "init", "adb_data_file", NULL };

    ksu_selinux_hide_track_cmd(KSU_HIDE_CMD_TYPE, args_ksu, 1);
    ksu_selinux_hide_track_cmd(KSU_HIDE_CMD_TYPE, args_ksu_file, 1);
    ksu_selinux_hide_track_cmd(KSU_HIDE_CMD_NORMAL_PERM, args_init_adb, 2);
    return 0;
}
late_initcall(ksu_hide_seed_init);
'''
s = s.rstrip() + "\n" + code
open(sh, "w").write(s)
print("    selinux_hide.c: builtin 名单/过滤器/编译期入口已追加")

# --- 2) rules.c: 每条成功 apply 的 sepolicy 命令登记进隐藏名单 ---
t = open(rc).read()
assert "ksu_selinux_hide_track_cmd" not in t, "rules.c 已接过 track_cmd"
m = re.search(r"^int handle_sepolicy\(void __user \*user_data, u64 data_len\)\n", t, re.M)
assert m, "rules.c: handle_sepolicy 定义没找到"
decl = "extern void ksu_selinux_hide_track_cmd(u32 cmd, const char *args[], int argc);\n\n"
t = t[:m.start()] + decl + t[m.start():]

pat = re.compile(r"(ret = apply_one_sepolicy_cmd\(db, &header, args\);\n\s*if \(ret < 0\) \{\n[^\n]*\n\s*\} else \{\n(\s*)success_cmd_count\+\+;)")
ms = list(pat.finditer(t))
assert len(ms) == 1, "rules.c: apply_one_sepolicy_cmd 成功点匹配数 %d" % len(ms)
t = pat.sub(lambda mm: mm.group(1) + "\n" + mm.group(2) +
            "ksu_selinux_hide_track_cmd(header.cmd, args, expected_argc);", t, count=1)
open(rc, "w").write(t)
print("    rules.c: 已接入 sepolicy 命令 -> 隐藏名单登记")
PYEOF

echo "==> G5 编译期接地：selinuxfs 事务写毒化 + validatetrans + /access seqno=1"
# builtin 在 arm64 下用 callsite hook 把 selinux_transaction_write 的
# simple_transaction_get 替换成 sh_simple_transaction_get 来毒化事务缓冲；
# SUSFS 下则用运行期 transaction_ops->write 包装。玄戒不能改 text/rodata，
# 直接在 selinuxfs.c 源码里夹在「拿到事务缓冲之后、原生 write_op 之前」：
#   - context/access/create/relabel/user/member 六类查询都先毒化；
#   - hidden 但原生返回成功则清空 argresp 返回 -EINVAL；
#   - 非隐藏 access 把 avdSeqNo 改回 1；
#   - /validatetrans 先跑原生再按 hidden 结果纠正为 -EINVAL（-EPERM 保留条件同 builtin）。
SF="$SRC/security/selinux/selinuxfs.c"
python3 - "$SF" <<'PYEOF'
import sys
sf = sys.argv[1]
t = open(sf).read()

old_ext = "extern bool ksu_selinux_hide_app_gate(void);"
assert t.count(old_ext) == 1, "selinuxfs.c: app_gate extern 没匹配上"
assert "ksu_selinux_hide_tx_filter(" not in t, "selinuxfs.c: tx 已接入"
new_ext = old_ext + """
extern bool ksu_selinux_hide_tx_filter(struct file *file, char *data, size_t size, bool *is_access);
extern ssize_t ksu_selinux_hide_tx_result(struct file *file, char *data, ssize_t rv, bool hidden, bool is_access);
extern ssize_t ksu_selinux_hide_validatetrans_result(const char __user *buf, size_t count, ssize_t ret);"""
t = t.replace(old_ext, new_ext, 1)

old_tx = """static ssize_t selinux_transaction_write(struct file *file, const char __user *buf, size_t size, loff_t *pos)
{
	ino_t ino = file_inode(file)->i_ino;
	char *data;
	ssize_t rv;

	if (ino >= ARRAY_SIZE(write_op) || !write_op[ino])
		return -EINVAL;

	data = simple_transaction_get(file, buf, size);
	if (IS_ERR(data))
		return PTR_ERR(data);

	rv = write_op[ino](file, data, size);
	if (rv > 0) {
		simple_transaction_set(file, rv);
		rv = size;
	}
	return rv;
}"""
new_tx = """static ssize_t selinux_transaction_write(struct file *file, const char __user *buf, size_t size, loff_t *pos)
{
	ino_t ino = file_inode(file)->i_ino;
	char *data;
	ssize_t rv;
#ifdef CONFIG_KSU_SUSFS
	bool ksu_hidden;
	bool ksu_is_access = false;
#endif

	if (ino >= ARRAY_SIZE(write_op) || !write_op[ino])
		return -EINVAL;

	data = simple_transaction_get(file, buf, size);
	if (IS_ERR(data))
		return PTR_ERR(data);

#ifdef CONFIG_KSU_SUSFS
	/* builtin 策略：在原生解析器读事务缓冲之前，把命中隐藏名单的 type 名
	   就地改写成非法名；随后 write_op 里的原生解析按「未知 type」失败。 */
	ksu_hidden = ksu_selinux_hide_tx_filter(file, data, size, &ksu_is_access);
#endif

	rv = write_op[ino](file, data, size);

#ifdef CONFIG_KSU_SUSFS
	if (ksu_hidden || ksu_is_access)
		rv = ksu_selinux_hide_tx_result(file, data, rv, ksu_hidden, ksu_is_access);
#endif

	if (rv > 0) {
		simple_transaction_set(file, rv);
		rv = size;
	}
	return rv;
}"""
assert t.count(old_tx) == 1, "selinuxfs.c: selinux_transaction_write 没匹配上"
t = t.replace(old_tx, new_tx, 1)

old_vt = """static ssize_t sel_write_validatetrans(struct file *file,
					const char __user *buf,
					size_t count, loff_t *ppos)
{
	char *oldcon = NULL, *newcon = NULL, *taskcon = NULL;"""
new_vt = """static ssize_t sel_write_validatetrans_stock(struct file *file,
					const char __user *buf,
					size_t count, loff_t *ppos)
{
	char *oldcon = NULL, *newcon = NULL, *taskcon = NULL;"""
assert t.count(old_vt) == 1, "selinuxfs.c: sel_write_validatetrans 定义没匹配上"
t = t.replace(old_vt, new_vt, 1)

anchor_vt = """static const struct file_operations sel_transition_ops = {
	.write		= sel_write_validatetrans,"""
wrap_vt = """static ssize_t sel_write_validatetrans(struct file *file,
					const char __user *buf,
					size_t count, loff_t *ppos)
{
	ssize_t ret = sel_write_validatetrans_stock(file, buf, count, ppos);

#ifdef CONFIG_KSU_SUSFS
	ret = ksu_selinux_hide_validatetrans_result(buf, count, ret);
#endif
	return ret;
}

""" + anchor_vt
assert t.count(anchor_vt) == 1, "selinuxfs.c: sel_transition_ops 没匹配上"
t = t.replace(anchor_vt, wrap_vt, 1)
open(sf, "w").write(t)
print("    selinuxfs.c: transaction/validatetrans 已接入 builtin 毒化")
PYEOF

echo "==> G6 编译期接地：hooks.c setprocattr/setselfattr/inode_setxattr 单次毒化"
# builtin 的 LSM 侧入口：
#   - security_setprocattr 包装：任何 attr 写值先毒化（不只 current）；
#   - selinux_setselfattr：lsm_set_self_attr 系统调用不经过 setprocattr 钩子，
#     同样在原生解析前毒化 ctx->ctx；
#   - security_inode_setxattr 包装：security.selinux 先毒化，再走原生。
# 注意：不再额外包装 selinux_lsm_setattr / selinux_inode_setxattr 里的
# security_context_to_sid 调用点 —— 那会让正常解析分支（A）比换行前缀分支（B）
# 多做一次完整名单扫描（实测 +~1us，DUCK/Maple 判为时序异常）。每个入口只毒化
# 一次后交给原生解析，A/B 两侧扫描成本一致，错误路径与 stock 相同。
HK="$SRC/security/selinux/hooks.c"
python3 - "$HK" <<'PYEOF'
import sys
hk = sys.argv[1]
t = open(hk).read()

anchor = "struct selinux_state selinux_state;\n"
assert t.count(anchor) == 1, "hooks.c: selinux_state 定义没匹配上"
ext = anchor + """extern void ksu_selinux_hide_setprocattr_filter(void *value, size_t size);
extern void ksu_selinux_hide_setxattr_filter(const char *name, const void *value, size_t size);
"""
t = t.replace(anchor, ext, 1)

old_handle = """static int handle_selinux_setprocattr(const char *name, void *value, size_t size)
{
	if ((likely(!strcmp(name, "current") &&
				current_uid().val >= 10000 &&
				ksu_selinux_hide_running)))
		return susfs_selinux_setprocattr(name, value, size);
	return selinux_setprocattr(name, value, size);
}"""
new_handle = """static int handle_selinux_setprocattr(const char *name, void *value, size_t size)
{
	/* builtin：所有 attr（current/exec/fscreate/keycreate/sockcreate）都在
	   解析前做同一套 type 毒化，堵住 attr/exec 等二进制存在性 oracle。 */
	ksu_selinux_hide_setprocattr_filter(value, size);
	return selinux_setprocattr(name, value, size);
}"""
assert t.count(old_handle) == 1, "hooks.c: handle_selinux_setprocattr 没匹配上"
t = t.replace(old_handle, new_handle, 1)

for fn in ["static int susfs_selinux_setprocattr(const char *name, void *value, size_t size)",
           "static int susfs_selinux_lsm_setattr(u64 attr, void *value, size_t size)"]:
    assert t.count(fn) == 1, "hooks.c: 找不到 " + fn
    t = t.replace(fn, fn.replace("static int ", "static int __maybe_unused "), 1)

old_self = """static int selinux_setselfattr(unsigned int attr, struct lsm_ctx *ctx,
			       u32 size, u32 flags)
{
	int rc;

	rc = selinux_lsm_setattr(attr, ctx->ctx, ctx->ctx_len);"""
new_self = """static int selinux_setselfattr(unsigned int attr, struct lsm_ctx *ctx,
			       u32 size, u32 flags)
{
	int rc;

#ifdef CONFIG_KSU_SUSFS
	/* builtin 语义：lsm_set_self_attr 系统调用不经过 setprocattr 钩子，
	   在原生解析前做同一套一次毒化（ctx 是 memdup_user 的可写内核缓冲）。 */
	ksu_selinux_hide_setprocattr_filter(ctx->ctx, ctx->ctx_len);
#endif
	rc = selinux_lsm_setattr(attr, ctx->ctx, ctx->ctx_len);"""
assert t.count(old_self) == 1, "hooks.c: selinux_setselfattr 没匹配上"
t = t.replace(old_self, new_self, 1)

mount = "\tLSM_HOOK_INIT(inode_setxattr, selinux_inode_setxattr),"
assert t.count(mount) == 1, "hooks.c: inode_setxattr 挂载点没匹配上"
assert "/* ---- builtin SELinux hide hooks ---- */" not in t, "hooks.c: handle 已插入过"

handle = r"""/* ---- builtin SELinux hide hooks ---- */
/* hooks.c 未直接 include linux/version.h，补齐版本判断 */
#include <linux/version.h>

/* builtin 语义：app 写 security.selinux 时先把隐藏 type 毒化成非法名，
   再走原生 selinux_inode_setxattr（权限/审计顺序保持 stock，隐藏 type
   与未知 type 得到同一个 -EINVAL）。 */
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 3, 0)
static int handle_selinux_inode_setxattr(struct mnt_idmap *idmap, struct dentry *dentry, const char *name,
                                         const void *value, size_t size, int flags)
#elif LINUX_VERSION_CODE >= KERNEL_VERSION(5, 12, 0)
static int handle_selinux_inode_setxattr(struct user_namespace *idmap, struct dentry *dentry, const char *name,
                                         const void *value, size_t size, int flags)
#else
static int handle_selinux_inode_setxattr(struct dentry *dentry, const char *name,
                                         const void *value, size_t size, int flags)
#endif
{
    ksu_selinux_hide_setxattr_filter(name, value, size);
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 3, 0)
    return selinux_inode_setxattr(idmap, dentry, name, value, size, flags);
#elif LINUX_VERSION_CODE >= KERNEL_VERSION(5, 12, 0)
    return selinux_inode_setxattr(idmap, dentry, name, value, size, flags);
#else
    return selinux_inode_setxattr(dentry, name, value, size, flags);
#endif
}

"""
hk_anchor = "static struct security_hook_list selinux_hooks[]"
assert t.count(hk_anchor) == 1, "hooks.c: selinux_hooks[] 定义没匹配上"
t = t.replace(hk_anchor, handle + hk_anchor, 1)
t = t.replace(mount, "\tLSM_HOOK_INIT(inode_setxattr, handle_selinux_inode_setxattr),", 1)
open(hk, "w").write(t)
print("    hooks.c: setprocattr/setselfattr/inode_setxattr 已接入 builtin 策略")
PYEOF
