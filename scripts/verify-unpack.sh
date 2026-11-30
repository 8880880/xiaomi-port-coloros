#!/bin/bash
# ============================================================================
# verify-unpack.sh —— 解包后门禁
#
# 必须以 root 运行：fsck.erofs 解出来的分区根目录是 0700 root，
# 普通用户连穿越都不行，[ -d .../system/bin ] 会静默返回 false，
# 导致整段检查被跳过（第一轮就是这么漏掉的）。
# ============================================================================
set -uo pipefail

FAIL=0
say()  { echo "$@"; }
ok()   { echo "  [OK] $*"; }
bad()  { echo "  [!!] $*"; FAIL=1; }

echo "=== 解包后门禁 ==="
echo "身份: $(id -un)  uid=$(id -u)"
echo "工作目录: $(pwd)"

for part in coloros base; do
  d="work/$part"
  echo ""
  echo "--- $part ---"
  if [ ! -d "$d" ]; then bad "$d 不存在"; continue; fi

  for sub in system system/bin system/framework system/etc; do
    if [ -d "$d/$sub" ]; then
      n=$(ls -A "$d/$sub" 2>/dev/null | wc -l)
      printf "  %-20s %7s 条  (mode %s)\n" "$sub" "$n" "$(stat -c%a "$d/$sub")"
      [ "$n" -gt 0 ] || bad "$sub 是空目录"
    else
      bad "$d/$sub 不存在"
    fi
  done
done

echo ""
echo "=== ColorOS /system/bin 精确比对（donor 基线 432）==="
BIN=work/coloros/system/bin
if [ ! -d "$BIN" ]; then
  bad "$BIN 不存在，无法比对"
else
  n=$(ls -A "$BIN" | wc -l)
  echo "  条目数: $n"
  [ "$n" -eq 432 ] && ok "条目数 432" || bad "期望 432，实际 $n"

  for f in init toybox linker64 sh; do
    if [ -f "$BIN/$f" ]; then
      ok "$f 存在，$(stat -c%s "$BIN/$f") 字节"
    elif [ -L "$BIN/$f" ]; then
      ok "$f 是符号链接 → $(readlink "$BIN/$f")"
    else
      bad "$f 缺失"
    fi
  done

  for f in init toybox; do
    lbl=$(getfattr -h -n security.selinux --only-values "$BIN/$f" 2>/dev/null || true)
    echo "  $f 标签: ${lbl:-<无>}"
    [ -n "$lbl" ] || bad "$f 没有 SELinux 标签（解包没还原 xattr）"
  done
fi

echo ""
echo "=== 记录合并前指纹 ==="
if [ -d work/coloros/system_dlkm ]; then
  ( cd work/coloros/system_dlkm && find . -type f -print0 | sort -z | xargs -0 sha256sum 2>/dev/null | sha256sum ) > work/pre_merge_system_dlkm.sha
  echo "  system_dlkm: $(cat work/pre_merge_system_dlkm.sha)"
else
  bad "work/coloros/system_dlkm 不存在"
fi
for p in vendor odm; do
  if [ -f "work/coloros/$p/build.prop" ]; then
    sha256sum "work/coloros/$p/build.prop" | awk '{print $1}' > "work/pre_merge_${p}_prop.sha"
    echo "  $p/build.prop: $(cat work/pre_merge_${p}_prop.sha)"
  fi
done

echo ""
if [ "$FAIL" -eq 0 ]; then
  echo "门禁结论: 通过"
  exit 0
else
  echo "门禁结论: 失败"
  exit 1
fi
