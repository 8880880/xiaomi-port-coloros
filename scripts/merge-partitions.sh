#!/bin/bash
set -e
cd work

echo ">>> 分区合并 / 补文件"

# 注意：ColorOS 的 my_* 分区必须保持独立，fstab 是按分区名挂载的。
# 上游脚本曾把它们合并成 merged_my，结果会打成 lpmake 里的无效分区，已在本次修正中移除。

merge_id_file() {
  local f="$1"
  [ -f "base/vendor/etc/$f" ] || return 0
  mkdir -p coloros/vendor/etc
  touch "coloros/vendor/etc/$f"
  # 保留 ColorOS 原有条目，只追加底包里没有的（覆盖会丢 ColorOS HAL 需要的组）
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
echo "    目录合计 ${total} MB（压缩后会更小）"
