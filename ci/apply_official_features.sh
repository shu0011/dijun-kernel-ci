#!/usr/bin/env bash
# 应用"对齐官方原厂"的内核功能补丁：f2fs 小米特性（VIP 文件 / 增强 IO 统计 /
# Hybrid UFS）+ SCSI fast discard。
#
# 这些是原厂 boot 有、AOSP GKI 源码里没有的厂商特性。补丁已按 6.18 适配，
# 单独存放于 patches/official-parity/，与 SUSFS 等补丁互不影响。
#
# 用法: bash ci/apply_official_features.sh <kernel-src> <repo-root>
set -euo pipefail

SRC="$(cd "${1:-${SRC:-kernel}}" && pwd)"
HERE="$(cd "${2:-$(dirname "${BASH_SOURCE[0]}")/..}" && pwd)"
PDIR="$HERE/patches/official-parity"

apply_one() {
    local p="$1"
    [ -f "$p" ] || { echo "!! [parity] 缺少补丁 $p"; return 1; }

    # 已应用检测：反向 dry-run 能过，说明补丁内容已在树里。
    if patch -p1 -d "$SRC" -R --dry-run --forward --fuzz=2 < "$p" >/dev/null 2>&1; then
        echo "    $(basename "$p") 已应用，跳过"
        return 0
    fi

    echo "==> [parity] 应用 $(basename "$p")"
    patch -p1 -d "$SRC" --forward --fuzz=2 < "$p" || {
        echo "!! [parity] $(basename "$p") 应用失败"
        return 1
    }
}

apply_one "$PDIR/060-f2fs-parity-adapted.patch" || exit 1
apply_one "$PDIR/075-scsi-fastdiscard-adapted.patch" || exit 1
apply_one "$PDIR/076-btf-parity.patch" || exit 1
apply_one "$PDIR/077-pkvm-parity.patch" || exit 1

echo "==> [parity] 官方功能补丁已就绪"
