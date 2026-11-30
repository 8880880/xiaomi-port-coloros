#!/bin/bash
# 预检：在真正打包前，把所有会踩的坑一次性暴露出来
# 只读为主，不改产物；唯一会写的是「试打包」一个小分区
set +e
cd work

SUPER_SIZE="${SUPER_SIZE:-9663676416}"
REPORT=/tmp/preflight.txt
: > "$REPORT"
say() { echo "$@" | tee -a "$REPORT"; }
hr()  { say "------------------------------------------------------------"; }

hr
say "① 分区体积（决定能不能塞进 super）"
hr
total=0
for d in coloros/*/; do
  n=$(basename "$d")
  case "$n" in output|verify|META-INF) continue ;; esac
  sz=$(du -sm "$d" 2>/dev/null | cut -f1); total=$((total + sz))
  printf "  %-18s %6s MB\n" "$n" "$sz" | tee -a "$REPORT"
done
for f in coloros/*.img; do
  [ -f "$f" ] || continue
  n=$(basename "$f" .img)
  sz=$(du -sm "$f" | cut -f1); total=$((total + sz))
  printf "  %-18s %6s MB (原镜像未解包)\n" "$n" "$sz" | tee -a "$REPORT"
done
say "  ---- 合计 ${total} MB / super 上限 $((SUPER_SIZE / 1048576)) MB"
say "  预估压缩后（erofs+lz4，按 70%）约 $((total * 70 / 100)) MB"

hr
say "② 系统版本与 API level（Android 17 系统 + Android 16 vendor 是最大风险）"
hr
for f in base/system/build.prop coloros/system/build.prop base/vendor/build.prop coloros/vendor/build.prop; do
  [ -f "$f" ] || continue
  say "  [$f]"
  grep -E "^(ro.build.version.release|ro.build.version.sdk|ro.build.version.oplusrom|ro.system.build.version.release|ro.vendor.build.version.release|ro.board.api_level|ro.vendor.api_level|ro.product.first_api_level|ro.product.device|ro.product.vendor.device|ro.build.fingerprint)=" "$f" 2>/dev/null | sed 's/^/    /' | tee -a "$REPORT"
done

hr
say "③ fstab：ColorOS 需要的 my_* 分区在不在"
hr
for f in $(find coloros -name "fstab*" -type f 2>/dev/null); do
  say "  [$f]"
  grep -vE "^\s*#|^\s*$" "$f" 2>/dev/null | awk '{printf "    %-14s %-16s %s\n", $1, $2, $3}' | tee -a "$REPORT"
done
say "  ---- 底包（corot）侧 fstab："
for f in $(find base -name "fstab*" -type f 2>/dev/null); do
  say "  [$f]"
  grep -vE "^\s*#|^\s*$" "$f" 2>/dev/null | awk '{printf "    %-14s %-16s %s\n", $1, $2, $3}' | tee -a "$REPORT"
done

hr
say "④ SELinux 标签是否还在（非 root 解包最大的坑）"
hr
sample="coloros/system/bin/sh"
[ -e "$sample" ] || sample=$(find coloros -maxdepth 3 -name "*.apk" 2>/dev/null | head -1)
if command -v getfattr >/dev/null 2>&1; then
  say "  抽样: $sample"
  getfattr -m- -d "$sample" 2>&1 | head -5 | tee -a "$REPORT"
else
  say "  未安装 getfattr（apt install attr 后可查）"
  ls -Z "$sample" 2>/dev/null | tee -a "$REPORT"
fi

hr
say "⑤ 打包工具能力"
hr
say "  erofs-utils: $(mkfs.erofs -V 2>&1 | head -1)"
say "  fsck.erofs 支持 extract: $(fsck.erofs --help 2>&1 | grep -c -- '--extract')"
say "  mkfs.erofs 支持 all-root: $(mkfs.erofs --help 2>&1 | grep -c -- '--all-root')"
say "  lpmake: $(lpmake --help 2>&1 | head -1)"
say "  make_ext4fs: $(command -v make_ext4fs || echo 缺失)"
say "  payload-dumper-go: $(payload-dumper-go --version 2>&1 | head -1)"

hr
say "⑥ 试打包（挑一个最小的分区，验证参数链是否能跑通）"
hr
probe_dir=""
for d in coloros/*/; do
  n=$(basename "$d")
  case "$n" in output|verify|META-INF) continue ;; esac
  if [ -z "$probe_dir" ] || [ "$(du -sm "$d" | cut -f1)" -lt "$(du -sm "$probe_dir" | cut -f1)" ]; then
    probe_dir="$d"
  fi
done
if [ -n "$probe_dir" ]; then
  pn=$(basename "$probe_dir")
  say "  试打包 $pn"
  if mkfs.erofs --all-root -b 4096 -T 1230768000 -zlz4 --mount-point="/$pn" "/tmp/$pn.img" "$probe_dir" 2>&1 | tail -3 | tee -a "$REPORT"; then
    say "  ✓ mkfs.erofs 参数可用，产出 $(du -m "/tmp/$pn.img" 2>/dev/null | cut -f1) MB"
  else
    say "  ✗ mkfs.erofs 失败，参数需要调整（见上面输出）"
  fi
fi

hr
say "⑦ my_stock / odm 里到底是什么（决定下一轮怎么裁体积）"
hr
for p in my_stock odm; do
  [ -d "coloros/$p" ] || continue
  say "  coloros/$p 顶层体积 top 12:"
  du -sm coloros/$p/* 2>/dev/null | sort -rn | head -12 | awk '{printf "    %6s MB  %s\n", $1, $2}' | tee -a "$REPORT"
done

hr
say "⑧ 关键结论"
hr
say "  以上报告同时写到 $REPORT"

exit 0
