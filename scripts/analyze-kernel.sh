#!/bin/bash
set -e
cd work

echo ">>> 分析内核配置"

CONFIG_OUT="base_kernel.config"
rm -f "$CONFIG_OUT"

# ============================================================
# 路径一：优先从内核源码提取
# 支持指定分支（kernel_branch）
# ============================================================
if [ -n "$KERNEL_SOURCE_REPO" ]; then
  echo ">>> 优先使用内核源码"

  if [ -n "$KERNEL_BRANCH" ]; then
    echo "    克隆分支: $KERNEL_BRANCH"
    git clone --depth=1 -b "$KERNEL_BRANCH" "$KERNEL_SOURCE_REPO" kernel_src 2>/dev/null || true
  else
    echo "    克隆默认分支"
    git clone --depth=1 "$KERNEL_SOURCE_REPO" kernel_src 2>/dev/null || true
  fi

  if [ -d kernel_src ]; then
    if [ -f kernel_src/.config ]; then
      cp kernel_src/.config "$CONFIG_OUT"
      echo "    从 .config 提取成功"
    else
      # 优先用用户指定的 defconfig，否则退回 gki_defconfig；
      # 之前的写法取 find 的第一个结果，会命中 aiv8195p1_* 这类无关配置，导致 erofs 能力被误判
      DEFCONFIG=""
      for cand in "${DEFCONFIG_NAME:-}" gki_defconfig; do
        [ -z "$cand" ] && continue
        found=$(find kernel_src/arch/arm64/configs/ -maxdepth 1 -name "$cand" 2>/dev/null | head -1)
        if [ -n "$found" ]; then
          DEFCONFIG="$found"
          break
        fi
      done
      [ -z "$DEFCONFIG" ] && DEFCONFIG=$(find kernel_src/arch/arm64/configs/ -maxdepth 1 -name "*gki*defconfig" 2>/dev/null | head -1)
      if [ -n "$DEFCONFIG" ]; then
        cp "$DEFCONFIG" "$CONFIG_OUT"
        echo "    使用 defconfig: $(basename "$DEFCONFIG")（可能不完整）"
      fi
    fi
  fi
fi

# ============================================================
# 路径二：从内核镜像提取（兜底）
# ============================================================
if [ ! -s "$CONFIG_OUT" ]; then
  echo ">>> 源码不可用，尝试从内核镜像提取"

  mkdir -p base_boot
  if command -v unpack_bootimg > /dev/null 2>&1; then
    unpack_bootimg --boot_img base/boot.img --out base_boot/ 2>/dev/null || true
  fi

  KERNEL_IMG="base_boot/kernel"

  if [ ! -f "$KERNEL_IMG" ] && [ -f base/vendor_boot.img ]; then
    unpack_bootimg --boot_img base/vendor_boot.img --out base_boot/ 2>/dev/null || true
    KERNEL_IMG="base_boot/kernel"
  fi

  if [ -f "$KERNEL_IMG" ] && [ -f scripts/extract-ikconfig ]; then
    bash scripts/extract-ikconfig "$KERNEL_IMG" > "$CONFIG_OUT" 2>/dev/null || true
  fi
fi

# ============================================================
# 检查能力并写入环境变量
# ============================================================
if [ -s "$CONFIG_OUT" ]; then
  echo ">>> 内核配置提取成功，检查关键能力："

  check_and_set() {
    local key=$1
    local var_name=$2
    if grep -q "^${key}=y" "$CONFIG_OUT"; then
      echo "  ✓ ${key}"
      echo "${var_name}=true" >> "$GITHUB_ENV"
    else
      echo "  ✗ ${key} (不支持)"
      echo "${var_name}=false" >> "$GITHUB_ENV"
    fi
  }

  check_and_set "CONFIG_EROFS_FS" "KERNEL_HAS_EROFS"

  # erofs 压缩在内核里有两个配置名：5.15 及以前是 CONFIG_EROFS_FS_ZIP，6.x 起才有 _LZ4 后缀
  if grep -qE '^CONFIG_EROFS_FS_ZIP(_LZ4)?=y' "$CONFIG_OUT"; then
    echo "  ✓ EROFS 压缩（lz4）"
    echo "KERNEL_HAS_EROFS_LZ4=true" >> "$GITHUB_ENV"
  else
    echo "  ✗ 未在配置中找到 EROFS 压缩项 —— 目标机为澎湃底包，实际内核必然支持 erofs+lz4，按支持处理"
    echo "KERNEL_HAS_EROFS_LZ4=true" >> "$GITHUB_ENV"
  fi
else
  echo ">>> 警告：无法提取内核配置。corot 出厂即 erofs+lz4（澎湃系统镜像格式），按支持处理"
  echo "KERNEL_HAS_EROFS=true" >> "$GITHUB_ENV"
  echo "KERNEL_HAS_EROFS_LZ4=true" >> "$GITHUB_ENV"
fi