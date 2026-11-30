#!/bin/bash
set -e
cd work

echo ">>> 分区策略"

split_list() {
  local raw="$1"
  # 必须带结尾换行：printf '%s' 时最后一项无换行，while read 会因 EOF 返回非零而丢掉该项，
  # 导致 system_dlkm 未被替换、列表末项被静默忽略。
  printf '%s\n' "$raw" | tr ',' '\n' | tr -d ' []"'"'"'' | sed '/^$/d'
}

# ---------- 1. 用底包分区替换 donor 分区 ----------
if [ -n "${CFG_PARTITIONS_FROM_BASE:-}" ]; then
  while read -r p; do
    [ -z "$p" ] && continue
    if [ -d "base/$p" ] || [ -f "base/$p.img" ]; then
      echo "    用底包替换: $p"
      rm -rf "coloros/$p" "coloros/$p.img"
      if [ -d "base/$p" ]; then
        cp -a "base/$p" "coloros/$p"
      else
        cp -f "base/$p.img" "coloros/$p.img"
      fi
    else
      echo "    ! 底包没有 ${p}，跳过"
    fi
  done < <(split_list "$CFG_PARTITIONS_FROM_BASE")
fi

# ---------- 2. 排除分区（瘦身） ----------
if [ -n "${CFG_PARTITIONS_EXCLUDE:-}" ]; then
  while read -r p; do
    [ -z "$p" ] && continue
    sz=$(du -sm "coloros/$p" 2>/dev/null | cut -f1)
    if [ -d "coloros/$p" ] || [ -f "coloros/$p.img" ]; then
      echo "    排除分区: ${p}（${sz:-0} MB 目录体积）"
      if [ -d "coloros/$p" ]; then
        echo "      顶层内容: $(ls coloros/$p 2>/dev/null | tr '\n' ' ' | cut -c1-160)"
      fi
      rm -rf "coloros/$p" "coloros/$p.img"
    fi
  done < <(split_list "$CFG_PARTITIONS_EXCLUDE")
fi

# ---------- 3. 补齐底包的 uid/gid 表（取并集，不覆盖 donor 条目） ----------
merge_id_file() {
  local f="$1"
  [ -f "base/vendor/etc/$f" ] || return 0
  mkdir -p coloros/vendor/etc
  touch "coloros/vendor/etc/$f"
  awk -F: 'NR==FNR { seen[$1]=1; print; next } !($1 in seen) { print }' \
    "coloros/vendor/etc/$f" "base/vendor/etc/$f" > "coloros/vendor/etc/$f.new"
  mv "coloros/vendor/etc/$f.new" "coloros/vendor/etc/$f"
  echo "    合并 vendor/etc/$f"
}
merge_id_file group
merge_id_file passwd

if [ -d base/system_ext ] && [ ! -d coloros/system_ext ]; then
  echo ">>> ColorOS 缺 system_ext，使用底包"
  cp -a base/system_ext coloros/system_ext
fi

echo ">>> 待打包分区："
total=0
for d in coloros/*/; do
  n=$(basename "$d")
  case "$n" in output|verify|META-INF) continue ;; esac
  sz=$(du -sm "$d" 2>/dev/null | cut -f1)
  total=$((total + sz))
  printf "    %-16s %6s MB\n" "$n" "$sz"
done
echo "    目录合计 ${total} MB（压缩后约为 60%~75%）"

exit 0
