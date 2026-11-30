#!/bin/bash
# ============================================================================
# verify-merge.sh —— 合并分区后的来源与排除校验
# 需 root（分区树根目录可能是 0700）
# ============================================================================
set -uo pipefail

FAIL=0
ok()  { echo "  [OK] $*"; }
bad() { echo "  [!!] $*"; FAIL=1; }

manifest() { ( cd "$1" && find . -type f -print0 | sort -z | xargs -0 sha256sum 2>/dev/null | sha256sum | cut -d' ' -f1 ); }

echo "=== 1. split_list 命中数 ==="
HITS=$(grep -c "用底包替换" work/merge.log 2>/dev/null || true)
echo "  用底包替换: ${HITS:-0} 个"
[ "${HITS:-0}" -eq 5 ] && ok "5 个 from_base 分区全部命中" || bad "期望 5 个，实际 ${HITS:-0} 个"

echo ""
echo "=== 2. system_dlkm 来源 ==="
if [ -d work/coloros/system_dlkm ] && [ -d work/base/system_dlkm ]; then
  CUR=$(manifest work/coloros/system_dlkm)
  BASE=$(manifest work/base/system_dlkm)
  PRE=$(cut -d' ' -f1 work/pre_merge_system_dlkm.sha 2>/dev/null)
  echo "  现在  : $CUR"
  echo "  底包  : $BASE"
  echo "  合并前: $PRE"
  [ "$CUR" = "$BASE" ] && ok "与底包逐字节一致" || bad "与底包不一致"
  [ "$CUR" != "$PRE" ] && ok "与合并前不同（替换生效）" || bad "与合并前相同（没替换）"
else
  bad "system_dlkm 目录缺失"
fi

echo ""
echo "=== 3. vendor / odm 来源 ==="
for p in vendor odm; do
  if [ -d "work/coloros/$p" ] && [ -d "work/base/$p" ]; then
    n1=$(find "work/coloros/$p" -type f 2>/dev/null | wc -l)
    n2=$(find "work/base/$p" -type f 2>/dev/null | wc -l)
    echo "  $p 文件数 现在/底包 = $n1 / $n2"
    [ "$n1" -eq "$n2" ] && [ "$n1" -gt 0 ] && ok "$p 文件数与底包一致" || bad "$p 文件数与底包不一致"
  else
    bad "$p 目录缺失"
  fi

  a="work/coloros/$p/build.prop"
  b="work/base/$p/build.prop"
  if [ -f "$a" ] && [ -f "$b" ]; then
    cmp -s "$a" "$b" && ok "$p/build.prop 与底包一致" || bad "$p/build.prop 与底包不同"
  else
    echo "  - $p/build.prop 缺失，跳过比对"
  fi
done

echo ""
echo "=== 4. 排除项 ==="
if [ -e work/coloros/mcf_ota ] || [ -e work/coloros/mcf_ota.img ]; then
  bad "mcf_ota 仍在待打包目录"
else
  ok "mcf_ota 已剔除"
fi
for p in my_stock my_bigball my_engineering my_region; do
  if [ -e "work/coloros/$p" ] || [ -e "work/coloros/$p.img" ]; then
    bad "$p 未被排除"
  else
    ok "$p 已剔除"
  fi
done

echo ""
echo "=== 5. 待打包分区 ==="
du -sm work/coloros/*/ 2>/dev/null | sort -rn | head -20 || true

echo ""
if [ "$FAIL" -eq 0 ]; then
  echo "合并校验结论: 通过"
  exit 0
else
  echo "合并校验结论: 失败"
  exit 1
fi
