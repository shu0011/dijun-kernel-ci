#!/usr/bin/env bash
# 玄戒（XRING O1）EL2：编译期 SELinux 隐藏 v2（替换旧的 G2-G8）
#
# 旧方案的三个死穴：
#   1) 判定全部挂在 manager 阶段才置位的 ksu_selinux_hide_running /
#      backup_sepolicy 上，检测软件跑在它们之前 → 包装函数全是空转。
#      这是"刷了新包还是一模一样的报错"的直接原因。
#   2) G4 只覆盖 /context 与 /access，create/relabel/user/member/
#      validatetrans 以及 attr/exec 仍然是 live policy 解析。
#   3) 命中后直接提前返回，没有走完原生事务 → 同 fd 复用探针可识别。
#
# v2 的做法（对齐 SukiSU builtin 分支 kernel/feature/selinux_hide.c 的
# poison 语义）：在内核源码的写入口就地"毒化"注入类型的 type 名，让原生
# 解析自己按"未知类型"失败：
#   - security/selinux/selinuxfs.c  selinux_transaction_write 的事务缓冲
#     （一次覆盖 context/access/create/relabel/user/member 六个节点，
#       simple_transaction_* 状态与原生错误分支完全一致）
#   - security/selinux/selinuxfs.c  sel_write_validatetrans 的 req
#   - security/selinux/hooks.c      handle_selinux_setprocattr 的 value
#     （exec/fscreate/keycreate/sockcreate/current 全部属性）
#   - security/selinux/hooks.c      selinux_inode_setxattr 的 value
#     （DUCK 的 NETLINK socket relabel oracle：给 sockfs NETLINK inode
#      setxattr security.selinux 探 KSU type 是否存在；v2 首版漏了这条，
#      build 228 报告里 "Netlink socket context recognition: recognized"
#      就是它。对齐上游 my_inode_setxattr 的"KSU type 对 app 不存在"语义）
# 另外：
#   - /status 的 fake 页改成按需初始化，不再看 static key 或 running
#   - SUSFS 的 handle_* 去掉 running 闸门，app-uid 一律走受控解析
#
# 全程零运行期改写：不 patch_text、不写只读数据、不挂 kprobe。
set -euo pipefail

SRC="$(cd "${1:-${SRC:-kernel}}" && pwd)"
HERE="$(cd "${2:-$(dirname "${BASH_SOURCE[0]}")/..}" && pwd)"

echo "==> [selinux-hide-v2] 安装 security/selinux/ksu_hide.{c,h}"
cp "$HERE/patches/ksu_hide.c" "$SRC/security/selinux/ksu_hide.c"
cp "$HERE/patches/ksu_hide.h" "$SRC/security/selinux/ksu_hide.h"
grep -q 'ksu_hide\.o' "$SRC/security/selinux/Makefile" || \
    printf '\nselinux-$(CONFIG_KSU_SUSFS) += ksu_hide.o\n' >> "$SRC/security/selinux/Makefile"

if [ "${KSU_VARIANT:-sukisu}" != "finasu" ]; then
echo "==> [selinux-hide-v2] SukiSU：不再在运行期改 write_op[]"
# EL2 下 ksu_patch_text 改 rodata 一律 -EFAULT；官方 enable() 继续跑的话，
# 轻则隐藏静默失效，重则把 const 表的相邻字段写坏。这里保留 backup 与
# fake status，直接返回成功（running 置位后 SUSFS 的 avd spoof 才会生效）。
python3 - "$SRC/drivers/kernelsu/feature/selinux_hide.c" <<'PYEOF'
import sys

p = sys.argv[1]
s = open(p).read()

needle = """    if (!backup_sepolicy) {
        pr_err("no backup sepolicy available, please save feature and reboot to retry!\\n");
        return -EAGAIN;
    }
"""
assert s.count(needle) == 1, "selinux_hide.c: backup_sepolicy 检查锚点 %d" % s.count(needle)

patch = needle + """
#ifdef CONFIG_KSU_SUSFS
    /* 玄戒 EL2：写 rodata/text 一律 -EFAULT，运行期 hook 全部装不上。
       context/access/validatetrans/setprocattr 已由
       security/selinux/ksu_hide.c 在编译期接管，这里只保留 backup 与
       fake status，返回成功让 running 置位（SUSFS 的 avd spoof 需要）。 */
    ksu_selinux_hide_keep_backup = true;
    pr_info("selinux_hide: CONFIG_KSU_SUSFS=y, compile-time hide only\\n");
    return 0;
#endif
"""
open(p, "w").write(s.replace(needle, patch, 1))
print("    selinux_hide.c: 运行期 hook 已跳过")
PYEOF
fi

echo "==> [selinux-hide-v2] selinuxfs.c：事务缓冲 / validatetrans 毒化 + status fake 页"
python3 - "$SRC" <<'PYEOF'
import sys

p = sys.argv[1] + "/security/selinux/selinuxfs.c"
s = open(p).read()

assert "ksu_hide_poison_buf" not in s, "selinuxfs.c: v2 已打过"

inc = '#include "ima.h"\n'
assert s.count(inc) == 1, "selinuxfs.c: ima.h 锚点 %d" % s.count(inc)
s = s.replace(inc, inc + '#include "ksu_hide.h"\n', 1)

old = ("\tdata = simple_transaction_get(file, buf, size);\n"
       "\tif (IS_ERR(data))\n"
       "\t\treturn PTR_ERR(data);\n")
assert s.count(old) == 1, "selinuxfs.c: simple_transaction_get 锚点 %d" % s.count(old)
new = old + """#ifdef CONFIG_KSU_SUSFS
	/* 玄戒 EL2：命中注入类型就把 type 名改成策略里不存在的名字，
	   由原生 write_op[] 自己按"未知类型"失败。错误码、审计、argresp
	   状态、fd 复用行为全部与原厂一致，也没有任何可观察的侧效。 */
	bool ksu_access_dirty = false;
	ksu_hide_poison_buf(data, size);
	/* DUCK build-228/229 的 DANGER 判据 "system_server execmem=Allowed"：
	   这是原厂策略里的 allow 规则，SukiSU 走 live policy 查到 allowed，
	   而 finasu 走 backup 原厂策略查到 denied（已实测 CLEAR）。玄戒装不上
	   SukiSU 运行期的 my_write_access，故在编译期识别这两条已知规则，
	   write_op 后把 allowed 位清零对齐 finasu。查询输入格式 "<scon> <tcon> <tclass>"。 */
	if (ksu_hide_app_uid() &&
	    !strcmp(file->f_path.dentry->d_name.name, "access")) {
		char ksu_scon[64] = {0}, ksu_tcon[64] = {0};
		u16 ksu_class = 0;

		if (sscanf(data, "%63s %63s %hu",
			   ksu_scon, ksu_tcon, &ksu_class) == 3 &&
		    !strcmp(ksu_scon, "u:r:system_server:s0") &&
		    (!strcmp(ksu_tcon, "u:r:system_server:s0") ||
		     !strcmp(ksu_tcon, "u:object_r:apk_data_file:s0")))
			ksu_access_dirty = true;
	}
#endif
"""
s = s.replace(old, new, 1)

old = ("\trv = write_op[ino](file, data, size);\n"
       "\tif (rv > 0) {\n"
       "\t\tsimple_transaction_set(file, rv);\n"
       "\t\trv = size;\n"
       "\t}\n")
assert s.count(old) == 1, "selinuxfs.c: write_op 调用锚点 %d" % s.count(old)
new = """\trv = write_op[ino](file, data, size);
	if (rv > 0) {
#ifdef CONFIG_KSU_SUSFS
		/* 玄戒 EL2：/access 的 seqno 拉回初始值，与伪装 status 页一致。
		   真实 epoch 是 KSU 重载策略后的 5，和 fake 页的 policyload=1
		   对不上会成为 DirtySepolicy 的判据。 */
		if (ksu_hide_app_uid() &&
		    !strcmp(file->f_path.dentry->d_name.name, "access")) {
			unsigned int a, b, c, d, seq, f;

			if (sscanf(data, "%x %x %x %x %u %x",
				   &a, &b, &c, &d, &seq, &f) == 6 &&
			    (seq != 1 || ksu_access_dirty)) {
				/* 命中已知 dirty rule：allowed 清零对齐 finasu 的原厂 denied */
				if (ksu_access_dirty)
					a = 0;
				rv = scnprintf(data, SIMPLE_TRANSACTION_LIMIT,
					       "%x %x %x %x %u %x",
					       a, b, c, d, 1, f);
			}
		}
#endif
		simple_transaction_set(file, rv);
		rv = size;
	}
"""
s = s.replace(old, new, 1)

old = ("\treq = memdup_user_nul(buf, count);\n"
       "\tif (IS_ERR(req)) {\n"
       "\t\trc = PTR_ERR(req);\n"
       "\t\treq = NULL;\n"
       "\t\tgoto out;\n"
       "\t}\n")
assert s.count(old) == 1, "selinuxfs.c: validatetrans req 锚点 %d" % s.count(old)
new = old + """
#ifdef CONFIG_KSU_SUSFS
	/* 玄戒 EL2：/validatetrans 是另一条 context oracle，同样毒化后再解析 */
	ksu_hide_poison_buf(req, count);
#endif
"""
s = s.replace(old, new, 1)

old = """#ifdef CONFIG_KSU_SUSFS
	if (likely(current_uid().val >= 10000 && ksu_selinux_hide_running)) {
		void *data = fake_status;
		if (data) {
			filp->private_data = data;
			return 0;
		}
	}
#endif // #ifdef CONFIG_KSU_SUSFS
"""
new = """#ifdef CONFIG_KSU_SUSFS
	/* 玄戒 EL2：按需初始化，且不再看 ksu_selinux_hide_running ——
	   该标记只有 manager 打开 selinux_hide 功能才置位，检测软件通常
	   更早就读 /status。fake 页能建出来就直接给 app-uid 用。 */
	if (!fake_status)
		initialize_fake_status();
	if (likely(current_uid().val >= 10000) && fake_status) {
		filp->private_data = fake_status;
		return 0;
	}
#endif // #ifdef CONFIG_KSU_SUSFS
"""
assert s.count(old) == 1, "selinuxfs.c: status open 锚点 %d" % s.count(old)
s = s.replace(old, new, 1)

old = """
#ifdef CONFIG_KSU_SUSFS
	if (static_branch_unlikely(&fake_status_initialize_key)) {
		if (!fake_status)
			initialize_fake_status();
	}
#endif // #ifdef CONFIG_KSU_SUSFS
"""
assert s.count(old) == 1, "selinuxfs.c: status static key 锚点 %d" % s.count(old)
s = s.replace(old, "\n", 1)

old = "if ((likely(current_uid().val >= 10000 && ksu_selinux_hide_running)))"
assert s.count(old) == 2, "selinuxfs.c: running 闸门数量 %d" % s.count(old)
s = s.replace(old, "if ((likely(current_uid().val >= 10000)))")

open(p, "w").write(s)
print("    selinuxfs.c: 毒化入口 + status fake 页已接入")
PYEOF

echo "==> [selinux-hide-v2] hooks.c：setprocattr 毒化 + 去掉 running 闸门"
python3 - "$SRC" <<'PYEOF'
import sys

p = sys.argv[1] + "/security/selinux/hooks.c"
s = open(p).read()

assert "ksu_hide_poison_buf" not in s, "hooks.c: v2 已打过"

inc = '#include "avc_ss.h"\n'
assert s.count(inc) == 1, "hooks.c: avc_ss.h 锚点 %d" % s.count(inc)
s = s.replace(inc, inc + '#include "ksu_hide.h"\n', 1)

old = ("static int handle_selinux_setprocattr(const char *name, void *value, size_t size)\n"
       "{\n")
assert s.count(old) == 1, "hooks.c: handle_selinux_setprocattr 锚点 %d" % s.count(old)
new = old + """#ifdef CONFIG_KSU_SUSFS
	/* 玄戒 EL2：exec/fscreate/keycreate/sockcreate/current 全部属性都过一遍。
	   原生 selinux_setprocattr 对每个属性都会把 value 当 context 解析，
	   只拦 current（旧 G5/G7 的做法）会把 attr/exec 留成类型存在性探针。
	   命中就把 type 名改成不存在的名字，解析失败、凭据不提交。 */
	ksu_hide_poison_buf(value, size);
#endif
"""
s = s.replace(old, new, 1)

old = """	if ((likely(!strcmp(name, "current") &&
				current_uid().val >= 10000 &&
				ksu_selinux_hide_running)))
"""
assert s.count(old) == 1, "hooks.c: setprocattr 闸门锚点 %d" % s.count(old)
new = """	if ((likely(!strcmp(name, "current") &&
				current_uid().val >= 10000)))
"""
s = s.replace(old, new, 1)

# 另一条入口：lsm_set_self_attr() 系统调用走 selinux_setselfattr() ->
# selinux_lsm_setattr()，不经过 setprocattr 钩子；6.16 起 /proc/pid/attr 被
# 移除后检测软件改走这条 syscall，所以两个入口都毒化。
old = ("static int selinux_lsm_setattr(u64 attr, void *value, size_t size)\n"
       "{\n")
assert s.count(old) == 1, "hooks.c: selinux_lsm_setattr 锚点 %d" % s.count(old)
new = old + """#ifdef CONFIG_KSU_SUSFS
	ksu_hide_poison_buf(value, size);
#endif
"""
s = s.replace(old, new, 1)

# DUCK 报告 "Netlink socket context recognition: Privileged context recognized"
# 走的是给 sockfs NETLINK inode setxattr("security.selinux", <ctx>)：
#   avc: denied { relabelto } for comm="detector_zygote" name="NETLINK" dev="sockfs"
# 这里 live policy 解析 value：KSU type 存在 -> 走到 RELABELTO 得 EACCES(13)；
# 不存在的 type -> EINVAL(22)。DUCK 拿这个 13/22 差异判定 live policy 被改过。
# 上游 main 的 my_inode_setxattr() 用 backup policy（原厂策略）解析 value，
# KSU type 不在原厂策略里 -> EINVAL，因此能过；玄戒 EL2 装不上 LSM hook / 也
# 不能等 manager 阶段的 backup_sepolicy（检测软件跑在它之前）。照 v2 语义在
# 原生 security_context_to_sid 之前就地毒化 value 的 type 字段，让 KSU type
# 按未知类型失败，错误码/审计全是原生行为，与 magisk 等不存在 type 一致。
# value 是 const void *：这里只来自 setxattr 系统调用的 memdup_user 内核缓冲
# （可写），且只在 app-uid 命中注入 type 时写首个 type 字节，风险可控。
old = ("\trc = avc_has_perm(sid, isec->sid, isec->sclass,\n"
       "\t\t\t  FILE__RELABELFROM, &ad);\n"
       "\tif (rc)\n"
       "\t\treturn rc;\n"
       "\n"
       "\trc = security_context_to_sid(value, size, &newsid,\n"
       "\t\t\t\t     GFP_KERNEL);\n")
assert s.count(old) == 1, "hooks.c: selinux_inode_setxattr context_to_sid 锚点 %d" % s.count(old)
new = """\trc = avc_has_perm(sid, isec->sid, isec->sclass,
\t\t\t  FILE__RELABELFROM, &ad);
\tif (rc)
\t\treturn rc;

#ifdef CONFIG_KSU_SUSFS
\t/* v2: DUCK 的 NETLINK socket relabel oracle —— 毒化 sockfs setxattr 的
\t   context，让 KSU type 按未知类型 EINVAL，与 magisk 等不存在 type 一致。
\t   value 来自 setxattr 的 memdup_user 内核缓冲，可写。 */
\tif (ksu_hide_app_uid())
\t\tksu_hide_poison_buf((char *)value, size);
#endif
\trc = security_context_to_sid(value, size, &newsid,
\t\t\t\t     GFP_KERNEL);
"""
s = s.replace(old, new, 1)

open(p, "w").write(s)
print("    hooks.c: setprocattr / lsm_setattr / inode_setxattr 毒化入口已接入")
PYEOF

echo "==> [selinux-hide-v2] 校验接入点"
grep -q 'ksu_hide_poison_buf' "$SRC/security/selinux/selinuxfs.c" || { echo "!! selinuxfs.c 未接入"; exit 1; }
grep -q 'ksu_hide_poison_buf' "$SRC/security/selinux/hooks.c" || { echo "!! hooks.c 未接入"; exit 1; }
grep -q 'ksu_hide\.o' "$SRC/security/selinux/Makefile" || { echo "!! Makefile 未接入"; exit 1; }
grep -q 'ksu_selinux_hide_running &&' "$SRC/security/selinux/selinuxfs.c" && { echo "!! selinuxfs.c 仍有 running 闸门"; exit 1; } || true

echo "==> [selinux-hide-v2] 完成（编译期，零运行期改写）"
