# official-parity — 与原厂 boot 对齐的厂商内核特性

原厂 boot（os4.0.5）的 config 里有几项 AOSP GKI 源码不含的厂商特性。这里放的是
把它们移植到 6.18 后的补丁，由 `ci/apply_official_features.sh` 在集成阶段应用，
sukisu 与 finasu 两个 variant 共用。

## 补丁

| 文件 | 内容 |
|---|---|
| `060-f2fs-parity-adapted.patch` | `F2FS_VIP_FILE`、`F2FS_INLINE_EXTENT`（含 tracepoints） |
| `075-scsi-fastdiscard-adapted.patch` | `SCSI_DISCARD`、`SCSI_FASTDISCARD` |

## 为什么只留这两组

初版曾一并移植 `BLOCK_HYBRID_UFS` / `F2FS_FS_HYBRID_UFS` /
`XIAOMI_ENHANCED_IOSTAT`（同源补丁自带），但实测原厂 config 里**根本没有这三项**，
且它们给结构体带来 ABI 偏移：

- `F2FS_FS_HYBRID_UFS` 让 `struct f2fs_sb_info` 从 4880 涨到 5088 字节
- mount option 的 `int hybrid` 让 `struct f2fs_mount_info` 从 376 涨到 384、
  `f2fs_fs_context` 从 392 涨到 400

这三处都会在 BTF 比对里报 mismatch，等于把内核 ABI 改得和原厂不一致。
因此本轮把它们连同 `int hybrid` 字段、`Opt_hybrid` 选项一起移除，
只保留原厂确实启用的 `F2FS_VIP_FILE` 与 `F2FS_INLINE_EXTENT`。

## 版本决策（重要）

inline extent **必须用 v1/v2 语义**：原厂二进制里同时存在
`f2fs_iext_convert_to_direct_blocks` 与 `f2fs_iext_convert_to_inline_extent`，
以及 `F2FS_IEXT_INSERT_CONVERT` 统计计数，这是 v1/v2「inline extent 覆盖 direct
blocks、需要格式转换」的特征。v3/v4 改成了只覆盖 indirect blocks、取消格式转换、
新增 `i_inline_ext_capacity` 字段，on-disk 布局不同，**不可替换**。

## 6.18 适配点

- `super.c` 挂载选项是 `fs_parameter_spec` 新机制；本补丁不再新增 option。
- `sd_config_discard()` 签名是 `(sdkp, struct queue_limits *lim, mode)`，
  `blk_queue_max_discard_segments()` 已删除，改为直接写 `lim->max_discard_segments`。
- `DEFAULT_IO_TIMEOUT` 在 6.18 已不存在，原补丁的 20ms→6ms 调整**跳过**。
- `__set_data_blkaddr()` 在 6.18 多了 `trace_android_vh_f2fs_dnode_set_blkaddr`，
  inline extent 分支插入在该 trace 之后。
- tracepoint 的 `TP_printk` 用 `%lu`：6.18 的 `show_dev_ino` 把 ino 转成
  `unsigned long`，沿用旧版 `%llu` 会触发 `-Werror,-Wformat`。

## BTF 对齐情况

`076-btf-parity.patch` 与前面两个补丁一起，把以下原厂 BTF 类型补齐：

- `xiaomi_feature_info`（官方为 `{ void *fast_discard_info; }`，已按此包装 fastdiscard 状态）
- `trace_event_raw_f2fs_iostat_update` / `..._data_offsets_...`（补了对应 TRACE_EVENT）
- `compat_if_dqblk`（源码已有，补一个 `used` 静态实例使其进入 BTF）

仍存在、且**已确认无法通过改本仓库消除**的残差：

- `pkvm_module_ops.__kabi_reserved1`、`pkvm_hyp_vm.refcount`
  —— 已用官方 BTF 逐字段比对：两者 sizeof 完全一致（752B / 4912B）。
  `pkvm_module_ops` 那 8 字节被 `ANDROID_KABI_USE(1, host_stage2_set_owned)` 认领，
  属 AOSP 正常演进；`pkvm_hyp_vm` 多出 `pvmfw_relinquished`，官方旧版没有。
  ABI 等价，只是字段名/padding 不同，属比对工具按名比较的误报。
- `fsverity_info.root_hash`：AOSP 6.18 已重构为 rhash_head + union，官方仍是旧布局。
- `mt_device`、`wacom_hdev_data`：触摸驱动版本差异，需厂商驱动源码。

## 安全说明

本补丁不再包含 hybrid 分配器；`F2FS_VIP_FILE` 的表挂在 `struct f2fs_nm_info`，
与原厂一致（`f2fs_nm_info` 的 BTF 已从「缺 vip 字段」变为完全匹配）。
