#!/usr/bin/env bash
# FinaSU 原生内核集成（finasu-native 分支专用）
#
# 与 integrate.sh 的 SukiSU-Nova 路径互斥：integrate.sh 在 KSU_VARIANT=finasu 时
# 直接 exec 本脚本。参考 LingLuo17/AnyKernel3 的 6.18 FinaSU 构建方式：
#   - 内核侧就是 LyraVoid/FinaSU 本体（不是改 SukiSU）
#   - 树内软链到 drivers/kernelsu，版本号 = 30000 + git 提交数（与管理器 versionCode 同源）
#   - 管理器识别用 FinaSU 自带的第二信任槽（证书由 build.sh 以 make 变量传入）
#   - SUSFS 内核侧仍用我们已验证的 6.18 移植（含属主豁免）
set -euo pipefail

SRC="$(cd "${SRC:-kernel}" && pwd)"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

FINASU_REPO="${FINASU_REPO:-https://github.com/LyraVoid/FinaSU.git}"
FINASU_COMMIT="${FINASU_COMMIT:-}"

echo "==> [finasu] 拉取 FinaSU 内核源码"
if [ -d "$SRC/KernelSU/.git" ]; then
    echo "    KernelSU 已存在，复用"
else
    git clone --filter=blob:none "$FINASU_REPO" "$SRC/KernelSU"
fi
cd "$SRC/KernelSU"
if [ -n "$FINASU_COMMIT" ]; then
    if ! git cat-file -e "$FINASU_COMMIT^{commit}" 2>/dev/null; then
        git fetch origin "$FINASU_COMMIT"
    fi
    git checkout --detach "$FINASU_COMMIT"
fi
KSU_SHA=$(git rev-parse --short=8 HEAD)
KSU_COUNT=$(git rev-list --count HEAD)
KSU_VERSION=$((30000 + KSU_COUNT))
echo "    FinaSU ${KSU_SHA} commit_count=${KSU_COUNT} kernel_ksu_version=${KSU_VERSION}"
cd "$SRC"

echo "==> [finasu] 树内集成到 drivers/kernelsu"
DRIVER_DIR="$SRC/drivers"
ln -sfn "$(realpath --relative-to="$DRIVER_DIR" "$SRC/KernelSU/kernel")" "$DRIVER_DIR/kernelsu"
grep -q 'kernelsu/' "$DRIVER_DIR/Makefile" || echo 'obj-$(CONFIG_KSU) += kernelsu/' >> "$DRIVER_DIR/Makefile"
grep -q 'source "drivers/kernelsu/Kconfig"' "$DRIVER_DIR/Kconfig" || sed -i '/endmenu/i source "drivers/kernelsu/Kconfig"' "$DRIVER_DIR/Kconfig"

echo "==> [finasu] 版本品牌串固定为 @shushu"
python3 - "$SRC/KernelSU/kernel/Kbuild" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = "@$(KSU_VERSION_BRANCH)"
if old in s:
    open(p, "w").write(s.replace(old, "@shushu", 1))
    print("    KSU_VERSION_FULL 中的分支段已固定为 @shushu")
else:
    print("    !! 未找到 @$(KSU_VERSION_BRANCH)，跳过（仅影响版本显示）")
PY

echo "==> [finasu] 应用 SUSFS SELinux 补丁"
patch -p1 -d "$SRC" --forward < "$HERE/patches/susfs-selinux.patch"

echo "==> [finasu] 跳过 bridge（FinaSU selinux.c 已提供 SID 与 ksu_domain 判定）"
# SukiSU 模式下 bridge 负责补 susfs_ksu_sid/susfs_priv_app_sid/
# susfs_is_current_ksu_domain；FinaSU 的 selinux/selinux.c 已经原生提供，
# 再编 bridge 会 duplicate symbol。

echo "==> [finasu] 应用 SUSFS v2.4.0 内核侧移植"
KSU_VARIANT=finasu bash "$HERE/ci/susfs_upstream.sh" "$SRC" "$HERE"

echo "==> [finasu] G7 sockcreate 上下文校验（隐藏 KSU/LSPosed 注入类型）"
# 检测软件把 ksu / ksu_file / lsposed_file 写进 /proc/self/attr/sockcreate，
# 原版 selinux_setprocattr 用实时策略校验会接受这些注入类型，socket 创建成功
# 即可确认 live policy 被改（Socket 上下文有效性侧信道）。这里对 app-uid 的
# sockcreate 先用 backup_sepolicy 校验：原厂策略里没有的类型直接返回原生同款错误。
SH="$SRC/drivers/kernelsu/feature/selinux_hide.c"
HK="$SRC/security/selinux/hooks.c"
python3 - "$SH" "$HK" <<'PYEOF'
import re, sys
sh, hk = sys.argv[1], sys.argv[2]

s = open(sh).read()
if "int ksu_backup_context_check(" not in s:
    s = s.rstrip() + r"""

/* ---- sockcreate 备份策略校验（CONFIG_KSU_SUSFS=y, G7）----------------------
 * 检测软件把 ksu/ksu_file/lsposed_file 写进 /proc/self/attr/sockcreate，
 * 原版 selinux_setprocattr 用实时策略校验会接受这些注入类型，socket 创建
 * 成功即暴露 root 框架。这里用备份（原厂）策略校验：备份里没有的类型返回
 * 原生同款错误；原厂合法上下文仍然放行。
 * ------------------------------------------------------------------------ */
int ksu_backup_context_check(const char *scontext, u32 scontext_len)
{
    u32 sid;

    if (!scontext || !scontext_len)
        return 0;
    if (!scontext[0] || scontext[0] == '\n')
        return 0;
    if (scontext[scontext_len - 1] == '\n')
        scontext_len--;
    if (!scontext_len)
        return 0;
    if (!backup_sepolicy)
        return 0;

    return security_context_to_sid_with_policy(backup_sepolicy, scontext, scontext_len,
                                               &sid, SECSID_NULL, GFP_KERNEL, NULL, NULL);
}
"""
    open(sh, "w").write(s)
    print("    selinux_hide.c: 导出 ksu_backup_context_check")

t = open(hk).read()
if "ksu_backup_context_check(value, size)" not in t:
    anchor = "static int handle_selinux_setprocattr(const char *name, void *value, size_t size)"
    assert t.count(anchor) == 1, "handle_selinux_setprocattr 定义没匹配上"
    if "extern int ksu_backup_context_check(" not in t:
        t = t.replace(anchor,
                      "extern int ksu_backup_context_check(const char *scontext, u32 scontext_len);\n\n" + anchor, 1)

    pat = re.compile(r"static int handle_selinux_setprocattr\(const char \*name, void \*value, size_t size\)\n\{.*?\n\}\n", re.S)
    ms = pat.findall(t)
    assert len(ms) == 1, "handle_selinux_setprocattr 匹配数量异常"
    m = re.search(r"return (\w+)\(name, value, size\);", ms[0])
    assert m, "handle 里找不到 current 的转发函数"
    call = m.group(1)
    if "#include <linux/delay.h>" not in t:
        t = t.replace(anchor, "#include <linux/delay.h>\n\n" + anchor, 1)

    new_body = """static int handle_selinux_setprocattr(const char *name, void *value, size_t size)
{
    if (likely(current_uid().val >= 10000 && ksu_selinux_hide_running)) {
        int rc;

        if (name && value && size && ((char *)value)[0] == '\\n') {
            udelay(2);
            return selinux_setprocattr(name, value, size);
        }
        if (name && !strcmp(name, "current"))
            return %s(name, value, size);
        if (name && value && size) {
            rc = ksu_backup_context_check(value, size);
            if (rc)
                return rc;
        }
    }
    return selinux_setprocattr(name, value, size);
}
""" % call
    t = pat.sub(lambda m: new_body, t, count=1)
open(hk, "w").write(t)
print("    hooks.c: handle_selinux_setprocattr 全属性备份策略校验 (%s)" % call)
PYEOF

echo "==> [finasu] mount_view_filter 改走 SUSFS 号段挂载隐藏"
# 本机型 EL2 保护禁止 fixmap 改 rodata，FinaSU 的 ksu_patch_text 改
# proc_mounts_operations.open 会返回 -EFAULT（dmesg 实测 -14），
# 「隐藏挂载记录」因此永远启用失败。改成复用 SUSFS 的
# susfs_is_hide_sus_mnts_for_non_su_procs_enabled：
# 对非 su 进程隐藏 mnt_id >= DEFAULT_KSU_MNT_ID 的 root/模块挂载。
python3 - "$SRC/drivers/kernelsu/feature/mount_view_filter.c" <<'PYMVF'
import sys
p = sys.argv[1]
s = open(p).read()
GUARD = "#if defined(CONFIG_KSU_SUSFS) && defined(CONFIG_KSU_SUSFS_SUS_MOUNT)"
if "susfs_is_hide_sus_mnts_for_non_su_procs_enabled" not in s:
    inc = '#include "mount_view_filter.h"\n'
    assert s.count(inc) == 1, "mvf: include 锚点"
    s = s.replace(
        inc,
        inc
        + "\n" + GUARD + "\n"
        + "#include <linux/jump_label.h>\n"
        + "/* SUSFS 的号段挂载隐藏开关，定义在 fs/susfs.c */\n"
        + "extern struct static_key_false susfs_is_hide_sus_mnts_for_non_su_procs_enabled;\n"
        + "#endif\n",
        1,
    )

    old_get = (
        "static int ksu_mvf_feature_get(u64 *value)\n"
        "{\n"
        "    *value = READ_ONCE(ksu_mvf_enabled) ? 1 : 0;\n"
        "    return 0;\n"
        "}"
    )
    assert s.count(old_get) == 1, "mvf: get 锚点"
    new_get = (
        "static int ksu_mvf_feature_get(u64 *value)\n"
        "{\n"
        + GUARD + "\n"
        "    *value = static_branch_unlikely(&susfs_is_hide_sus_mnts_for_non_su_procs_enabled) ? 1 : 0;\n"
        "    return 0;\n"
        "#else\n"
        "    *value = READ_ONCE(ksu_mvf_enabled) ? 1 : 0;\n"
        "    return 0;\n"
        "#endif\n"
        "}"
    )
    s = s.replace(old_get, new_get, 1)

    old_set = (
        "static int ksu_mvf_feature_set(u64 value)\n"
        "{\n"
        "    bool enable = value != 0;\n"
        "    int ret = 0;\n"
        "\n"
        "    mutex_lock(&ksu_mvf_mutex);\n"
        "    if (enable) {\n"
        "        if (!smp_load_acquire(&ksu_mvf_enabled)) {\n"
        "            ret = ksu_mvf_resolve_symbols();\n"
        "            if (!ret)\n"
        "                ret = ksu_mvf_install_hooks();\n"
        "            if (!ret)\n"
        "                smp_store_release(&ksu_mvf_enabled, true);\n"
        "            else {\n"
        "                ksu_mvf_restore_hooks();\n"
        "                synchronize_rcu();\n"
        "            }\n"
        "        }\n"
        "    } else if (smp_load_acquire(&ksu_mvf_enabled)) {\n"
        "        smp_store_release(&ksu_mvf_enabled, false);\n"
        "        ret = ksu_mvf_restore_hooks();\n"
        "        synchronize_rcu();\n"
        "    }\n"
        "    mutex_unlock(&ksu_mvf_mutex);\n"
        "    return ret;\n"
        "}"
    )
    assert s.count(old_set) == 1, "mvf: set 锚点"
    new_set = (
        "static int ksu_mvf_feature_set(u64 value)\n"
        "{\n"
        + GUARD + "\n"
        "    if (value)\n"
        "        static_branch_enable(&susfs_is_hide_sus_mnts_for_non_su_procs_enabled);\n"
        "    else\n"
        "        static_branch_disable(&susfs_is_hide_sus_mnts_for_non_su_procs_enabled);\n"
        "    return 0;\n"
        "#else\n"
        "    bool enable = value != 0;\n"
        "    int ret = 0;\n"
        "\n"
        "    mutex_lock(&ksu_mvf_mutex);\n"
        "    if (enable) {\n"
        "        if (!smp_load_acquire(&ksu_mvf_enabled)) {\n"
        "            ret = ksu_mvf_resolve_symbols();\n"
        "            if (!ret)\n"
        "                ret = ksu_mvf_install_hooks();\n"
        "            if (!ret)\n"
        "                smp_store_release(&ksu_mvf_enabled, true);\n"
        "            else {\n"
        "                ksu_mvf_restore_hooks();\n"
        "                synchronize_rcu();\n"
        "            }\n"
        "        }\n"
        "    } else if (smp_load_acquire(&ksu_mvf_enabled)) {\n"
        "        smp_store_release(&ksu_mvf_enabled, false);\n"
        "        ret = ksu_mvf_restore_hooks();\n"
        "        synchronize_rcu();\n"
        "    }\n"
        "    mutex_unlock(&ksu_mvf_mutex);\n"
        "    return ret;\n"
        "#endif\n"
        "}"
    )
    s = s.replace(old_set, new_set, 1)
    open(p, "w").write(s)
    print("    mount_view_filter 已切换为 SUSFS 号段隐藏")
PYMVF

# built-in nomount（ci 分支实验：两个变体都编入，CONFIG_NOMOUNT=y）
bash "$HERE/ci/integrate_nomount.sh" "$SRC"

echo "==> [finasu] 校验关键内容"
grep -q 'susfs_owner_record' "$SRC/fs/susfs.c" || {
    echo "!! fs/susfs.c 缺少属主豁免实现（patches/upstream/fs/susfs.c 被改动？）"
    exit 1
}
grep -q '^config KSU_SUSFS$' "$SRC/drivers/kernelsu/Kconfig"

echo "==> [finasu] 完成：kernel_ksu_version=${KSU_VERSION} (${KSU_SHA})"
