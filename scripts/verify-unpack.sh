#!/bin/bash
# ============================================================================
# verify-unpack.sh —— 解包后门禁
#
# 两个必须注意的点：
# 1) 必须 root：fsck.erofs 解出来的分区根目录是 0700 root，普通用户连穿越都不行，
#    [ -d .../system/bin ] 会静默返回 false，整段检查被跳过（第一轮就栽在这）。
# 2) 分区布局不统一：
#    - ColorOS 的 system.img 是「系统根镜像」，顶层是 /bin /etc 等符号链接，
#      真实的 bin 在嵌套的 /system/bin 下；
#    - 澎湃底包的 system.img 是常规布局，bin 直接在顶层。
#    所以这里自动探测，不写死路径。
# ============================================================================
set -uo pipefail

FAIL=0
ok()  { echo "  [OK] $*"; }
bad() { echo "  [!!] $*"; FAIL=1; }

# 找出某个分区树里真实的 /system 根（bin 所在的那一层）
# 注意：ColorOS 的 system.img 是「系统根镜像」，顶层 /bin 是符号链接，
# 真实 bin 在嵌套的 /system/system/bin 下；[ -d ] 判断符号链接会返回 false，
# 所以必须优先探测嵌套路径。
find_sysroot() {
  local d="$1"
  # 1) 嵌套布局（ColorOS）：真实 bin 在 system/system/bin
  if [ -d "$d/system/system/bin" ]; then echo "$d/system/system"; return 0; fi
  # 2) 常规布局（澎湃底包）：bin 在 system/bin
  if [ -d "$d/system/bin" ]; then echo "$d/system"; return 0; fi
  # 3) 根即 system
  if [ -d "$d/bin" ]; then echo "$d"; return 0; fi
  return 1
}

echo "=== 解包后门禁 ==="
echo "身份: $(id -un) uid=$(id -u)"
echo "目录: $(pwd)"

for part in coloros base; do
  d="work/$part"
  echo ""
  echo "--- $part ---"
  if [ ! -d "$d" ]; then bad "$d 不存在"; continue; fi

  n=$(ls -A "$d" 2>/dev/null | wc -l)
  echo "  顶层条目: $n"
  ls -A "$d" 2>/dev/null | tr '\n' ' '; echo

  if sr=$(find_sysroot "$d"); then
    ok "system 根 = ${sr#$d/}"
    for sub in bin framework etc app priv-app; do
      if [ -d "$sr/$sub" ]; then
        c=$(ls -A "$sr/$sub" | wc -l)
        printf "    %-10s %7s 条\n" "$sub" "$c"
        [ "$c" -gt 0 ] || bad "$sub 是空目录"
      else
        bad "$sr/$sub 不存在"
      fi
    done
    # 记录给后面的步骤用
    echo "$sr" > "work/${part}_sysroot.txt"
  else
    bad "$d 里既没有 system/bin 也没有 bin"
  fi
done

echo ""
echo "=== ColorOS /system/bin 精确比对（donor 基线 432）==="
if [ -f work/coloros_sysroot.txt ]; then
  SYSROOT=$(cat work/coloros_sysroot.txt)
  BIN="$SYSROOT/bin"
  echo "  路径: $BIN"
  n=$(ls -A "$BIN" | wc -l)
  echo "  条目数: $n"
  [ "$n" -eq 432 ] && ok "条目数 432" || bad "期望 432，实际 $n"

  for f in init toybox linker64 sh; do
    if [ -L "$BIN/$f" ]; then
      ok "$f 是符号链接 → $(readlink "$BIN/$f")"
    elif [ -f "$BIN/$f" ]; then
      ok "$f 存在，$(stat -c%s "$BIN/$f") 字节"
    else
      bad "$f 缺失"
    fi
  done

  for f in init toybox; do
    lbl=$(getfattr -h -n security.selinux --only-values "$BIN/$f" 2>/dev/null || true)
    echo "  $f 标签: ${lbl:-<无>}"
    [ -n "$lbl" ] || bad "$f 没有 SELinux 标签（解包没还原 xattr）"
  done
else
  bad "没有探测到 ColorOS system 根"
fi

echo ""
echo "=== 记录合并前指纹 ==="
if [ -d work/coloros/system_dlkm ]; then
  ( cd work/coloros/system_dlkm && find . -type f -print0 | sort -z | xargs -0 sha256sum 2>/dev/null | sha256sum ) > work/pre_merge_system_dlkm.sha
  echo "  system_dlkm: $(cat work/pre_merge_system_dlkm.sha)"
else
  bad "work/coloros/system_dlkm 不存在"
fi

echo ""
if [ "$FAIL" -eq 0 ]; then
  echo "门禁结论: 通过"
  exit 0
else
  echo "门禁结论: 失败"
  exit 1
fi
