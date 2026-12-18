#!/usr/bin/env bash
# 集成 SukiSU + SUSFS 的 SELinux 隐藏。
#
# KSU 部分严格按官方指南来（docs/guide/how-to-integrate.md）：
#   curl -LSs .../kernel/setup.sh | bash -s <branch>
# 官方脚本负责 clone、链到 drivers/kernelsu、改 drivers/Makefile 与 drivers/Kconfig。
# 之前手写这套搬运，在 symlink、obj- 重复、版本串上连踩三个坑，没必要重复。
#
# 分支：
#   main     kprobe/kretprobe + sys_enter tracepoint 运行时注册（built-in 也照注册）
#   builtin  不注册 kprobe，需在内核源码手动调用 hook 入口 —— 想让
#            kprobes/list 彻底干净必须用它，但要改 execveat/faccessat/stat/read
#            等七处，先让系统能起来再切
set -euo pipefail

# 必须转成绝对路径：下面会 cd "$SRC"，之后再拿相对路径拼 "$SRC/drivers/..."
# 就会变成 kernel/kernel/drivers/...，symlink 检查全部落空。
SRC="$(cd "${SRC:-kernel}" && pwd)"
KSU_BRANCH="${KSU_BRANCH:-main}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# 对齐官方原厂的 f2fs / scsi / quota / pkvm 补丁。必须在 finasu 分流之前执行，
# 这样 sukisu 与 finasu 两个 variant 都能拿到。
bash "$HERE/ci/apply_official_features.sh" "$SRC" "$HERE"

# finasu-native：走 LyraVoid/FinaSU 原生内核集成，与下面的 SukiSU 路径互斥。
if [ "${KSU_VARIANT:-sukisu}" = "finasu" ]; then
    echo "==> [finasu] 使用 FinaSU 原生内核集成（跳过 SukiSU 路径）"
    export SRC KSU_VARIANT
    exec bash "$HERE/ci/integrate_finasu.sh"
fi

echo "==> A 按官方指南集成 KernelSU（分支 $KSU_BRANCH）"
cd "$SRC"
# setup.sh 只在 KernelSU 不存在时才 clone，而且源只有一个（偶发连不上就整步失败）。
# 这里先自己带重试 clone 好，setup.sh 会直接复用（跳过 clone，只做 checkout/链接）。
clone_ksu_repo() {
    local url="$1"
    local attempt=1
    while [ "$attempt" -le 3 ]; do
        rm -rf "$SRC/KernelSU"
        if git clone --depth=1 "$url" "$SRC/KernelSU"; then
            # setup.sh 接下来会 git checkout "$KSU_BRANCH"；depth=1 的默认分支
            # 不带旧 tag，这里按 tag / 分支各补一次（都不匹配就交给 setup.sh 的兜底）
            git -C "$SRC/KernelSU" fetch --depth=1 origin \
                "+refs/tags/$KSU_BRANCH:refs/tags/$KSU_BRANCH" 2>/dev/null || \
            git -C "$SRC/KernelSU" fetch --depth=1 origin \
                "+refs/heads/$KSU_BRANCH:refs/remotes/origin/$KSU_BRANCH" 2>/dev/null || true
            return 0
        fi
        echo "!! clone $url 失败（第 $attempt/3 次）"
        attempt=$((attempt + 1))
        sleep 5
    done
    return 1
}

KSU_CLONED=0
for ksu_url in \
    "https://github.com/SukiSU-Nova/SukiSU-Nova" \
    "https://git.zako.shirkneko.top:20004/shirkneko/SukiSU"; do
    if clone_ksu_repo "$ksu_url"; then
        echo "    KernelSU 已从 $ksu_url 克隆"
        KSU_CLONED=1
        break
    fi
done
[ "$KSU_CLONED" = "1" ] || { echo "!! KernelSU 克隆失败：2 个源 x 3 次全部失败"; exit 1; }

curl -LSs "https://raw.githubusercontent.com/SukiSU-Nova/SukiSU-Nova/main/kernel/setup.sh" \
    | bash -s "$KSU_BRANCH"

echo "==> B symlink 换成实目录"
# setup.sh 用 ln -s 链过去。打 SUSFS 补丁会污染上游仓库，而且 kbuild 在
# symlink 下解析 $(src) 容易出岔子，换成实拷贝。
if [ -L "$SRC/drivers/kernelsu" ]; then
    target=$(readlink -f "$SRC/drivers/kernelsu")
    rm -f "$SRC/drivers/kernelsu"
    cp -aL "$target" "$SRC/drivers/kernelsu"
    echo "    $target -> drivers/kernelsu"
fi
[ -d "$SRC/drivers/kernelsu" ] || { echo "!! drivers/kernelsu 不存在"; exit 1; }

echo "==> B2 finasu: 让 get_info 上报 hook 类型"
# FinaSU 管理器的「钩子类型」来自 ksu_get_info_cmd.flags 的 1<<6 / 1<<7 / 1<<8，
# SukiSU-Nova 完全没有这几个位，所以一直显示「旧版/未知」。
# 本内核的 syscall 重定向走 sys_enter tracepoint，因此上报 TRACEPOINT；
# READY 只在 tracepoint 注册成功时置位，失败时管理器会显示「（异常）」。
python3 - "$SRC" <<'PYEOF'
import sys
root = sys.argv[1] + "/drivers/kernelsu"

# 1) hook/syscall_hook_manager.c：记录 tracepoint 是否注册成功
p = root + "/hook/syscall_hook_manager.c"
s = open(p).read()
if "ksu_syscall_hook_ready" not in s:
    anchor = "void __init ksu_syscall_hook_manager_init(void)\n{"
    assert s.count(anchor) == 1, "hook manager: init 锚点"
    s = s.replace(
        anchor,
        "/* finasu: 供 supercall get_info 上报 hook 是否就绪 */\n"
        "bool ksu_syscall_hook_ready = false;\n\n" + anchor,
        1,
    )
    ok = '        pr_info("hook_manager: sys_enter tracepoint registered\\n");'
    assert s.count(ok) == 1, "hook manager: 注册成功日志锚点"
    s = s.replace(ok, ok + "\n        ksu_syscall_hook_ready = true;", 1)
    open(p, "w").write(s)
    print("    hook manager: ready 标记已加")

# 2) supercall/dispatch.c：新旧两条 get_info 路径都上报
#    标记用局部 #define，不写进 uapi 头，避免 static const 在未引用它的
#    编译单元里触发 -Wunused-const-variable。
p = root + "/supercall/dispatch.c"
s = open(p).read()
if "KSU_GET_INFO_FLAG_HOOK_TRACEPOINT" not in s:
    inc = '#include "klog.h" // IWYU pragma: keep'
    assert s.count(inc) == 1, "dispatch.c: klog include 锚点"
    head = (
        "/* finasu: 与 FinaSU 管理器共享的 hook 后端标记（SukiSU-Nova 未定义） */\n"
        "#ifndef KSU_GET_INFO_FLAG_HOOK_TRACEPOINT\n"
        "#define KSU_GET_INFO_FLAG_HOOK_TRACEPOINT (1U << 6)\n"
        "#endif\n"
        "#ifndef KSU_GET_INFO_FLAG_HOOK_READY\n"
        "#define KSU_GET_INFO_FLAG_HOOK_READY (1U << 8)\n"
        "#endif\n"
        "extern bool ksu_syscall_hook_ready;\n"
    )
    s = s.replace(inc, head + inc, 1)
    block = (
        "    /* finasu: 上报 syscall hook 后端，本内核走 sys_enter tracepoint */\n"
        "#ifdef CONFIG_HAVE_SYSCALL_TRACEPOINTS\n"
        "    cmd.flags |= KSU_GET_INFO_FLAG_HOOK_TRACEPOINT;\n"
        "    if (ksu_syscall_hook_ready)\n"
        "        cmd.flags |= KSU_GET_INFO_FLAG_HOOK_READY;\n"
        "#endif\n"
    )
    n = s.count("    cmd.features = KSU_FEATURE_MAX;")
    assert n == 2, "dispatch.c: get_info 锚点数量 %d" % n
    s = s.replace("    cmd.features = KSU_FEATURE_MAX;", block + "    cmd.features = KSU_FEATURE_MAX;")
    open(p, "w").write(s)
    print("    dispatch.c: hook 类型上报已注入 %d 处" % n)
PYEOF

echo "==> C 注册 CONFIG_KSU_SUSFS"
# 上游没有 SUSFS 开关，补一个。放 drivers/Kconfig 而非 kernelsu 的 Kconfig，
# 让 KSU 目录保持与上游一致，方便日后 diff。
python3 - "$SRC/drivers/Kconfig" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p).read()
if 'config KSU_SUSFS' in s:
    print("    已存在，跳过")
    sys.exit(0)
block = """
config KSU_SUSFS
	bool "SUSFS (built-in full port)"
	depends on KSU
	default y
	help
	  SUSFS built-in 移植：SELinux 隐藏 + sus_path/mount/kstat/map、
	  spoof uname/cmdline，以及 ksu_susfs 命令字 ABI。

config KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS
	bool "Hide ksu/susfs symbols from /proc/kallsyms"
	depends on KSU_SUSFS
	default y
	help
	  Upstream SUSFS 的符号隐藏：在 kernel/kallsyms.c 的 s_show() 里按前缀
	  过滤 ksu_/susfs_ 等符号名。编译期实现，零 kprobe。

config KSU_SUSFS_ENABLE_LOG
	bool "Enable SUSFS kernel logging (static key)"
	depends on KSU_SUSFS
	default y
	help
	  Runtime-switchable SUSFS logging via CMD_SUSFS_ENABLE_LOG.

config KSU_SUSFS_OPEN_REDIRECT
	bool "Enable SUSFS open_redirect"
	depends on KSU_SUSFS
	default y
	help
	  Redirect a target path to a user-defined path on openat.

config KSU_SUSFS_PRIORITY_UID_FILTER
	bool "Enable SUSFS priority UID filter"
	depends on KSU_SUSFS
	default y
	help
	  Hide user-defined uids from get/setpriority and ioprio syscalls.
	  (SUS_PATH_UID_FILTER shares the SUS_PATH gate; it has no own CONFIG.)

"""
i = s.rfind("endmenu")
if i < 0:
    s = s + block
else:
    s = s[:i] + block + s[i:]
open(p, "w").write(s)
print("    KSU_SUSFS 已插入 drivers/Kconfig 的 endmenu 之前")
PYEOF

echo "==> D 合 SUSFS 的 SELinux 补丁"
patch -p1 -d "$SRC" --forward < "$HERE/patches/susfs-selinux.patch"

echo "==> E 加桥接层"
cp "$HERE/patches/susfs_bridge.c" "$SRC/fs/susfs_bridge.c"
grep -q 'susfs_bridge' "$SRC/fs/Makefile" || \
    printf '\nobj-$(CONFIG_KSU_SUSFS) += susfs_bridge.o\n' >> "$SRC/fs/Makefile"

echo "==> F 导出 KSU selinux_hide 的状态符号"
# SUSFS 的 hooks.c 补丁要读：
#   extern bool ksu_selinux_hide_running __read_mostly;
# 这几个在 KSU 里是 static，编译期各文件互不干扰，链接时才报 undefined。
SH="$SRC/drivers/kernelsu/feature/selinux_hide.c"
python3 - "$SH" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p).read()
subs = [
    ("static bool ksu_selinux_hide_running __read_mostly = false;",
     "bool ksu_selinux_hide_running __read_mostly = false;"),
    ("static DEFINE_STATIC_KEY_FALSE(fake_status_initialize_key);",
     "void initialize_fake_status(void);\nDEFINE_STATIC_KEY_FALSE(fake_status_initialize_key);"),
    ("static struct page *fake_status = NULL;",
     "struct page *fake_status;"),
    ("static void initialize_fake_status()",
     "void initialize_fake_status(void)"),
]
for old, new in subs:
    if old not in s:
        sys.exit("selinux_hide.c 里找不到: " + old)
    s = s.replace(old, new, 1)
open(p, "w").write(s)
print("    已导出 4 个符号")
PYEOF

echo "==> G 固定 KSU 版本串"
# Kbuild 里 KSU_VERSION_FULL 靠 git describe 拼，分支名会是 main。
# 用户要 @shushu，直接写死；sha 和 tag 从 setup.sh 克隆的仓库里读。
KSU_SHA=$(git -C "$SRC/KernelSU" rev-parse --short=8 HEAD 2>/dev/null || echo unknown)
# Nova 的 CI 会推一个 manager-ci 标签，它比 v3.0.0 还晚，describe 优先选中它，
# 版本串于是变成 vmanager-ci-<sha>@shushu。只认语义化版本标签。
KSU_TAG=$(git -C "$SRC/KernelSU" tag --list 'v[0-9]*' --sort=-v:refname 2>/dev/null | head -1 | sed 's/^v//' || true)
[ -n "${KSU_TAG:-}" ] || KSU_TAG=3.0.0
sed -i "s|^KSU_VERSION_FULL := .*|KSU_VERSION_FULL := v${KSU_TAG}-${KSU_SHA}@shushu|" \
    "$SRC/drivers/kernelsu/Kbuild"
grep -n 'KSU_VERSION_FULL :=' "$SRC/drivers/kernelsu/Kbuild"

echo "==> G-ver 版本码 = 30000 + 提交数 + 996（上游现行口径，不写死）"
# 上游 Kbuild 的公式：KSU_VERSION = VERSION_BASE(30000) + LOCAL_COUNT + VERSION_OFFSET(996)。
# 关键是 LOCAL_COUNT 取哪份历史：上游自己用的是 gitea 镜像的 commits 总数；
# GitHub 是重写过的导出，同一个 ref 数量不同（v3.0.0 = 4001 vs 4004，main = 4008 vs 4097），
# 拿 GitHub 数会差几十，版本码就对不上管理器。所以这里直接查 gitea 的 X-Total-Count。
# 实测：v3.0.0 → 4004 → 35000（官方 Release 35000-6）
#       main   → 4097 → 35093（当天 manager-ci 35093）
# 换 tag / 换分支时数字自动跟着变，不是常量。
KSU_COUNT=$(curl -sk --max-time 25 --retry 3 -D - -o /dev/null \
    "https://git.zako.shirkneko.top:20004/api/v1/repos/shirkneko/SukiSU/commits?sha=${KSU_BRANCH}&limit=1" \
    2>/dev/null | tr -d '\r' | sed -n 's/^[Xx]-[Tt]otal-[Cc]ount:[[:space:]]*\([0-9]*\).*/\1/p' | head -1)
if [ -z "${KSU_COUNT:-}" ]; then
    # 兜底：补全历史后数本地提交（GitHub 历史与 gitea 不一致，可能偏小）
    git -C "$SRC/KernelSU" fetch --unshallow --tags -q 2>/dev/null || true
    KSU_COUNT=$(git -C "$SRC/KernelSU" rev-list --count HEAD 2>/dev/null || echo 0)
    echo "    !! gitea 接口未取到提交数，退回本地 git = ${KSU_COUNT}（可能与管理器不一致）"
fi
[ "${KSU_COUNT:-0}" -gt 3000 ] || { echo "!! 提交数异常（${KSU_COUNT:-0}），拒绝用错误版本码构建"; exit 1; }
KSU_VER=$((30000 + KSU_COUNT + 996))
echo "    KSU 版本码 = 30000 + ${KSU_COUNT} + 996 = ${KSU_VER}（ref=${KSU_BRANCH}）"
sed -i "s|^KSU_VERSION     := .*|KSU_VERSION     := ${KSU_VER}|" "$SRC/drivers/kernelsu/Kbuild"
grep -n '^KSU_VERSION' "$SRC/drivers/kernelsu/Kbuild"
# B 步骤 cp -aL 之后 drivers/kernelsu 是实目录，Kbuild 里 $(KSU_SRC)/../.git 的判断要这个指针
if [ ! -e "$SRC/drivers/.git" ] && [ -e "$SRC/KernelSU/.git" ]; then
    ln -s "$SRC/KernelSU/.git" "$SRC/drivers/.git"
    echo "    drivers/.git -> $SRC/KernelSU/.git"
fi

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
start_key = "void initialize_fake_status(void)\n{"
assert t.count(start_key) == 1, "selinux_hide.c: initialize_fake_status 定义没匹配上"
start = t.index(start_key)
end = t.index("\n}\n", start) + len("\n}\n")
new_fn = r'''void initialize_fake_status(void)
{
    mutex_lock(&selinux_state.status_lock);
    if (fake_status)
        goto out;
    if (!selinux_state.status_page) {
        pr_warn("initialize_fake_status: status_page not exist\n");
        goto out;
    }

    struct page *new_page = alloc_page(GFP_KERNEL | __GFP_ZERO);
    if (!new_page) {
        pr_err("initialize_fake_status: failed to allocate page\n");
        goto out;
    }

    struct selinux_kernel_status *status = page_address(selinux_state.status_page);
    struct selinux_kernel_status *new_status = page_address(new_page);
    memcpy(new_status, status, sizeof(*status));
    /* builtin: 对外固定成 stock 开机收尾时的状态页 */
    new_status->enforcing = 1;
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 12, 0)
    new_status->sequence = 4;
    new_status->policyload = 1;
#else
    new_status->sequence = 0;
    new_status->policyload = 0;
#endif
    fake_status = new_page;
    pr_info("initialize_fake_status initialized: sequence=%d, policyload=%d, enforcing=%d\n",
            new_status->sequence, new_status->policyload, new_status->enforcing);
out:
    mutex_unlock(&selinux_state.status_lock);
}
'''
t = t[:start] + new_fn + t[end:]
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
#include "uapi/selinux.h"

void ksu_selinux_hide_track_cmd(u32 cmd, const char *args[], int argc);
bool ksu_selinux_hide_app_gate(void);
bool ksu_selinux_hide_tx_filter(struct file *file, char *data, size_t size, bool *is_access);
ssize_t ksu_selinux_hide_tx_result(struct file *file, char *data, ssize_t rv, bool hidden, bool is_access);
ssize_t ksu_selinux_hide_validatetrans_result(const char __user *buf, size_t count, ssize_t ret);
void ksu_selinux_hide_setprocattr_filter(void *value, size_t size);
void ksu_selinux_hide_setxattr_filter(const char *name, const void *value, size_t size);
int ksu_selinux_hide_checked_context_to_sid(const char *scontext, u32 scontext_len, u32 *sid, gfp_t gfp);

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
    if (cmd == KSU_SEPOLICY_CMD_TYPE || cmd == KSU_SEPOLICY_CMD_TYPE_ATTR ||
        cmd == KSU_SEPOLICY_CMD_TYPE_STATE || cmd == KSU_SEPOLICY_CMD_ATTR) {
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

/* security_context_to_sid 兜底（builtin sh_security_context_to_sid_core）：
 * 即使毒化没生效（例如内核内部调用者传入只读字符串），也先跑原生再按
 * hidden 强制 -EINVAL；不写 scontext。 */
int ksu_selinux_hide_checked_context_to_sid(const char *scontext,
                                            u32 scontext_len, u32 *sid,
                                            gfp_t gfp)
{
    bool hidden = false;
    int ret;

    if (ksu_selinux_hide_app_gate() && scontext && scontext_len)
        hidden = ksu_hide_filter(scontext, scontext_len,
                                 KSU_HIDE_QUERY_LABEL, false);
    ret = security_context_to_sid(scontext, scontext_len, sid, gfp);
    return hidden ? -EINVAL : ret;
}

/* init 预置（builtin ksu_selinux_hide_init_thread 的前 3 条登记）。 */
static int __init ksu_hide_seed_init(void)
{
    const char *args_ksu[] = { "ksu", NULL };
    const char *args_ksu_file[] = { "ksu_file", NULL };
    const char *args_init_adb[] = { "init", "adb_data_file", NULL };

    ksu_selinux_hide_track_cmd(KSU_SEPOLICY_CMD_TYPE, args_ksu, 1);
    ksu_selinux_hide_track_cmd(KSU_SEPOLICY_CMD_TYPE, args_ksu_file, 1);
    ksu_selinux_hide_track_cmd(KSU_SEPOLICY_CMD_NORMAL_PERM, args_init_adb, 2);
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

echo "==> G6 编译期接地：hooks.c setprocattr/setxattr 毒化 + context_to_sid 兜底"
# builtin 的 LSM 侧：
#   - security_setprocattr 包装：任何 attr 写值先毒化（不只 current）；
#   - security_inode_setxattr 包装：security.selinux 先毒化，再走原生；
#   - selinux_inode_setxattr / selinux_lsm_setattr 内对
#     security_context_to_sid_core 的 callsite hook：hidden 就强制 -EINVAL（只读判断）。
# 玄戒不能打 callsite 分支补丁，直接把这两个调用点换成导出 helper；
# LSM 挂载点则把 D 补丁里的 handle_selinux_setprocattr 改成「毒化 + 原生」，
# inode_setxattr 新增 handle + 换表项。
HK="$SRC/security/selinux/hooks.c"
python3 - "$HK" <<'PYEOF'
import sys
hk = sys.argv[1]
t = open(hk).read()

anchor = "struct selinux_state selinux_state;\n"
assert t.count(anchor) == 1, "hooks.c: selinux_state 定义没匹配上"
ext = anchor + """extern void ksu_selinux_hide_setprocattr_filter(void *value, size_t size);
extern void ksu_selinux_hide_setxattr_filter(const char *name, const void *value, size_t size);
extern int ksu_selinux_hide_checked_context_to_sid(const char *scontext, u32 scontext_len, u32 *sid, gfp_t gfp);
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

old_lsm = """		error = security_context_to_sid(value, size,
						&sid, GFP_KERNEL);"""
new_lsm = """		error = ksu_selinux_hide_checked_context_to_sid(value, size,
						&sid, GFP_KERNEL);"""
assert t.count(old_lsm) == 1, "hooks.c: lsm_setattr context_to_sid 没匹配上"
t = t.replace(old_lsm, new_lsm, 1)

old_xattr = """	rc = security_context_to_sid(value, size, &newsid,
				     GFP_KERNEL);
	if (rc == -EINVAL) {"""
new_xattr = """	rc = ksu_selinux_hide_checked_context_to_sid(value, size, &newsid,
				     GFP_KERNEL);
	if (rc == -EINVAL) {"""
assert t.count(old_xattr) == 1, "hooks.c: inode_setxattr context_to_sid 没匹配上"
t = t.replace(old_xattr, new_xattr, 1)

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
print("    hooks.c: setprocattr/setxattr/context_to_sid 已接入 builtin 策略")
PYEOF

if [ "${SUSFS_UPSTREAM:-0}" = "1" ]; then
    echo "==> [upstream-align] 官方 SUSFS 移植（vendor + 官方补丁 + 6.18 适配）"
    bash "$HERE/ci/susfs_upstream.sh" "$SRC" "$HERE"
fi

if ! [ "${SUSFS_UPSTREAM:-0}" = "1" ]; then
echo "==> I 阶段1：SUSFS spoof_uname（built-in，proc 接口，零运行期改写）"
cp "$HERE/patches/susfs_uname.c" "$SRC/fs/susfs_uname.c"
cp "$HERE/patches/susfs_uname.h" "$SRC/include/linux/susfs_uname.h"
if ! grep -q 'susfs_uname\.o' "$SRC/fs/Makefile"; then
    printf 'obj-$(CONFIG_KSU_SUSFS) += susfs_uname.o\n' >> "$SRC/fs/Makefile"
fi
python3 - "$SRC/kernel/sys.c" <<'PYEOF'
import sys

path = sys.argv[1]
s = open(path).read()

inc = "#include <linux/susfs_uname.h>\n"
if inc not in s:
    anchor = "#include <linux/syscalls.h>\n"
    assert anchor in s, "kernel/sys.c: #include <linux/syscalls.h> 没找到"
    s = s.replace(anchor, anchor + inc, 1)

# newuname / uname 两个系统调用都要挂，glibc 的 uname(2) 走的是后者
for fn in ("SYSCALL_DEFINE1(newuname,", "SYSCALL_DEFINE0(uname,"):
    i = s.find(fn)
    if i < 0:
        print("    sys.c: %s 不存在，跳过" % fn)
        continue
    j = s.find("up_read(&uts_sem);", i)
    assert j > 0, "kernel/sys.c: %s 里没找到 up_read(&uts_sem)" % fn
    j += len("up_read(&uts_sem);")
    if "susfs_spoof_uname" in s[j:j + 80]:
        continue
    s = s[:j] + "\n\tsusfs_spoof_uname(&tmp);" + s[j:]

open(path, "w").write(s)
print("    sys.c: newuname/uname 出口已接 susfs_spoof_uname")
PYEOF

echo "==> J 阶段2：/proc/cmdline 与 /proc/version 伪装"
cp "$HERE/patches/susfs_proc.c" "$SRC/fs/susfs_proc.c"
cp "$HERE/patches/susfs_proc.h" "$SRC/include/linux/susfs_proc.h"
if ! grep -q 'susfs_proc\.o' "$SRC/fs/Makefile"; then
    printf 'obj-$(CONFIG_KSU_SUSFS) += susfs_proc.o\n' >> "$SRC/fs/Makefile"
fi
python3 - "$SRC" <<'PYEOF'
import os
import re
import sys

SRC = sys.argv[1]


def inject(rel, fn, call):
    p = os.path.join(SRC, rel)
    s = open(p).read()
    if "susfs_proc.h" not in s:
        i = s.find("#include")
        assert i > 0, rel + ": 没找到 include"
        s = s[:i] + "#include <linux/susfs_proc.h>\n" + s[i:]
    pat = re.compile(r"(static int " + fn + r"\(struct seq_file \*m, void \*v\)\s*\{\n)")
    m = pat.search(s)
    if not m:
        print("    %s: %s 没匹配上，跳过" % (rel, fn))
        return
    s = s[:m.end()] + call + s[m.end():]
    open(p, "w").write(s)
    print("    %s: %s 已注入" % (rel, fn))


inject("fs/proc/cmdline.c", "cmdline_proc_show",
       "\tif (susfs_spoof_cmdline_show(m))\n\t\treturn 0;\n")
inject("fs/proc/version.c", "version_proc_show",
       "\tif (susfs_spoof_version_show(m))\n\t\treturn 0;\n")
# 上游把 cmdline 与 bootconfig 当同一件事处理（GKI 开 CONFIG_BOOT_CONFIG，
# /proc/cmdline 的内容由 bootconfig 生成），这里两处都接
inject("fs/proc/bootconfig.c", "boot_config_proc_show",
       "\tif (susfs_spoof_cmdline_show(m))\n\t\treturn 0;\n")
PYEOF


fi

echo "==> K 阶段3：sus_path（inode 匹配）"
# 头文件两种模式都要（K 阶段会往 stat.c/namei.c 注入 susfs_is_inode_sus_path 的 include）
cp "$HERE/patches/susfs_path.h" "$SRC/include/linux/susfs_path.h"
if ! [ "${SUSFS_UPSTREAM:-0}" = "1" ]; then
cp "$HERE/patches/susfs_path.c" "$SRC/fs/susfs_path.c"
if ! grep -q 'susfs_path\.o' "$SRC/fs/Makefile"; then
    printf 'obj-$(CONFIG_KSU_SUSFS) += susfs_path.o\n' >> "$SRC/fs/Makefile"
fi
fi
python3 - "$SRC" <<'PYEOF'
import os
import re
import sys

SRC = sys.argv[1]


def add_include(path, header):
    s = open(path).read()
    if header not in s:
        i = s.find("#include")
        assert i > 0, path + ": 没找到 include"
        s = s[:i] + "#include <%s>\n" % header + s[i:]
    return s


# 1) fs/stat.c: vfs_getattr 按 inode 判断（覆盖 stat 隐藏路径本身）
p = os.path.join(SRC, "fs/stat.c")
s = add_include(p, "linux/susfs_path.h")
pat = re.compile(r"(int vfs_getattr\(const struct path \*path, struct kstat \*stat,\s*u32 request_mask, unsigned int query_flags\)\s*\{\n)")
m = pat.search(s)
if not m:
    print("    fs/stat.c: vfs_getattr 没匹配上，跳过")
else:
    s = s[:m.end()] + "\tif (susfs_is_hidden_dentry(path->dentry))\n\t\treturn -ENOENT;\n\n" + s[m.end():]
    open(p, "w").write(s)
    print("    fs/stat.c: vfs_getattr 已注入")

# 2) fs/namei.c: link_path_walk 主循环（覆盖 open/exec 子路径）
p = os.path.join(SRC, "fs/namei.c")
s = add_include(p, "linux/susfs_path.h")
anchor = "\t\tidmap = mnt_idmap(nd->path.mnt);\n\t\terr = may_lookup(idmap, nd);\n"
if anchor not in s:
    print("    fs/namei.c: link_path_walk 注入点没匹配上，跳过")
else:
    block = (
        "\t\t{\n"
        "\t\t\tstruct dentry *sus_dentry = nd->path.dentry;\n"
        "\n"
        "\t\t\tif (susfs_is_hidden_dentry(sus_dentry))\n"
        "\t\t\t\treturn -ENOENT;\n"
        "\t\t}\n"
        "\n"
    )
    s = s.replace(anchor, block + anchor, 1)
    print("    fs/namei.c: link_path_walk 已注入")
open(p, "w").write(s)

# 3) fs/readdir.c: 4 个 filldir 变体全部按 inode 过滤（对齐上游 5 处钩子里的
#    readdir 部分；上游的 dir_emit 路径在 6.18 不存在）
p = os.path.join(SRC, "fs/readdir.c")
s = add_include(p, "linux/susfs_path.h")

# (回调结构体, filler 函数, 对应 syscall 标记)
variants = [
    ("readdir_callback", "fillonedir", "SYSCALL_DEFINE3(old_readdir,"),
    ("getdents_callback", "filldir", "SYSCALL_DEFINE3(getdents,"),
    ("getdents_callback64", "filldir64", "SYSCALL_DEFINE3(getdents64,"),
    ("compat_readdir_callback", "compat_fillonedir",
     "COMPAT_SYSCALL_DEFINE3(old_readdir,"),
    ("compat_getdents_callback", "compat_filldir",
     "COMPAT_SYSCALL_DEFINE3(getdents,"),
]

filter_block = (
    "\t/* Plan A: app data 目录的 dirent 按名字过滤（FUSE 的 d_ino/i_ino 不可用） */\n"
    "\tif (buf->vold_dir && susfs_should_hide_vold_name(name, namlen))\n"
    "\t\treturn true;\n"
    "\n"
    "\tif (buf->sb) {\n"
    "\t\tstruct inode *sus_inode = ilookup(buf->sb, ino);\n"
    "\n"
    "\t\tif (sus_inode) {\n"
    "\t\t\tbool sus_hidden = susfs_is_inode_sus_path(sus_inode);\n"
    "\n"
    "\t\t\tiput(sus_inode);\n"
    "\t\t\tif (sus_hidden)\n"
    "\t\t\t\treturn true;\n"
    "\t\t}\n"
    "\t}\n\n"
)

for cb, fn, sysmark in variants:
    st = s.find("struct %s {" % cb)
    if st < 0:
        print("    fs/readdir.c: %s 不存在（内核未开 CONFIG_COMPAT？），跳过 %s"
              % (cb, fn))
        continue

    # 回调结构体加 sb/vold_dir 字段（幂等）
    j = s.find("{", st) + 1
    if "struct super_block *sb;" not in s[j:j + 80]:
        s = s[:j] + "\n\tstruct super_block *sb;\n\tbool vold_dir;" + s[j:]

    # syscall 里填 sb + 判断被遍历的是否 Android/data|media
    k = s.find(sysmark)
    if k < 0:
        print("    fs/readdir.c: %s 没找到，%s 跳过填充" % (sysmark, fn))
    else:
        it = s.find("error = iterate_dir(fd_file(f), &buf.ctx);", k)
        if it < 0:
            print("    fs/readdir.c: %s 的 iterate_dir 没找到" % fn)
        elif "buf.vold_dir = susfs_is_vold_root_dir" not in s[k:it]:
            s = s[:it] + ("buf.sb = fd_file(f)->f_inode->i_sb;\n\t"
                          "buf.vold_dir = susfs_is_vold_root_dir(fd_file(f)->f_path.dentry);\n\t") + s[it:]

    # filler 里按 inode 过滤：插在 container_of 声明之后，保证 buf 已声明
    f = s.find("static bool %s(" % fn)
    if f < 0:
        print("    fs/readdir.c: %s 没找到" % fn)
        continue
    anc = "container_of(ctx, struct %s, ctx);" % cb
    a = s.find(anc, f)
    if a < 0:
        print("    fs/readdir.c: %s 的 buf 声明没匹配上" % fn)
        continue
    a = s.find("\n", a + len(anc)) + 1
    if "ilookup(buf->sb, ino)" in s[a:a + 600]:
        print("    fs/readdir.c: %s 已注入过" % fn)
        continue
    s = s[:a] + filter_block + s[a:]
    print("    fs/readdir.c: %s 已注入" % fn)

open(p, "w").write(s)
PYEOF

if ! [ "${SUSFS_UPSTREAM:-0}" = "1" ]; then
echo "==> L 阶段4：sus_kstat（伪造 stat 字段）"
cp "$HERE/patches/susfs_kstat.c" "$SRC/fs/susfs_kstat.c"
cp "$HERE/patches/susfs_kstat.h" "$SRC/include/linux/susfs_kstat.h"
if ! grep -q 'susfs_kstat\.o' "$SRC/fs/Makefile"; then
    printf 'obj-$(CONFIG_KSU_SUSFS) += susfs_kstat.o\n' >> "$SRC/fs/Makefile"
fi
python3 - "$SRC" <<'PYEOF'
import os
import sys

SRC = sys.argv[1]
p = os.path.join(SRC, "fs/stat.c")
s = open(p).read()

if "susfs_kstat.h" not in s:
    i = s.find("#include")
    s = s[:i] + "#include <linux/susfs_kstat.h>\n" + s[i:]

# 改在 vfs_getattr 的出口：先走完正常的 vfs_getattr_nosec（statx 的
# result_mask / mnt_id / attributes 都由它填），再覆盖 sus_kstat 字段。
# 之前插在函数开头直接 return 0，会让 statx 的 result_mask 保持未初始化值。
anchor = "\treturn vfs_getattr_nosec(path, stat, request_mask, query_flags);\n"
if anchor not in s:
    print("    fs/stat.c: vfs_getattr 出口锚点没匹配上，sus_kstat 跳过")
elif "susfs_kstat_override" in s:
    print("    fs/stat.c: sus_kstat 已注入过")
else:
    block = (
        "\tretval = vfs_getattr_nosec(path, stat, request_mask, query_flags);\n"
        "#ifdef CONFIG_KSU_SUSFS\n"
        "\tif (!retval &&\n"
        "\t    susfs_is_inode_sus_kstat(d_backing_inode(path->dentry)))\n"
        "\t\tsusfs_kstat_override(d_backing_inode(path->dentry), stat);\n"
        "#endif\n"
        "\treturn retval;\n"
    )
    s = s.replace(anchor, block, 1)
    print("    fs/stat.c: sus_kstat 已注入（vfs_getattr 出口，保留 statx 掩码）")
open(p, "w").write(s)
PYEOF

echo "==> L1b 阶段4c：sus_kstat 的 inotify/fanotify fdinfo 伪装（对齐上游）"
python3 - "$SRC" <<'PYEOF'
import os
import sys

SRC = sys.argv[1]
p = os.path.join(SRC, "fs/notify/fdinfo.c")
s = open(p).read()

if "susfs_kstat.h" not in s:
    i = s.find("#include")
    assert i > 0, "fs/notify/fdinfo.c: 没找到 include"
    s = s[:i] + "#include <linux/susfs_kstat.h>\n" + s[i:]
if "#include <linux/cred.h>" not in s:
    i = s.find("#include")
    assert i > 0, "fs/notify/fdinfo.c: 没找到 include"
    s = s[:i] + "#include <linux/cred.h>\n" + s[i:]

inotify_anchor = ("\tinode = igrab(fsnotify_conn_inode(mark->connector));\n"
                  "\tif (inode) {\n")
inotify_block = (
    "#ifdef CONFIG_KSU_SUSFS\n"
    "\t\tif (current_uid().val >= 10000) {\n"
    "\t\t\tu64 sus_ino;\n"
    "\t\t\tu32 sus_dev;\n"
    "\n"
    "\t\t\tif (susfs_kstat_get_spoof(inode, &sus_ino, &sus_dev)) {\n"
    "\t\t\t\tseq_printf(m, \"inotify wd:%x ino:%llx sdev:%x mask:%x ignored_mask:0 \",\n"
    "\t\t\t\t\t   inode_mark->wd, sus_ino, sus_dev,\n"
    "\t\t\t\t\t   inotify_mark_user_mask(mark));\n"
    "\t\t\t\tshow_mark_fhandle(m, inode);\n"
    "\t\t\t\tseq_putc(m, '\\n');\n"
    "\t\t\t\tiput(inode);\n"
    "\t\t\t\treturn;\n"
    "\t\t\t}\n"
    "\t\t}\n"
    "#endif\n"
)
if "susfs_kstat_get_spoof" in s:
    print("    fs/notify/fdinfo.c: 已注入过")
else:
    if inotify_anchor not in s:
        sys.exit("!! fs/notify/fdinfo.c: inotify 锚点没匹配上，终止")
    s = s.replace(inotify_anchor, inotify_anchor + inotify_block, 1)
    print("    fs/notify/fdinfo.c: inotify 已注入")

fanotify_anchor = ("\t\tinode = igrab(fsnotify_conn_inode(mark->connector));\n"
                   "\t\tif (!inode)\n"
                   "\t\t\treturn;\n")
fanotify_block = (
    "#ifdef CONFIG_KSU_SUSFS\n"
    "\t\tif (current_uid().val >= 10000) {\n"
    "\t\t\tu64 sus_ino;\n"
    "\t\t\tu32 sus_dev;\n"
    "\n"
    "\t\t\tif (susfs_kstat_get_spoof(inode, &sus_ino, &sus_dev)) {\n"
    "\t\t\t\tseq_printf(m, \"fanotify ino:%llx sdev:%x mflags:%x mask:%x ignored_mask:%x \",\n"
    "\t\t\t\t\t   sus_ino, sus_dev, mflags, mark->mask,\n"
    "\t\t\t\t\t   mark->ignore_mask);\n"
    "\t\t\t\tshow_mark_fhandle(m, inode);\n"
    "\t\t\t\tseq_putc(m, '\\n');\n"
    "\t\t\t\tiput(inode);\n"
    "\t\t\t\treturn;\n"
    "\t\t\t}\n"
    "\t\t}\n"
    "#endif\n"
)
if "fanotify ino:%llx" in s:
    print("    fs/notify/fdinfo.c: fanotify 已注入过")
else:
    if fanotify_anchor not in s:
        sys.exit("!! fs/notify/fdinfo.c: fanotify 锚点没匹配上，终止")
    s = s.replace(fanotify_anchor, fanotify_anchor + fanotify_block, 1)
    print("    fs/notify/fdinfo.c: fanotify 已注入")

open(p, "w").write(s)
PYEOF

echo "==> L2 阶段4b：do_proc_readlink 伪装（/proc/<pid>/fd 的 readlink，对齐上游）"
python3 - "$SRC" <<'PYEOF'
import os
import sys

SRC = sys.argv[1]
p = os.path.join(SRC, "fs/proc/base.c")
s = open(p).read()

if "susfs_extra.h" not in s:
    i = s.find("#include")
    assert i > 0, "fs/proc/base.c: 没找到 include"
    s = s[:i] + "#include <linux/susfs_extra.h>\n" + s[i:]

i = s.find("static int do_proc_readlink(")
assert i > 0, "fs/proc/base.c: do_proc_readlink 没找到"
anc = "\tif (!tmp)\n\t\treturn -ENOMEM;\n"
j = s.find(anc, i)
assert j > 0, "fs/proc/base.c: do_proc_readlink 的 tmp 分配锚点没找到"

block = (
    "#ifdef CONFIG_KSU_SUSFS_OPEN_REDIRECT\n"
    "\t{\n"
    "\t\tint sus_rl = susfs_open_redirect_readlink(\n"
    "\t\t\td_inode(path->dentry), buffer, buflen);\n"
    "\n"
    "\t\tif (sus_rl >= 0) {\n"
    "\t\t\tkfree(tmp);\n"
    "\t\t\treturn sus_rl;\n"
    "\t\t}\n"
    "\t}\n"
    "#endif\n"
)
if "susfs_open_redirect_readlink" not in s:
    s = s[:j + len(anc)] + block + s[j + len(anc):]
    open(p, "w").write(s)
    print("    fs/proc/base.c: do_proc_readlink 已注入")
else:
    print("    fs/proc/base.c: do_proc_readlink 已注入过")
PYEOF

echo "==> M 阶段5：sus_mount（隐藏挂载点，inode 匹配，改 proc_namespace.c show 函数）"
cp "$HERE/patches/susfs_mount.c" "$SRC/fs/susfs_mount.c"
cp "$HERE/patches/susfs_mount.h" "$SRC/include/linux/susfs_mount.h"
if ! grep -q 'susfs_mount\.o' "$SRC/fs/Makefile"; then
    printf 'obj-$(CONFIG_KSU_SUSFS) += susfs_mount.o\n' >> "$SRC/fs/Makefile"
fi
python3 - "$SRC" <<'PYEOF'
import os
import re
import sys

SRC = sys.argv[1]
p = os.path.join(SRC, "fs/proc_namespace.c")
s = open(p).read()

if "susfs_mount.h" not in s:
    i = s.find("#include")
    assert i > 0, "proc_namespace.c: 没找到 include"
    s = s[:i] + "#include <linux/susfs_mount.h>\n" + s[i:]
if "#include <linux/cred.h>" not in s:
    # current_uid() 需要 cred.h；proc_namespace.c 自身不一定带
    brid_anchor = "#include <linux/sched/task.h>\n"
    assert brid_anchor in s, "proc_namespace.c: 找不到 sched/task.h 锚点"
    s = s.replace(brid_anchor,
                  brid_anchor + "#include <linux/cred.h>\n", 1)

# 在 3 个 show 函数体第一行插判断，命中就整行跳过（return 0）：
#   1) 显式路径列表（/proc/susfs_add_sus_mount）
#   2) 号段式隐藏：KSU 域进程创建的挂载 mnt_id >= 2000000000，
#      对非 KSU 域进程隐藏（对齐上游 DEFAULT_KSU_MNT_ID 方案）
funcs = ["show_vfsmnt", "show_mountinfo", "show_vfsstat"]
for fn in funcs:
    pat = re.compile(r"(static int " + fn + r"\(struct seq_file \*m, struct vfsmount \*mnt\)\s*\{\n)")
    m = pat.search(s)
    if not m:
        sys.exit("!! proc_namespace.c: %s 锚点没匹配上（6.18 源码变了？），终止以免静默漏功能" % fn)
    if "susfs_mount_is_sus_id" in s[m.end():m.end() + 400]:
        print("    proc_namespace.c: %s 已注入过" % fn)
        continue
    block = (
        "\tif (susfs_is_mnt_sus(mnt))\n"
        "\t\treturn 0;\n"
        "\tif (susfs_mount_is_sus_id(real_mount(mnt)->mnt_id) &&\n"
        "\t    susfs_mount_hide_for_non_su() &&\n"
        "\t    current_uid().val >= 10000)\n"
        "\t\treturn 0;\n\n"
    )
    s = s[:m.end()] + block + s[m.end():]
    print("    proc_namespace.c: %s 已注入" % fn)

open(p, "w").write(s)

# ---- fs/namespace.c：KSU 域进程创建的挂载分配号段内 mnt_id ----
p = os.path.join(SRC, "fs/namespace.c")
s = open(p).read()

if "susfs_mount.h" not in s:
    i = s.find("#include")
    assert i > 0, "namespace.c: 没找到 include"
    s = s[:i] + "#include <linux/susfs_mount.h>\n" + s[i:]
if "DEFAULT_KSU_MNT_ID" not in s:
    # 同上：必须放在 types.h 可达的 include 之后
    # 常量与标记位对齐上游 susfs_def.h
    brid_anchor = "#include <linux/sched/task.h>\n"
    assert brid_anchor in s, "namespace.c: 找不到 sched/task.h 锚点"
    s = s.replace(brid_anchor,
                  brid_anchor
                  + "extern bool susfs_is_current_ksu_domain(void);\n"
                  + "#ifndef DEFAULT_KSU_MNT_ID\n"
                  + "#define DEFAULT_KSU_MNT_ID 2000000000\n"
                  + "#endif\n"
                  + "#ifndef DEFAULT_KSU_MNT_GROUP_ID\n"
                  + "#define DEFAULT_KSU_MNT_GROUP_ID 200000\n"
                  + "#endif\n"
                  + "#ifndef VFSMOUNT_MNT_FLAGS_KSU_UNSHARED_MNT\n"
                  + "#define VFSMOUNT_MNT_FLAGS_KSU_UNSHARED_MNT 0x80000000u\n"
                  + "#endif\n"
                  + "#ifndef CL_COPY_MNT_NS\n"
                  + "#define CL_COPY_MNT_NS BIT(25) /* 对齐上游：copy_mnt_ns() 专用标记 */\n"
                  + "#endif\n", 1)

# 1) mnt_alloc_id：号段 id 用独立计数器，**不登记进 mnt_id_xa**
#    上游 6.12 用的是独立 IDA 范围（不动 mnt_id_ida）；6.18 这里同理，不碰 xa。
#    绝不能在 xa_lock 内做 GFP_KERNEL 分配（曾经的做法）——见下方注释。
alloc_anchor = ("static int mnt_alloc_id(struct mount *mnt)\n"
                "{\n"
                "\tint res;\n"
                "\n"
                "\txa_lock(&mnt_id_xa);\n")
if alloc_anchor not in s:
    sys.exit("!! namespace.c: mnt_alloc_id 锚点没匹配上，终止")
if "susfs_mnt_alloc_id_range" not in s:
    alloc_block = (
        "#ifdef CONFIG_KSU_SUSFS\n"
        "/* 号段挂载的 mnt_id 用独立计数器分配，不登记进 mnt_id_xa（对齐上游：\n"
        " * 上游用独立 IDA 范围，完全不碰 mnt_id_ida）。\n"
        " *\n"
        " * 绝不要在这里调用 __xa_alloc(GFP_KERNEL)：copy_mnt_ns() 是持有\n"
        " * namespace_sem 时走到这儿的，而高号段首次分配需要在 index≈2e9 处\n"
        " * 新建 xarray 节点 → 进入内存回收 → 与 unshare 互锁，全系统应用启动\n"
        " * 卡死在 D 状态（build#107/#109 实测现象：copy_mnt_ns 里 wchan 卡住）。\n"
        " * mnt_free_id() 见到 KSU_UNSHARED 标记即跳过回收，配对正确。 */\n"
        "static int susfs_mnt_alloc_id_range(struct mount *mnt)\n"
        "{\n"
        "\tint id = susfs_mount_next_id();\n"
        "\n"
        "\tif (id < 0)\n"
        "\t\treturn id;\n"
        "\tmnt->mnt_id = id;\n"
        "\tmnt->mnt_id_unique = ++mnt_id_ctr;\n"
        "\tmnt->mnt.mnt_flags |= VFSMOUNT_MNT_FLAGS_KSU_UNSHARED_MNT;\n"
        "\treturn 0;\n"
        "}\n"
        "#endif\n"
        "\n"
        "static int mnt_alloc_id(struct mount *mnt)\n"
        "{\n"
        "\tint res;\n"
        "\n"
        "#ifdef CONFIG_KSU_SUSFS\n"
        "\tif (susfs_is_current_ksu_domain())\n"
        "\t\treturn susfs_mnt_alloc_id_range(mnt);\n"
        "#endif\n"
        "\txa_lock(&mnt_id_xa);\n"
    )
    s = s.replace(alloc_anchor, alloc_block, 1)
    print("    namespace.c: mnt_alloc_id 已注入")
else:
    print("    namespace.c: mnt_alloc_id 已注入过")

# 2) mnt_free_id：完全对齐上游
#    只有 unshare 时复用 old->mnt_id 的挂载（打了 KSU_UNSHARED 标记）没登记进
#    xa，才跳过回收；其它号段 id 是 __xa_alloc 正常分配的，照常 xa_erase。
free_anchor = ("static void mnt_free_id(struct mount *mnt)\n"
               "{\n"
               "\txa_erase(&mnt_id_xa, mnt->mnt_id);\n"
               "}\n")
if free_anchor not in s:
    sys.exit("!! namespace.c: mnt_free_id 锚点没匹配上，终止")
if "if (unlikely(mnt->mnt.mnt_flags & VFSMOUNT_MNT_FLAGS_KSU_UNSHARED_MNT))" not in s:
    free_block = (
        "static void mnt_free_id(struct mount *mnt)\n"
        "{\n"
        "#ifdef CONFIG_KSU_SUSFS\n"
        "\tif (unlikely(mnt->mnt.mnt_flags & VFSMOUNT_MNT_FLAGS_KSU_UNSHARED_MNT))\n"
        "\t\treturn;\n"
        "#endif\n"
        "\txa_erase(&mnt_id_xa, mnt->mnt_id);\n"
        "}\n"
    )
    s = s.replace(free_anchor, free_block, 1)
    print("    namespace.c: mnt_free_id 已注入")
else:
    print("    namespace.c: mnt_free_id 已注入过")

# 2b) mnt_alloc_group_id：对齐上游，KSU 域的 peer group id 从号段起分配
group_anchor = "\tint res = ida_alloc_min(&mnt_group_ida, 1, GFP_KERNEL);\n"
if group_anchor not in s:
    sys.exit("!! namespace.c: mnt_alloc_group_id 锚点没匹配上，终止")
if "ida_alloc_min(&mnt_group_ida, DEFAULT_KSU_MNT_GROUP_ID" not in s:
    group_block = (
        "\tint res;\n"
        "\n"
        "#ifdef CONFIG_KSU_SUSFS\n"
        "\tif (susfs_is_current_ksu_domain())\n"
        "\t\tres = ida_alloc_min(&mnt_group_ida, DEFAULT_KSU_MNT_GROUP_ID, GFP_KERNEL);\n"
        "\telse\n"
        "#endif\n"
        "\t\tres = ida_alloc_min(&mnt_group_ida, 1, GFP_KERNEL);\n"
    )
    s = s.replace(group_anchor, group_block, 1)
    print("    namespace.c: mnt_alloc_group_id 已注入")
else:
    print("    namespace.c: mnt_alloc_group_id 已注入过")

# 3) clone_mnt：完全按上游手法
#    - unshare（CL_COPY_MNT_NS）且是 KSU 域：复用 old->mnt_id（对应上游
#      susfs_alloc_unshare_ksu_vfsmnt()），并打 KSU_UNSHARED 标记，
#      mnt_free_id() 见到该标记就不回收（这个 id 没登记进 xa）。
#    - 其它情况克隆号段挂载：新 id 重新分配到号段内（对应上游
#      susfs_alloc_non_unshare_ksu_vfsmnt()）。
#    所有 xa 操作都在 xa_lock 内用 __ 版本，绝不调用会自行加锁的 xa_erase。
clone_head_anchor = ("\tmnt = alloc_vfsmnt(old->mnt_devname);\n"
                     "\tif (!mnt)\n"
                     "\t\treturn ERR_PTR(-ENOMEM);\n")
if clone_head_anchor not in s:
    sys.exit("!! namespace.c: clone_mnt 头部锚点没匹配上，终止")
if "susfs clone mount id" not in s:
    clone_head_block = clone_head_anchor + (
        "#ifdef CONFIG_KSU_SUSFS\n"
        "\t/* susfs clone mount id: 克隆号段挂载时绝不能在 xa_lock 里分配。\n"
        "\t * 先退掉自己在 xa 里的临时 id（只 erase，不分配），再按上游语义：\n"
        "\t *  - CL_COPY_MNT_NS（copy_mnt_ns 建新 namespace）→ 沿用 old->mnt_id；\n"
        "\t *  - 其它（bind mount 等，同一 namespace）→ 取号段新 id，避免同\n"
        "\t *    namespace 内 id 重复。\n"
        "\t * 这些 id 都不在 mnt_id_xa 里，打 KSU_UNSHARED 让 mnt_free_id() 跳过回收。 */\n"
        "\tif (mnt->mnt_id < DEFAULT_KSU_MNT_ID &&\n"
        "\t    old->mnt_id >= DEFAULT_KSU_MNT_ID) {\n"
        "\t\txa_lock(&mnt_id_xa);\n"
        "\t\t__xa_erase(&mnt_id_xa, mnt->mnt_id);\n"
        "\t\txa_unlock(&mnt_id_xa);\n"
        "\t\tif (flag & CL_COPY_MNT_NS) {\n"
        "\t\t\tmnt->mnt_id = old->mnt_id;\n"
        "\t\t} else {\n"
        "\t\t\tint sus_id = susfs_mount_next_id();\n"
        "\n"
        "\t\t\tmnt->mnt_id = sus_id > 0 ? sus_id : old->mnt_id;\n"
        "\t\t}\n"
        "\t\tmnt->mnt.mnt_flags |= VFSMOUNT_MNT_FLAGS_KSU_UNSHARED_MNT;\n"
        "\t}\n"
        "#endif\n"
    )
    s = s.replace(clone_head_anchor, clone_head_block, 1)
    print("    namespace.c: clone_mnt 头部已注入")
else:
    print("    namespace.c: clone_mnt 头部已注入过")

# 3b) 在 mnt_flags 复制之后打 KSU_UNSHARED 标记（对齐上游位置）
clone_flag_anchor = "\t\tmnt->mnt_group_id = 0; /* not a peer of original */\n"
if clone_flag_anchor not in s:
    sys.exit("!! namespace.c: clone_mnt mnt_flags 锚点没匹配上，终止")
if "mnt->mnt.mnt_flags |= VFSMOUNT_MNT_FLAGS_KSU_UNSHARED_MNT;" not in s:
    s = s.replace(clone_flag_anchor,
                  clone_flag_anchor
                  + "#ifdef CONFIG_KSU_SUSFS\n"
                  + "\tif ((flag & CL_COPY_MNT_NS) && susfs_is_current_ksu_domain())\n"
                  + "\t\tmnt->mnt.mnt_flags |= VFSMOUNT_MNT_FLAGS_KSU_UNSHARED_MNT;\n"
                  + "#endif\n", 1)
    print("    namespace.c: clone_mnt 标记已注入")
else:
    print("    namespace.c: clone_mnt 标记已注入过")

# 3c) copy_mnt_ns：给 copy_tree 加上 CL_COPY_MNT_NS 标记（完全照上游）
copy_ns_anchor = "\tcopy_flags = CL_COPY_UNBINDABLE | CL_EXPIRE;\n"
if copy_ns_anchor not in s:
    sys.exit("!! namespace.c: copy_mnt_ns 锚点没匹配上，终止")
if "copy_flags |= CL_COPY_MNT_NS;" not in s:
    s = s.replace(copy_ns_anchor,
                  copy_ns_anchor
                  + "#ifdef CONFIG_KSU_SUSFS\n"
                  + "\tcopy_flags |= CL_COPY_MNT_NS;\n"
                  + "#endif\n", 1)
    print("    namespace.c: copy_mnt_ns 已注入")
else:
    print("    namespace.c: copy_mnt_ns 已注入过")

# 4) lookup_mnt_in_ns：statmount/listmount 按 unique id 反查挂载时，
#    app 视角下号段挂载当作不存在。
lookup_anchor = ("static struct vfsmount *lookup_mnt_in_ns(u64 id, struct mnt_namespace *ns)\n"
                 "{\n"
                 "\tstruct mount *mnt = mnt_find_id_at(ns, id);\n"
                 "\n"
                 "\tif (!mnt || mnt->mnt_id_unique != id)\n"
                 "\t\treturn NULL;\n"
                 "\n"
                 "\treturn &mnt->mnt;\n"
                 "}\n")
if lookup_anchor not in s:
    sys.exit("!! namespace.c: lookup_mnt_in_ns 锚点没匹配上，终止")
if "susfs_mount_is_sus_id(mnt->mnt_id)" not in s:
    lookup_block = ("static struct vfsmount *lookup_mnt_in_ns(u64 id, struct mnt_namespace *ns)\n"
                    "{\n"
                    "\tstruct mount *mnt = mnt_find_id_at(ns, id);\n"
                    "\n"
                    "\tif (!mnt || mnt->mnt_id_unique != id)\n"
                    "\t\treturn NULL;\n"
                    "#ifdef CONFIG_KSU_SUSFS\n"
                    "\tif (susfs_mount_is_sus_id(mnt->mnt_id) &&\n"
                    "\t    current_uid().val >= 10000)\n"
                    "\t\treturn NULL;\n"
                    "#endif\n"
                    "\n"
                    "\treturn &mnt->mnt;\n"
                    "}\n")
    s = s.replace(lookup_anchor, lookup_block, 1)
    print("    namespace.c: lookup_mnt_in_ns 已注入")
else:
    print("    namespace.c: lookup_mnt_in_ns 已注入过")

# 5) do_listmount：遍历时跳过号段挂载（app 视角）
list_anchor = ("\t\tif (r->mnt_id_unique == mnt_parent_id)\n"
               "\t\t\tcontinue;\n")
if list_anchor not in s:
    sys.exit("!! namespace.c: do_listmount 锚点没匹配上，终止")
if "susfs_mount_is_sus_id(r->mnt_id)" not in s:
    list_block = list_anchor + (
        "#ifdef CONFIG_KSU_SUSFS\n"
        "\t\tif (susfs_mount_is_sus_id(r->mnt_id) &&\n"
        "\t\t    current_uid().val >= 10000)\n"
        "\t\t\tcontinue;\n"
        "#endif\n"
    )
    s = s.replace(list_anchor, list_block, 1)
    print("    namespace.c: do_listmount 已注入")
else:
    print("    namespace.c: do_listmount 已注入过")

open(p, "w").write(s)
PYEOF

echo "==> N 阶段6：sus_map（隐藏 /proc/<pid>/maps 映射，改 task_mmu.c show_map_vma/show_smap）"
cp "$HERE/patches/susfs_maps.c" "$SRC/fs/susfs_maps.c"
cp "$HERE/patches/susfs_maps.h" "$SRC/include/linux/susfs_maps.h"
if ! grep -q 'susfs_maps\.o' "$SRC/fs/Makefile"; then
    printf 'obj-$(CONFIG_KSU_SUSFS) += susfs_maps.o\n' >> "$SRC/fs/Makefile"
fi
python3 - "$SRC" <<'PYEOF'
import os
import re
import sys

SRC = sys.argv[1]
p = os.path.join(SRC, "fs/proc/task_mmu.c")
s = open(p).read()

if "susfs_maps.h" not in s:
    i = s.find("#include")
    assert i > 0, "task_mmu.c: 没找到 include"
    s = s[:i] + "#include <linux/susfs_maps.h>\n" + s[i:]

# 1) show_map_vma：在 if (vma->vm_file) 块内、dev = 之前插判断。
#    用 file_inode(vma->vm_file)（底层真实 inode），和加入时 d_backing_inode 一致。
#    6.18 这里原本是 const struct inode *inode = file_user_inode(vma->vm_file);
pat = re.compile(
    r"(\tif \(vma->vm_file\) \{\n"
    r"\t\tconst struct inode \*inode = file_user_inode\(vma->vm_file\);\n)"
)
m = pat.search(s)
if not m:
    sys.exit("!! task_mmu.c: show_map_vma 锚点没匹配上（6.18 源码变了？），终止")
else:
    if "susfs_is_inode_sus_map" not in s[m.end():m.end() + 200]:
        # 用 file_inode 而非 m 里那个 inode（后者是 idmapped 视角，和加入时不一致）
        s = s[:m.end()] + (
            "\t\tif (susfs_is_inode_sus_map(file_inode(vma->vm_file)))\n"
            "\t\t\treturn;\n"
        ) + s[m.end():]
        print("    task_mmu.c: show_map_vma 已注入")
    else:
        print("    task_mmu.c: show_map_vma 已注入过")

# 2) show_smap：函数体开头加判断（/proc/<pid>/smaps 单 vma 详情）
pat2 = re.compile(r"(static int show_smap\(struct seq_file \*m, void \*v\)\s*\{\n)")
m2 = pat2.search(s)
if not m2:
    sys.exit("!! task_mmu.c: show_smap 锚点没匹配上（6.18 源码变了？），终止")
else:
    if "susfs_is_inode_sus_map" not in s[m2.end():m2.end() + 200]:
        s = s[:m2.end()] + (
            "\tstruct vm_area_struct *sus_vma = v;\n"
            "\tif (sus_vma->vm_file &&\n"
            "\t    susfs_is_inode_sus_map(file_inode(sus_vma->vm_file)))\n"
            "\t\treturn 0;\n\n"
        ) + s[m2.end():]
        print("    task_mmu.c: show_smap 已注入")
    else:
        print("    task_mmu.c: show_smap 已注入过")

open(p, "w").write(s)
PYEOF

fi

echo "==> O 阶段7：补齐 namei.c sus_path 钩子（覆盖最后一步 open/exec）"
python3 - "$SRC" <<'PYEOF'
import os
import sys

SRC = sys.argv[1]
p = os.path.join(SRC, "fs/namei.c")
s = open(p).read()

# fs/namei.c 在 6.18 已 include susfs_path.h（K 阶段的 link_path_walk 注入），
# 这里防御性补一次，避免 K 阶段被跳过时找不到声明。
if "susfs_path.h" not in s:
    i = s.find("#include")
    assert i > 0, "namei.c: 没找到 include"
    s = s[:i] + "#include <linux/susfs_path.h>\n" + s[i:]

count = 0

# 1) lookup_fast RCU 分支：__d_lookup_rcu 之后，命中则 dentry=NULL（RCU 不 dput）
anchor1 = "\t\tdentry = __d_lookup_rcu(parent, &nd->last, &nd->next_seq);\n"
block1 = (
    "\t\tif (dentry && !IS_ERR(dentry) && susfs_is_hidden_dentry(dentry))\n"
    "\t\t\tdentry = NULL;  /* RCU: __d_lookup_rcu 未取 dentry 计数，不 dput */\n"
)
if anchor1 in s and "susfs_is_hidden_dentry(dentry))\n\t\t\tdentry = NULL;  /* RCU" not in s:
    s = s.replace(anchor1, anchor1 + block1, 1)
    count += 1
    print("    namei.c: lookup_fast RCU 已注入")
else:
    print("    namei.c: lookup_fast RCU 锚点缺失或已注入")

# 2) lookup_fast 非 RCU 分支：__d_lookup 之后，命中则 dput + return NULL
anchor2 = "\t\tdentry = __d_lookup(parent, &nd->last);\n"
block2 = (
    "\t\tif (dentry && !IS_ERR(dentry) && susfs_is_hidden_dentry(dentry)) {\n"
    "\t\t\tdput(dentry);\n"
    "\t\t\tdentry = NULL;\n"
    "\t\t}\n"
)
if anchor2 in s and block2 not in s:
    s = s.replace(anchor2, anchor2 + block2, 1)
    count += 1
    print("    namei.c: lookup_fast 非 RCU 已注入")
else:
    print("    namei.c: lookup_fast 非 RCU 锚点缺失或已注入")

# 3) __lookup_slow：函数「末尾」那个 return dentry 之前插判断。
#    注意该函数里有两个 `return dentry;`：第一个紧跟 `if (IS_ERR(dentry))`，
#    不能用 find()（会插进错误分支、破坏控制流）。用下一个函数 lookup_slow 作为
#    结束边界，在 [i, k] 区间 rfind 最后一个 return dentry。
i = s.find("static struct dentry *__lookup_slow(const struct qstr *name,")
if i < 0:
    print("    namei.c: __lookup_slow 没找到")
else:
    k = s.find("static struct dentry *lookup_slow(", i)
    assert k > i, "namei.c: 找不到 __lookup_slow 的结束边界 lookup_slow"
    j = s.rfind("\treturn dentry;\n", i, k)
    if j > i:
        block3 = (
            "\tif (dentry && !IS_ERR(dentry) && susfs_is_hidden_dentry(dentry)) {\n"
            "\t\tif (d_in_lookup(dentry))\n"
            "\t\t\td_lookup_done(dentry);\n"
            "\t\tdput(dentry);\n"
            "\t\treturn ERR_PTR(-ENOENT);\n"
            "\t}\n"
        )
        if block3 not in s[max(i, j - 300):j]:
            s = s[:j] + block3 + s[j:]
            count += 1
            print("    namei.c: __lookup_slow 已注入（末尾 return）")
        else:
            print("    namei.c: __lookup_slow 已注入过")
    else:
        print("    namei.c: __lookup_slow 末尾 return 锚点没匹配上")

# 3.5) lookup_dcache：d_lookup 命中但属于 sus_path -> 当作 dcache 未命中，
#      让后续真实 lookup 走 __lookup_slow / lookup_open 的隐藏分支
i = s.find("static struct dentry *lookup_dcache(")
if i < 0:
    print("    namei.c: lookup_dcache 没找到")
else:
    k = s.find("struct dentry *lookup_one_qstr_excl(", i)
    assert k > i, "namei.c: 找不到 lookup_dcache 的结束边界"
    anc = "\tstruct dentry *dentry = d_lookup(dir, name);\n"
    j = s.find(anc, i, k)
    block35 = (
        "\tif (dentry && !IS_ERR(dentry) && susfs_is_hidden_dentry(dentry)) {\n"
        "\t\tdput(dentry);\n"
        "\t\treturn NULL;\n"
        "\t}\n"
    )
    if j > 0 and block35 not in s[i:k]:
        s = s[:j + len(anc)] + block35 + s[j + len(anc):]
        count += 1
        print("    namei.c: lookup_dcache 已注入")
    else:
        print("    namei.c: lookup_dcache 锚点缺失或已注入")

# 3.6) lookup_one_qstr_excl：末尾 return 前隐藏（覆盖 *at / handle 类路径）
i = s.find("struct dentry *lookup_one_qstr_excl(")
if i < 0:
    print("    namei.c: lookup_one_qstr_excl 没找到")
else:
    k = s.find("EXPORT_SYMBOL(lookup_one_qstr_excl);", i)
    assert k > i, "namei.c: 找不到 lookup_one_qstr_excl 的结束边界"
    j = s.rfind("\treturn dentry;\n", i, k)
    block36 = (
        "\tif (d_is_positive(dentry) && susfs_is_hidden_dentry(dentry)) {\n"
        "\t\tdput(dentry);\n"
        "\t\treturn ERR_PTR(-ENOENT);\n"
        "\t}\n"
    )
    if j > i and block36 not in s[i:k]:
        s = s[:j] + block36 + s[j:]
        count += 1
        print("    namei.c: lookup_one_qstr_excl 已注入")
    else:
        print("    namei.c: lookup_one_qstr_excl 锚点缺失或已注入")

# 4) lookup_open：d_lookup(dir, &nd->last) 之后，命中则 dput + ENOENT
anchor4 = "\tdentry = d_lookup(dir, &nd->last);\n"
block4 = (
    "\tif (dentry && !IS_ERR(dentry) && susfs_is_hidden_dentry(dentry)) {\n"
    "\t\tdput(dentry);\n"
    "\t\treturn ERR_PTR(-ENOENT);\n"
    "\t}\n"
)
if anchor4 in s and block4 not in s:
    s = s.replace(anchor4, anchor4 + block4, 1)
    count += 1
    print("    namei.c: lookup_open 已注入")
else:
    print("    namei.c: lookup_open 锚点缺失或已注入")

open(p, "w").write(s)
print("    namei.c: 本次新注入 %d 处" % count)
# 严格校验：4 个注入块必须全部存在于最终文件（覆盖幂等重放场景）。
# 任一缺失说明锚点对不上，明确失败，绝不静默交付缺功能的包。
markers = {
    "lookup_fast RCU":     "dentry = NULL;  /* RCU: __d_lookup_rcu",
    "lookup_fast 非RCU":   "\t\t\tdput(dentry);\n\t\t\tdentry = NULL;\n\t\t}\n",
    "__lookup_slow":       "susfs_is_hidden_dentry(dentry)) {\n\t\tif (d_in_lookup(dentry))",
    "lookup_open":         "\t\tdput(dentry);\n\t\treturn ERR_PTR(-ENOENT);\n\t}\n",
    "lookup_dcache":       "\t\tdput(dentry);\n\t\treturn NULL;\n\t}\n",
    "lookup_one_qstr_excl": "d_is_positive(dentry) && susfs_is_hidden_dentry(dentry)",
}
missing = [name for name, mk in markers.items() if mk not in s]
if missing:
    sys.exit("!! namei.c 注入块缺失: %s（锚点对不上），终止" % ", ".join(missing))
print("    namei.c: %d/%d 注入块校验通过" % (len(markers), len(markers)))
PYEOF

echo "==> P 阶段8：SUSFS reboot-magic 查询 ABI（让管理器/ksu_susfs 识别版本）"
if ! [ "${SUSFS_UPSTREAM:-0}" = "1" ]; then
cp "$HERE/patches/susfs_reboot.c" "$SRC/fs/susfs_reboot.c"
cp "$HERE/patches/susfs_reboot.h" "$SRC/include/linux/susfs_reboot.h"
fi
cp "$HERE/patches/susfs_abi.h" "$SRC/include/linux/susfs_abi.h"
if ! [ "${SUSFS_UPSTREAM:-0}" = "1" ]; then
if ! grep -q 'susfs_reboot\.o' "$SRC/fs/Makefile"; then
    printf 'obj-$(CONFIG_KSU_SUSFS) += susfs_reboot.o\n' >> "$SRC/fs/Makefile"
fi
fi
python3 - "$SRC" <<'PYEOF'
import os
import sys

SRC = sys.argv[1]
p = os.path.join(SRC, "kernel/reboot.c")
s = open(p).read()

# 1) extern 声明：插在内核已有 "DEFINE_MUTEX(system_transition_mutex);" 之后（6.12/6.18 都有）
anchor = "DEFINE_MUTEX(system_transition_mutex);"
decl = ("\n#ifdef CONFIG_KSU_SUSFS\n"
        "extern int susfs_reboot_handler(int magic1, int magic2, unsigned int cmd,\n"
        "\t\t\t\tvoid __user **arg);\n"
        "#endif\n")
if "susfs_reboot_handler" not in s:
    if anchor not in s:
        sys.exit("!! reboot.c: 找不到 DEFINE_MUTEX(system_transition_mutex)，终止")
    s = s.replace(anchor, anchor + decl, 1)
    print("    reboot.c: extern 声明已注入")
else:
    print("    reboot.c: extern 声明已存在")

# 2) handler 调用：定位 SYSCALL_DEFINE4(reboot 起点，在其函数体内找 'int ret = 0;'
#    插在该行之后。用函数边界 + 严格断言，避免锚点漂移导致静默漏功能。
i = s.find("SYSCALL_DEFINE4(reboot")
if i < 0:
    sys.exit("!! reboot.c: 找不到 SYSCALL_DEFINE4(reboot，终止")
# 函数体起点：从 i 往后找第一个 '{'
b = s.find("{", i)
if b < 0:
    sys.exit("!! reboot.c: 找不到 reboot 函数体起始 '{'，终止")
# 在合理窗口内找 'int ret = 0;'（上游 hunk 锚点）
j = s.find("int ret = 0;", b, b + 400)
if j < 0:
    sys.exit("!! reboot.c: reboot 函数体内找不到 'int ret = 0;'，终止")

call_block = (
    "\n#ifdef CONFIG_KSU_SUSFS\n"
    "\t{\n"
    "\t\tint susfs_ret = susfs_reboot_handler(magic1, magic2, cmd, &arg);\n"
    "\t\tif (!susfs_ret)\n"
    "\t\t\treturn 0;   /* SUSFS query handled */\n"
    "\t}\n"
    "#endif\n"
)
if "susfs_reboot_handler(magic1" in s[j - 200:j + 200] or \
   "susfs_reboot_handler(magic1" in s[j:j + 400]:
    print("    reboot.c: handler 调用已存在")
else:
    # 插在 'int ret = 0;' 这一整行之后
    eol = s.find("\n", j)
    s = s[:eol + 1] + call_block + s[eol + 1:]
    print("    reboot.c: handler 调用已注入（SYSCALL_DEFINE4 reboot）")

open(p, "w").write(s)

# 严格校验：最终文件里两处标记都必须存在
check = open(p).read()
if "extern int susfs_reboot_handler" not in check or \
   "susfs_reboot_handler(magic1, magic2, cmd, &arg)" not in check:
    sys.exit("!! reboot.c: P 阶段注入块校验失败，终止")
print("    reboot.c: P 阶段 2/2 注入块校验通过")
PYEOF

if ! [ "${SUSFS_UPSTREAM:-0}" = "1" ]; then
echo "==> R 阶段：SUSFS extra features（ENABLE_LOG / UID_FILTER / OPEN_REDIRECT）"
cp "$HERE/patches/susfs_extra.c" "$SRC/fs/susfs_extra.c"
cp "$HERE/patches/susfs_extra.h" "$SRC/include/linux/susfs_extra.h"
python3 "$HERE/ci/integrate_extra.py" "$SRC" "$HERE/patches"

echo "==> Q 阶段：SUSFS 符号隐藏（kernel/kallsyms.c s_show，编译期，对齐上游 6.12）"
python3 - "$SRC" <<'PYEOF'
import os, sys
SRC = sys.argv[1]
p = os.path.join(SRC, "kernel/kallsyms.c")
s = open(p).read()

MARK = "SUSFS_HIDE_SYMBOLS"
if MARK in s:
    print("    kallsyms.c: 符号隐藏已注入，跳过")
    sys.exit(0)

# 1) 在 #include "kallsyms_internal.h" 之前插入 helper（仅当开关打开）
inc_anchor = '#include "kallsyms_internal.h"'
if inc_anchor not in s:
    sys.exit("!! kallsyms.c: 找不到 kallsyms_internal.h include，终止")
helper = (
    "#ifdef CONFIG_KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS\n"
    "/* SUSFS_HIDE_SYMBOLS: compiled-in prefix filter (zero kprobe), copied\n"
    " * from upstream susfs4ksu 50_add_susfs_in_gki-android16-6.12.patch. */\n"
    "static inline bool susfs_hide_sym_starts_with(const char *str, const char *pfx)\n"
    "{\n"
    "\twhile (*pfx) { if (*str++ != *pfx++) return false; }\n"
    "\treturn true;\n"
    "}\n"
    "#endif\n\n"
)
s = s.replace(inc_anchor, helper + inc_anchor, 1)

# 2) patch s_show 的 else 分支：把裸 seq_printf 换成条件过滤块。
#    锚点用 6.12/6.18 一致的原文（value/iter->type/iter->name）。
orig = (
    "\t} else\n"
    "\t\tseq_printf(m, \"%px %c %s\\n\", value,\n"
    "\t\t\t   iter->type, iter->name);\n"
    "\treturn 0;\n"
)
if orig not in s:
    sys.exit("!! kallsyms.c: s_show else 锚点未命中，终止（拒绝静默漏功能）")
repl = (
    "\t} else\n"
    "#ifdef CONFIG_KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS\n"
    "\t{\n"
    "\t\tconst char *n = iter->name;\n"
    "\t\tif (susfs_hide_sym_starts_with(n, \"ksu_\") ||\n"
    "\t\t    susfs_hide_sym_starts_with(n, \"__ksu_\") ||\n"
    "\t\t    susfs_hide_sym_starts_with(n, \"susfs_\") ||\n"
    "\t\t    susfs_hide_sym_starts_with(n, \"ksud\") ||\n"
    "\t\t    susfs_hide_sym_starts_with(n, \"is_ksu_\") ||\n"
    "\t\t    susfs_hide_sym_starts_with(n, \"is_manager_\") ||\n"
    "\t\t    susfs_hide_sym_starts_with(n, \"escape_to_\") ||\n"
    "\t\t    susfs_hide_sym_starts_with(n, \"setup_selinux\") ||\n"
    "\t\t    susfs_hide_sym_starts_with(n, \"track_throne\") ||\n"
    "\t\t    susfs_hide_sym_starts_with(n, \"on_post_fs_data\") ||\n"
    "\t\t    susfs_hide_sym_starts_with(n, \"try_umount\") ||\n"
    "\t\t    susfs_hide_sym_starts_with(n, \"kernelsu\") ||\n"
    "\t\t    susfs_hide_sym_starts_with(n, \"__initcall__kmod_kernelsu\") ||\n"
    "\t\t    susfs_hide_sym_starts_with(n, \"apply_kernelsu\") ||\n"
    "\t\t    susfs_hide_sym_starts_with(n, \"handle_sepolicy\") ||\n"
    "\t\t    susfs_hide_sym_starts_with(n, \"getenforce\") ||\n"
    "\t\t    susfs_hide_sym_starts_with(n, \"setenforce\") ||\n"
    "\t\t    susfs_hide_sym_starts_with(n, \"is_zygote\"))\n"
    "\t\t\treturn 0;\n"
    "\t\tseq_printf(m, \"%px %c %s\\n\", value,\n"
    "\t\t\t   iter->type, iter->name);\n"
    "\t}\n"
    "#else\n"
    "\t\tseq_printf(m, \"%px %c %s\\n\", value,\n"
    "\t\t\t   iter->type, iter->name);\n"
    "#endif\n"
    "\treturn 0;\n"
)
s = s.replace(orig, repl, 1)
open(p, "w").write(s)

check = open(p).read()
if "susfs_hide_sym_starts_with" not in check or \
   'susfs_hide_sym_starts_with(n, "is_zygote")' not in check:
    sys.exit("!! kallsyms.c: Q 阶段注入块校验失败，终止")
print("    kallsyms.c: 符号隐藏 18 前缀注入完成（编译期 #ifdef）")
PYEOF

fi

# built-in nomount（ci 分支实验：两个变体都编入，CONFIG_NOMOUNT=y）
bash "$HERE/ci/integrate_nomount.sh" "$SRC"

echo "==> H 集成完成"
echo "    KSU 分支配置文件: $(ls "$SRC/drivers/kernelsu"/Kbuild "$SRC/drivers/kernelsu"/Makefile 2>/dev/null | tr '\n' ' ')"
echo "    SELinux 补丁命中: $(grep -c 'CONFIG_KSU_SUSFS' "$SRC/security/selinux/status.c" 2>/dev/null || echo 0) 处 status.c"