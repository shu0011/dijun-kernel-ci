# official-parity — 与原厂 boot 对齐的厂商内核特性

原厂 boot（os4.0.5）的 config 里有几项 AOSP GKI 源码不含的厂商特性。这里放的是
把它们移植到 6.18 后的补丁，由 `ci/apply_official_features.sh` 在集成阶段应用，
sukisu 与 finasu 两个 variant 共用。

## 补丁

| 文件 | 内容 | 来源 |
|---|---|---|
| `060-f2fs-parity-adapted.patch` | `F2FS_VIP_FILE`、`XIAOMI_ENHANCED_IOSTAT`、`F2FS_FS_HYBRID_UFS`、`BLOCK_HYBRID_UFS`、`F2FS_INLINE_EXTENT` | 见下 |
| `075-scsi-fastdiscard-adapted.patch` | `SCSI_DISCARD`、`SCSI_FASTDISCARD` | `NuoFang6/dash-kernel` `dash/patches/075-scsi-fastdiscard` |

`060` 由两部分合成：

- f2fs 小米特性（VIP 文件 / 增强 IO 统计 / Hybrid UFS）来自
  `NuoFang6/dash-kernel` 的 `dash/patches/060-f2fs-xiaomi`（GKI 6.6 用户整理）。
- inline extent 来自 linux-f2fs-devel 的 RFC PATCH v2 系列（作者 Xiaomi
  Yongpeng Yang，message-id `20260529085629.2664539-1-...`）。

## 版本决策（重要）

inline extent **必须用 v1/v2 语义**：原厂二进制里同时存在
`f2fs_iext_convert_to_direct_blocks` 与 `f2fs_iext_convert_to_inline_extent`，
以及 `F2FS_IEXT_INSERT_CONVERT` 统计计数，这是 v1/v2「inline extent 覆盖 direct
blocks、需要格式转换」的特征。v3/v4 改成了只覆盖 indirect blocks、取消格式转换、
新增 `i_inline_ext_capacity` 字段，on-disk 布局不同，**不可替换**。

## 6.18 适配点

- `super.c` 挂载选项已改为 `fs_parameter_spec` 新机制（原补丁基于 `match_table_t`）：
  `hybrid` 改为 `fsparam_u32` + `F2FS_CTX_INFO(ctx).hybrid`。
- `sd_config_discard()` 签名变为 `(sdkp, struct queue_limits *lim, mode)`，
  `blk_queue_max_discard_segments()` 已删除，改为直接写 `lim->max_discard_segments`。
- `DEFAULT_IO_TIMEOUT`（原补丁想从 20ms 改 6ms）在 6.18 已不存在，**跳过**。
- `__set_data_blkaddr()` 在 6.18 多了 `trace_android_vh_f2fs_dnode_set_blkaddr`，
  inline extent 分支插入在该 trace 之后。
- `F2FS_SPEC_hybrid` 未引入：hybrid 只作为记录值，代码里无消费点，不需要重复校验位。

## 安全说明

`f2fs_hw_support_hybrid()` 在 AOSP GKI 下恒返回 `false`（无配对 UFS LUN / hybrid
块层接口），注释明确说明「报告无能力，保持普通分配器，不误路由写」。因此
`F2FS_FS_HYBRID_UFS` 打开只是让 Kconfig 与官方一致，实际分配路径不变。
