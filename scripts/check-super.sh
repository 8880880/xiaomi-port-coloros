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

# corot 是 vAB（3 metadata slots），逻辑分区名必须带 _a/_b 槽位后缀。
# 早期版本这里写的是无后缀的 system/system_ext/...，那是 donor 机（A-only）的形状，
# 正是它让 2026-11-30 那版「37 个无后缀分区」的产物被判通过。
for required in system_a system_ext_a product_a vendor_a odm_a system_dlkm_a vendor_dlkm_a; do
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

# 逻辑分区名 -> 实际分区名。
# corot 是 vAB，正确产物里叫 system_a / system_dlkm_a；早期 donor 形状的产物是无后缀的。
# 下游回读必须按实际名字取，否则「布局改对了反而自检失败」，会逼人把命名改回去。
resolve_part() {
  local base="$1" cand
  for cand in "${base}_a" "$base"; do
    if printf '%s\n' "${PARTS[@]}" | grep -qx "$cand"; then
      printf '%s' "$cand"
      return 0
    fi
  done
  return 1
}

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
# 2.5 布局一致性硬门禁（对照目标机真实分区表）
#
# 这一节专门堵 2026-11-30 那次事故：产物 37 个分区 / 全部无槽位后缀 / 2 slots，
# 而 corot 是 18 个分区 / _a _b / 3 slots，自检却判「全部通过」。
# 根因是当时的期望值本身取自 donor 机（「分区数 >=8」「存在名为 system 的分区」），
# 相当于用 donor 的尺子量 donor，布局再错也量得出来。
# 现在改为对照 scripts/expected-layout-corot.txt —— 该表取自目标机 super 热备实测。
# 缺基准表直接判失败：不做「跳过即通过」的妥协，那正是事故的成因。
# ---------------------------------------------------------------------------
log ""
log ""
log "--- 2.5 布局一致性门禁 ---"
EXPECTED_LAYOUT="${EXPECTED_LAYOUT:-scripts/expected-layout-corot.txt}"
# 工作目录不是仓库根时（例如从别处调用），退回到脚本自身所在目录找基准表
if [ ! -f "$EXPECTED_LAYOUT" ]; then
  _lg_cand="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)/expected-layout-corot.txt"
  if [ -f "$_lg_cand" ]; then EXPECTED_LAYOUT="$_lg_cand"; fi
fi
EXTRA_ALLOW="${EXTRA_ALLOW:-my_product}"
LG_TMP=$(mktemp -d /tmp/layoutgate.XXXXXX)

# 基准表与实测表都落成「name<TAB>sectors」两份纯文本，比对交给 awk。
# 刻意不用 bash 关联数组：macOS 自带 bash 3.2 没有 declare -A，会连本机都跑不起来，
# 而这一节恰恰需要能在本机做回归测试。
EXP_SLOTS=""
EXP_DEV_SECTORS=""
: > "$LG_TMP/exp.tsv"
if [ -f "$EXPECTED_LAYOUT" ]; then
  EXP_SLOTS=$(sed -n 's/^metadata_slots=//p' "$EXPECTED_LAYOUT" | head -1)
  EXP_DEV_SECTORS=$(sed -n 's/^device_sectors=//p' "$EXPECTED_LAYOUT" | head -1)
  awk '!/^#/ && NF >= 3 && $1 !~ /^metadata_/ {print $1 "\t" $3}' "$EXPECTED_LAYOUT" > "$LG_TMP/exp.tsv"
fi
EXP_COUNT=$(wc -l < "$LG_TMP/exp.tsv" | tr -d ' ')

awk '
  /^[[:space:]]+Name:[[:space:]]/          { if (name != "") print name "\t" tot; name=$2; tot=0; next }
  /^[[:space:]]+[0-9]+ \.\. [0-9]+ linear/ { tot += ($3 - $1) + 1 }
  END                                      { if (name != "") print name "\t" tot }
' "$OUT_DIR/parts_section.txt" > "$LG_TMP/act.tsv"
ACT_COUNT=$(wc -l < "$LG_TMP/act.tsv" | tr -d ' ')

# (a) 基准表必须存在，且 metadata_slots 必须与目标机一致
if [ "$EXP_COUNT" -eq 0 ]; then
  fail "布局基准表缺失或为空：${EXPECTED_LAYOUT}（无基准不得判通过）"
else
  log "  基准表: ${EXPECTED_LAYOUT}（$EXP_COUNT 个槽位，metadata_slots=${EXP_SLOTS:-未知}）；实测 $ACT_COUNT 个分区"
  ACT_SLOTS=$(grep -m1 '^Metadata slot count:' "$OUT_DIR/lpdump.txt" 2>/dev/null | sed 's/.*: //')
  if [ -z "${ACT_SLOTS:-}" ] || [ -z "$EXP_SLOTS" ]; then
    fail "读不到 metadata slot count，无法比对槽位数"
  elif [ "$ACT_SLOTS" = "$EXP_SLOTS" ]; then
    pass "metadata_slots = ${ACT_SLOTS}（与目标机一致）"
  else
    fail "metadata_slots = ${ACT_SLOTS}，目标机为 ${EXP_SLOTS}（写进去会把 vAB 降级成 A-only）"
  fi
fi

# (b) 槽位后缀：vAB 机型每个逻辑分区都必须带 _a/_b
NO_SUFFIX_N=$(awk -F'\t' '$1 !~ /_a$/ && $1 !~ /_b$/' "$LG_TMP/act.tsv" | wc -l | tr -d ' ')
NO_SUFFIX=$(awk -F'\t' '$1 !~ /_a$/ && $1 !~ /_b$/ {print $1}' "$LG_TMP/act.tsv" | sort | tr '\n' ' ')
if [ "$NO_SUFFIX_N" -eq 0 ]; then
  pass "全部 $ACT_COUNT 个分区均带 _a/_b 槽位后缀"
else
  fail "$NO_SUFFIX_N 个分区缺槽位后缀（donor 布局特征）：$NO_SUFFIX"
fi

# (c) 基准表里每个非空分区都必须存在（空槽位 _b 不要求出现）
MISSING=$(awk -F'\t' '
  NR==FNR { if ($2+0 > 0) need[$1]=1; next }
  { seen[$1]=1 }
  END { for (n in need) if (!(n in seen)) print n }
' "$LG_TMP/exp.tsv" "$LG_TMP/act.tsv" | sort | tr '\n' ' ')
MISSING_N=$(echo "$MISSING" | wc -w | tr -d ' ')
if [ "$EXP_COUNT" -gt 0 ] && [ "$MISSING_N" -eq 0 ]; then
  pass "基准表内所有非空分区均存在"
elif [ "$MISSING_N" -gt 0 ]; then
  fail "缺 $MISSING_N 个基准分区：$MISSING"
fi

# (d) 白名单外的多余分区（donor 带进来的 lk / preloader_raw / modem / tee 等在这里被拦住）
UNKNOWN=$(awk -F'\t' -v allow=" $EXTRA_ALLOW " '
  NR==FNR { base[$1]=1; next }
  {
    n=$1; b=n; sub(/_a$/, "", b); sub(/_b$/, "", b)
    if (!(n in base) && index(allow, " " b " ") == 0) print n
  }
' "$LG_TMP/exp.tsv" "$LG_TMP/act.tsv" | sort | tr '\n' ' ')
UNKNOWN_N=$(echo "$UNKNOWN" | wc -w | tr -d ' ')
if [ "$UNKNOWN_N" -eq 0 ]; then
  pass "无多余分区（白名单：${EXTRA_ALLOW}）"
else
  fail "$UNKNOWN_N 个分区不在基准表也不在白名单：$UNKNOWN"
fi

# (e) 必须按字节搬运的分区，扇区数要一模一样——
#     重打包会让 erofs 膨胀约 1.6%，吃掉尾部本就只剩 101.7 MiB 的余量。
#     system_dlkm_a 不在其中：它被有意替换成底包空壳（4096 B），尺寸必然缩水。
for name in vendor_a odm_a vendor_dlkm_a mi_ext_a; do
  exp=$(awk -F'\t' -v n="$name" '$1 == n {print $2}' "$LG_TMP/exp.tsv")
  act=$(awk -F'\t' -v n="$name" '$1 == n {print $2}' "$LG_TMP/act.tsv")
  [ -z "$exp" ] && continue
  if [ -z "$act" ]; then
    fail "$name 缺失，无法校验尺寸"
  elif [ "$exp" = "$act" ]; then
    pass "$name 扇区数一致（${act}，未被重打包）"
  else
    fail "$name 扇区数 $act != 基准 ${exp}（疑似被重打包）"
  fi
done

# (f) 槽位 b 应当为空（corot 当前只跑 slot a；填了不一定是错，但必须显式看见）
FILLED_B=$(awk -F'\t' '$1 ~ /_b$/ && $2+0 > 0 {print $1}' "$LG_TMP/act.tsv" | sort | tr '\n' ' ')
if [ -z "$FILLED_B" ]; then
  log "  槽位 b 全为空（符合当前单槽使用状态）"
else
  log "  [NOTE] 槽位 b 非空：${FILLED_B}（若是有意做双槽请忽略）"
fi

# (g) 容量账：所有 _a 分区扇区数之和不得超过设备扇区数
TOTAL_A=$(awk -F'\t' '$1 ~ /_a$/ {s += $2} END {print s+0}' "$LG_TMP/act.tsv")
case "${EXP_DEV_SECTORS:-}" in
  ''|*[!0-9]*) : ;;
  *)
    # TOTAL_A=0 说明一个 _a 分区都没有。以前这里会算成「0 扇区，未超限 → PASS」，
    # 属于典型的空话通过，正好掩盖了 donor 布局这个致命的错。
    if [ "$TOTAL_A" -eq 0 ]; then
      fail "看不到任何 _a 分区，容量账无从校验（布局已偏离目标机）"
    elif [ "$TOTAL_A" -le "$EXP_DEV_SECTORS" ]; then
      pass "槽位 a 总占用 $TOTAL_A / $EXP_DEV_SECTORS 扇区（余 $(( (EXP_DEV_SECTORS - TOTAL_A) * 512 / 1048576 )) MiB）"
    else
      fail "槽位 a 总占用 $TOTAL_A 超出设备 $EXP_DEV_SECTORS 扇区"
    fi
    ;;
esac

# (h) 逐分区尺寸对照表，写进报告便于人工复核
if [ "$EXP_COUNT" -gt 0 ]; then
  log "  逐分区尺寸对照（基准 vs 实测，单位扇区；= 相同 / ≠ 不同）："
  awk -F'\t' '
    NR==FNR { e[$1]=$2; ord[++k]=$1; next }
    { a[$1]=$2 }
    END {
      for (i = 1; i <= k; i++) {
        n = ord[i]; av = (n in a) ? a[n] : "—"
        mark = (av == e[n]) ? "=" : "≠"
        printf "    %-16s %12s %12s %s\n", n, e[n], av, mark
      }
    }
  ' "$LG_TMP/exp.tsv" "$LG_TMP/act.tsv" > "$LG_TMP/table.txt"
  while read -r line; do log "$line"; done < "$LG_TMP/table.txt"
fi

rm -rf "$LG_TMP"

# ---------------------------------------------------------------------------
# 3. lpunpack 回读
# ---------------------------------------------------------------------------
log ""
log "--- 3. lpunpack 回读逻辑分区 ---"
TMP=$(mktemp -d /tmp/superchk.XXXXXX)
mkdir -p "$TMP/unpack"
UNPACK_OK=0
SYS_PART=$(resolve_part system || true)
SDLKM_PART=$(resolve_part system_dlkm || true)
log "  回读目标: system=${SYS_PART:-<未找到>} system_dlkm=${SDLKM_PART:-<未找到>}"
if [ -n "${SYS_PART:-}" ] && [ -n "${SDLKM_PART:-}" ]; then
  if lpunpack --partition="$SYS_PART" --partition="$SDLKM_PART" "$SUPER_IMG" "$TMP/unpack" >>"$REPORT" 2>&1; then
    UNPACK_OK=1
  fi
fi
if [ "$UNPACK_OK" != 1 ]; then
  if lpunpack "$SUPER_IMG" "$TMP/unpack" >>"$REPORT" 2>&1; then
    UNPACK_OK=1
  fi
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
SYS_IMG="$TMP/unpack/${SYS_PART:-system}.img"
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
    fail "无法从 ${SYS_PART:-system} 解出 /system/bin"
  fi
else
  fail "回读结果里没有 ${SYS_PART:-system}.img"
fi

# ---------------------------------------------------------------------------
# 8. system_dlkm 一致性
#   注意：不假设 system_dlkm 里一定有 .ko。部分机型（如 HyperOS 底包）的
#   system_dlkm 只有 etc/ 这几个文件，模块全在 vendor_dlkm，这是合法的。
#   正确的不变量是：打包出来的内容必须与待打包源树一致。
# ---------------------------------------------------------------------------
log ""
log "--- 8. system_dlkm 与源树一致性 ---"
SDLKM="$TMP/unpack/${SDLKM_PART:-system_dlkm}.img"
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
  fail "回读结果里没有 ${SDLKM_PART:-system_dlkm}.img"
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
  # 「自检通过」只代表字节与布局都符合预期，不代表能开机。
  # 结论文字必须守住这条边界，别让下游把自检绿灯误读成产物可用。
  log "自检结论: 全部通过（含布局一致性对照 ${EXPECTED_LAYOUT}）"
  log "注意: 本结论仅覆盖「内容完整 + 布局匹配」，不代表可启动。启动验证属 M3，另计。"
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
