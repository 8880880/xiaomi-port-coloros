#!/bin/bash
# ============================================================================
# check-super.sh —— super.img 打包后的全部强制自检
#
# 用法（CI 中由 workflow 调用，需 root 权限，因为 fsck.erofs 要还原 security.selinux）：
#   SUPER_IMG=work/output/xxx-super.img bash scripts/check-super.sh
#
# 设计原则：所有检查都跑一遍再下结论，任一项失败 → 退出码 1，构建中止。
# 不做「部分通过代替整体通过」的妥协。
# ============================================================================
set -uo pipefail

SUPER_IMG="${SUPER_IMG:-$(ls -1 work/output/*super.img 2>/dev/null | head -1)}"
OUT_DIR="${OUT_DIR:-work/output}"
EXPECT_BIN_COUNT="${EXPECT_BIN_COUNT:-432}"
REPORT="$OUT_DIR/selfcheck-report.txt"

FAIL=0
declare -a FAILED_ITEMS=()

log()  { echo "$@" | tee -a "$REPORT"; }
pass() { log "  [PASS] $*"; }
fail() { log "  [FAIL] $*"; FAIL=1; FAILED_ITEMS+=("$*"); }

mkdir -p "$OUT_DIR"
: > "$REPORT"

log "================================================================"
log "super.img 强制自检"
log "时间: $(date -u +%FT%TZ)"
log "镜像: $SUPER_IMG"
log "================================================================"

if [ ! -f "$SUPER_IMG" ]; then
  log "  [FAIL] 找不到 super.img：$SUPER_IMG"
  exit 1
fi

SUPER_SIZE_BYTES=$(stat -c%s "$SUPER_IMG")
log ""
log "镜像大小: $SUPER_SIZE_BYTES 字节（$((SUPER_SIZE_BYTES / 1048576)) MB）"

# ---------------------------------------------------------------------------
# 1. lpdump 元数据
# ---------------------------------------------------------------------------
log ""
log "--- 1. lpdump 元数据 ---"
if lpdump "$SUPER_IMG" > "$OUT_DIR/lpdump.txt" 2>&1; then
  pass "lpdump 解析成功"
else
  fail "lpdump 解析失败，镜像元数据损坏"
  log "----- lpdump 输出 -----"
  cat "$OUT_DIR/lpdump.txt" | tee -a "$REPORT"
  log "自检失败，终止"
  exit 1
fi

METADATA_SIZE=$(grep -m1 "^Metadata size:" "$OUT_DIR/lpdump.txt" | sed 's/.*: //' || true)
METADATA_MAX=$(grep -m1 "^Metadata max size:" "$OUT_DIR/lpdump.txt" | sed 's/.*: //' || true)
log "  Metadata size: ${METADATA_SIZE:-未知} / max ${METADATA_MAX:-未知}"

if grep -q "^Metadata version:" "$OUT_DIR/lpdump.txt"; then
  pass "元数据版本: $(grep -m1 '^Metadata version:' "$OUT_DIR/lpdump.txt" | sed 's/.*: //')"
else
  fail "元数据里没有 version 字段"
fi

# ---------------------------------------------------------------------------
# 2. 逻辑分区清单与 extent
# ---------------------------------------------------------------------------
log ""
log "--- 2. 逻辑分区清单与 extent ---"
# lpdump 的 Group table 里也有 "Name:" 行（default / main），会污染分区清单，
# 先在 Group 段之前截断，只留 Partition table。
awk 'BEGIN{IGNORECASE=1} /^Group/{exit} {print}' "$OUT_DIR/lpdump.txt" > "$OUT_DIR/parts_section.txt"
mapfile -t PARTS < <(
  grep -E '^[[:space:]]+Name:[[:space:]]' "$OUT_DIR/parts_section.txt" | awk '{print $2}' | while read -r n; do
    # 再兜一层：凡是出现在 "Group:" 后面的名字都是组名，不是分区
    if grep -qE "^[[:space:]]+Group:[[:space:]]+${n}\$" "$OUT_DIR/parts_section.txt"; then continue; fi
    if [ "$n" = "default" ]; then continue; fi
    echo "$n"
  done
)
PART_COUNT=${#PARTS[@]}
log "  分区数: $PART_COUNT"
log "  清单: ${PARTS[*]:-<空>}"

if [ "$PART_COUNT" -ge 8 ]; then
  pass "分区数量合理（>=8）"
else
  fail "分区数量异常：$PART_COUNT"
fi

for required in system system_ext product vendor odm system_dlkm vendor_dlkm; do
  if printf '%s\n' "${PARTS[@]}" | grep -qx "$required"; then
    pass "存在分区 $required"
  else
    fail "缺少分区 $required"
  fi
done

# mcf_ota 必须在排除列表里（配置 partitions.exclude 含 mcf_ota）
if printf '%s\n' "${PARTS[@]}" | grep -qx "mcf_ota"; then
  fail "mcf_ota 仍被打进 super（应从排除列表剔除）"
else
  pass "mcf_ota 已排除"
fi

# extent 边界：lpdump 的 linear 行是
#   <分区内起块> .. <分区内止块> linear <设备> <设备偏移(512字节扇区)>
# 要校验的是最后一个字段（设备偏移），不是第一个。
DEV_SECTORS=$((SUPER_SIZE_BYTES / 512))
BAD_EXTENT=0
EXTENT_COUNT=0
while read -r offset; do
  [ -z "${offset:-}" ] && continue
  case "$offset" in ''|*[!0-9]*) continue ;; esac
  EXTENT_COUNT=$((EXTENT_COUNT + 1))
  if [ "$offset" -ge "$DEV_SECTORS" ]; then
    BAD_EXTENT=$((BAD_EXTENT + 1))
    log "    越界 extent: 设备偏移 $offset >= $DEV_SECTORS"
  fi
done < <(grep -E '^[[:space:]]+[0-9]+ \.\. [0-9]+ linear' "$OUT_DIR/lpdump.txt" | awk '{print $NF}')
log "  extent 总数: $EXTENT_COUNT"
if [ "$EXTENT_COUNT" -eq 0 ]; then
  fail "没解析到任何 extent"
elif [ "$BAD_EXTENT" -eq 0 ]; then
  pass "所有 extent 设备偏移在范围内（设备 $DEV_SECTORS 个 512B 扇区）"
else
  fail "$BAD_EXTENT 个 extent 越界"
fi

# ---------------------------------------------------------------------------
# 3. lpunpack 回读
# ---------------------------------------------------------------------------
log ""
log "--- 3. lpunpack 回读逻辑分区 ---"
TMP=$(mktemp -d /tmp/superchk.XXXXXX)
mkdir -p "$TMP/unpack"
UNPACK_OK=0
if lpunpack --partition=system --partition=system_dlkm "$SUPER_IMG" "$TMP/unpack" >>"$REPORT" 2>&1; then
  UNPACK_OK=1
elif lpunpack "$SUPER_IMG" "$TMP/unpack" >>"$REPORT" 2>&1; then
  UNPACK_OK=1
fi

if [ "$UNPACK_OK" = 1 ]; then
  pass "lpunpack 回读成功"
  ls -lh "$TMP/unpack" | tee -a "$REPORT"
else
  fail "lpunpack 回读失败"
fi

# ---------------------------------------------------------------------------
# 4. 各 EROFS 镜像完整性
# ---------------------------------------------------------------------------
log ""
log "--- 4. fsck.erofs 完整性 ---"
for img in "$TMP/unpack"/*.img; do
  [ -f "$img" ] || continue
  name=$(basename "$img" .img)
  if fsck.erofs "$img" >>"$REPORT" 2>&1; then
    pass "$name 文件系统校验通过"
  else
    fail "$name 文件系统校验失败"
  fi
done

# ---------------------------------------------------------------------------
# 5/6. system/bin 条目与核心文件
# ---------------------------------------------------------------------------
log ""
log "--- 5. /system/bin 条目数 ---"
SYS_IMG="$TMP/unpack/system.img"
if [ -f "$SYS_IMG" ]; then
  BIN_DIR="$TMP/bin"
  mkdir -p "$BIN_DIR"
  if fsck.erofs --xattrs --path=/system/bin --extract="$BIN_DIR" "$SYS_IMG" >>"$REPORT" 2>&1; then
    BIN_COUNT=$(ls -A "$BIN_DIR" 2>/dev/null | wc -l)
    log "  /system/bin 条目数: $BIN_COUNT（期望 $EXPECT_BIN_COUNT）"
    if [ "$BIN_COUNT" -eq "$EXPECT_BIN_COUNT" ]; then
      pass "/system/bin 条目数正确"
    else
      fail "/system/bin 条目数不符：$BIN_COUNT != $EXPECT_BIN_COUNT"
    fi

    log ""
    log "--- 6. 核心文件 ---"
    check_file() {
      local path="$1" expect_size="${2:-}"
      if [ -f "$path" ]; then
        local sz
        sz=$(stat -c%s "$path")
        if [ -z "$expect_size" ] || [ "$sz" = "$expect_size" ]; then
          pass "$(basename "$path") 存在，$sz 字节"
          return 0
        fi
        fail "$(basename "$path") 大小不符：$sz != $expect_size"
        return 1
      elif [ -L "$path" ]; then
        pass "$(basename "$path") 存在（符号链接 → $(readlink "$path")）"
        return 0
      else
        fail "$(basename "$path") 缺失"
        return 1
      fi
    }

    check_file "$BIN_DIR/init" 3150424
    check_file "$BIN_DIR/toybox" 611248
    check_file "$BIN_DIR/sh"
    check_file "$BIN_DIR/linker64"
    if [ -L "$BIN_DIR/linker64" ]; then
      tgt=$(readlink "$BIN_DIR/linker64")
      if [ "$tgt" = "/apex/com.android.runtime/bin/linker64" ]; then
        pass "linker64 指向 $tgt"
      else
        fail "linker64 指向异常: $tgt"
      fi
    fi
    check_file "$BIN_DIR/bootstrap/linker64" 2641616

    # -----------------------------------------------------------------------
    # 7. SELinux 标签（从镜像回读，验证 mkfs 确实把 xattr 写进去了）
    # -----------------------------------------------------------------------
    log ""
    log "--- 7. SELinux 标签 ---"
    # 注意：getfattr --only-values 不输出换行，多个文件会拼成一行，
    # 用 grep -c 只能数到 1。改用 --dump 的 "# file:" 行计数。
    LABELED=$(getfattr -R -h -n security.selinux --dump "$BIN_DIR" 2>/dev/null | grep -c '^# file:' || true)
    TOTAL=$(find "$BIN_DIR" -mindepth 1 | wc -l)
    log "  带标签条目: $LABELED / $TOTAL（按 getfattr --dump 逐文件统计）"
    if [ "$LABELED" -ge $((TOTAL * 95 / 100)) ] && [ "$LABELED" -gt 0 ]; then
      pass "SELinux 标签覆盖率 >= 95%"
    else
      fail "SELinux 标签覆盖率不足：$LABELED/$TOTAL"
    fi

    for f in init toybox; do
      lbl=$(getfattr -h -n security.selinux --only-values "$BIN_DIR/$f" 2>/dev/null || true)
      if [ -n "$lbl" ]; then
        log "    $f → $lbl"
      else
        fail "$f 无 SELinux 标签"
      fi
    done
  else
    fail "无法从 system.img 解出 /system/bin"
  fi
else
  fail "回读结果里没有 system.img"
fi

# ---------------------------------------------------------------------------
# 8. system_dlkm 一致性
#   注意：不假设 system_dlkm 里一定有 .ko。部分机型（如 HyperOS 底包）的
#   system_dlkm 只有 etc/ 这几个文件，模块全在 vendor_dlkm，这是合法的。
#   正确的不变量是：打包出来的内容必须与待打包源树一致。
# ---------------------------------------------------------------------------
log ""
log "--- 8. system_dlkm 与源树一致性 ---"
SDLKM="$TMP/unpack/system_dlkm.img"
SRC_SDLKM="work/coloros/system_dlkm"
if [ -f "$SDLKM" ]; then
  pass "system_dlkm 已打进 super（$(stat -c%s "$SDLKM") 字节）"
  mkdir -p "$TMP/sdlkm"
  if fsck.erofs --xattrs --extract="$TMP/sdlkm" "$SDLKM" >>"$REPORT" 2>&1; then
    packed_files=$(find "$TMP/sdlkm" -type f 2>/dev/null | wc -l)
    packed_ko=$(find "$TMP/sdlkm" -name '*.ko' 2>/dev/null | wc -l)
    if [ -d "$SRC_SDLKM" ]; then
      src_files=$(find "$SRC_SDLKM" -type f 2>/dev/null | wc -l)
      src_ko=$(find "$SRC_SDLKM" -name '*.ko' 2>/dev/null | wc -l)
      log "  回读文件数 $packed_files（.ko $packed_ko） / 源树 $src_files（.ko $src_ko）"
      if [ "$packed_files" -eq "$src_files" ]; then
        pass "system_dlkm 与源树文件数一致"
      else
        fail "system_dlkm 与源树不一致：$packed_files != $src_files"
      fi
      if [ "$src_files" -eq 0 ]; then
        fail "源树 work/coloros/system_dlkm 就是空的，需查合并阶段"
      elif [ "$packed_ko" -eq 0 ]; then
        log "  说明: 没有 .ko，底包 system_dlkm 本身只含 etc/，模块在 vendor_dlkm，属配置预期"
      fi
    else
      log "  源树不存在，跳过一致性比对（仅报告内容）"
      [ "$packed_files" -gt 0 ] && pass "system_dlkm 非空" || fail "system_dlkm 为空"
    fi
  else
    fail "system_dlkm 解包失败"
  fi
else
  fail "回读结果里没有 system_dlkm.img"
fi

# ---------------------------------------------------------------------------
# 9. SHA-256
# ---------------------------------------------------------------------------
log ""
log "--- 9. SHA-256 ---"
( cd "$OUT_DIR" && sha256sum ./*.img > super-sha256.txt 2>/dev/null || true )
cat "$OUT_DIR/super-sha256.txt" 2>/dev/null | tee -a "$REPORT"
if [ -s "$OUT_DIR/super-sha256.txt" ]; then
  pass "已生成 $OUT_DIR/super-sha256.txt"
else
  fail "SHA-256 清单生成失败"
fi

# ---------------------------------------------------------------------------
# 10. 汇总
# ---------------------------------------------------------------------------
log ""
log "================================================================"
if [ "$FAIL" = 0 ]; then
  log "自检结论: 全部通过"
  log "================================================================"
  rm -rf "$TMP"
  exit 0
else
  log "自检结论: 失败（${#FAILED_ITEMS[@]} 项）"
  for it in "${FAILED_ITEMS[@]}"; do log "  ✗ $it"; done
  log "================================================================"
  log "临时目录保留以便排查: $TMP"
  exit 1
fi
