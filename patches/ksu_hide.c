// SPDX-License-Identifier: GPL-2.0-only
/*
 * 玄戒（XRING O1）EL2 下的编译期 SELinux 隐藏。
 *
 * 为什么必须在编译期做：
 *   EL2 保护让 ksu_patch_text 改写 rodata/text 时一律返回 -EFAULT，
 *   SukiSU 上游 selinux_hide 的运行期 hook（write_op[]、file_operations、
 *   LSM hook 替换）在本机全部装不上，于是"live policy 被 KSU 改过"这件事
 *   完全暴露在 selinuxfs 的查询接口上。
 *
 * 做法对齐 SukiSU builtin 分支（kernel/feature/selinux_hide.c）的语义：
 *   在可写的内核缓冲区里，把注入类型的 type 名就地改成策略里不存在的名字，
 *   然后让原生解析按"未知类型"自己失败。这样
 *     - 错误码、审计、事务 fd 状态（simple_transaction_*）、凭据提交都是原生行为
 *     - 不做任何"先成功后改写"，因此没有 read-back / 侧效可以观察
 *     - 命中与未命中的解析路径、耗时一致
 *
 * 判定只看 context 的 type 字段，与 KSU 的运行期开关（ksu_selinux_hide_running）、
 * backup_sepolicy 是否存在都无关 —— 这两者都是 manager 阶段才置位的，
 * 检测软件通常跑在它们之前，正是旧方案（G2-G8）看起来"完全没生效"的原因。
 *
 * 不写只读数据、不挂 kprobe、不改 live policy、不依赖任何运行期符号。
 */

#include <linux/cred.h>
#include <linux/kernel.h>
#include <linux/string.h>
#include <linux/types.h>

#include "ksu_hide.h"

/* KSU / SUSFS / LSPosed 注入到 live policy 里的 type 前缀。
 * 原厂 policy 不含这些名字（前缀匹配同时覆盖 ksu_file / lsposed_file /
 * lsposed_data_file 这类同族名字）。 */
static const char *const ksu_hide_type_prefixes[] = {
	"ksu", "kernelsu", "lsposed", "susfs", "zygisk", "magisk", "kpatch", "apatch",
};

static bool ksu_hide_is_space(char ch)
{
	return ch == ' ' || ch == '\t' || ch == '\n' || ch == '\v' ||
	       ch == '\f' || ch == '\r';
}

bool ksu_hide_app_uid(void)
{
	return current_uid().val >= 10000;
}

/*
 * context 形如 user:role:type[:mls...]，只取 type 字段。
 * 返回 type 在 token 内的偏移与长度；格式不对返回 false。
 */
static bool ksu_hide_type_field(const char *tok, size_t len, size_t *off,
				size_t *plen)
{
	const char *p, *type, *end;

	p = memchr(tok, ':', len);
	if (!p)
		return false;
	p++;
	p = memchr(p, ':', (size_t)(tok + len - p));
	if (!p)
		return false;
	type = p + 1;
	end = memchr(type, ':', (size_t)(tok + len - type));

	*off = (size_t)(type - tok);
	*plen = end ? (size_t)(end - type) : (size_t)(tok + len - type);
	return *plen > 0;
}

/*
 * 命中注入类型就把 type 名的首字节改成 '_'：
 *   ksu           -> _su
 *   lsposed_file  -> _sposed_file
 * 这些名字在 Android 原厂策略里不存在，解析因此稳定失败；
 * 结构与长度不变，MLS 部分照常被解析器读到。
 */
static bool ksu_hide_poison_token(char *tok, size_t len)
{
	size_t off, plen;
	int i;

	if (!ksu_hide_type_field(tok, len, &off, &plen))
		return false;

	for (i = 0; i < ARRAY_SIZE(ksu_hide_type_prefixes); i++) {
		size_t prefix = strlen(ksu_hide_type_prefixes[i]);

		if (plen < prefix ||
		    memcmp(tok + off, ksu_hide_type_prefixes[i], prefix))
			continue;
		tok[off] = '_';
		return true;
	}

	return false;
}

/*
 * 就地毒化缓冲区里所有 context token。
 *
 * 调用点（都是可写内核缓冲区）：
 *   security/selinux/selinuxfs.c  selinux_transaction_write 的事务缓冲
 *   security/selinux/selinuxfs.c  sel_write_validatetrans 的 req
 *   security/selinux/hooks.c      handle_selinux_setprocattr 的 value
 *
 * 首字节是 '\n' 时直接放行：原生 selinux_setprocattr 对这条分支完全不解析
 * context 并返回成功，改了反而会造出新的差异。
 */
bool ksu_hide_poison_buf(char *buf, size_t len)
{
	size_t pos = 0;
	bool poisoned = false;

	if (!buf || !len || !ksu_hide_app_uid())
		return false;

	if (buf[0] == '\n')
		return false;

	while (pos < len) {
		size_t start;

		while (pos < len && ksu_hide_is_space(buf[pos]))
			pos++;
		if (pos >= len || !buf[pos])
			break;

		start = pos;
		while (pos < len && buf[pos] && !ksu_hide_is_space(buf[pos]))
			pos++;

		if (pos > start && ksu_hide_poison_token(buf + start, pos - start))
			poisoned = true;

		if (pos < len && !buf[pos])
			break;
	}

	return poisoned;
}
