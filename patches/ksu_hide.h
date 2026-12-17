/* SPDX-License-Identifier: GPL-2.0-only */
/*
 * 玄戒（XRING O1）EL2 下的编译期 SELinux 隐藏 —— 对外接口。
 *
 * 实现见 security/selinux/ksu_hide.c，只在 CONFIG_KSU_SUSFS=y 时编译；
 * 其它配置退化成恒 false 的桩，调用点不需要再写 #ifdef。
 */
#ifndef _SELINUX_KSU_HIDE_H
#define _SELINUX_KSU_HIDE_H

#include <linux/types.h>

#ifdef CONFIG_KSU_SUSFS

bool ksu_hide_app_uid(void);
bool ksu_hide_poison_buf(char *buf, size_t len);

#else /* !CONFIG_KSU_SUSFS */

static inline bool ksu_hide_app_uid(void)
{
	return false;
}

static inline bool ksu_hide_poison_buf(char *buf, size_t len)
{
	return false;
}

#endif /* CONFIG_KSU_SUSFS */

#endif /* _SELINUX_KSU_HIDE_H */
