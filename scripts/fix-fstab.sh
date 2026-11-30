#!/bin/bash
set -e
cd work

echo ">>> 修复 fstab"
while IFS= read -r -d '' f; do
  if ! sed -i -E -e 's/,avb_keys=[^ ]*//g' -e 's/,avb=[^ ]*//g' -e 's/,verify[^ ]*//g' -e 's/,forceencrypt=[^ ]*//g' "$f" 2>/tmp/sed.err; then
    echo "    ! 跳过 $f: $(head -1 /tmp/sed.err 2>/dev/null)"
  fi
done < <(find coloros/ -name "fstab*" -type f -print0 2>/dev/null)

find coloros/ -name "vbmeta*" -delete 2>/dev/null || true

# 打印最终 fstab，便于确认 ColorOS 需要的 my_* 分区是否在里面
echo ">>> 当前 fstab 里的 logical 分区："
for f in $(find coloros/ -name "fstab*" -type f 2>/dev/null); do
  echo "  [$f]"
  grep -E "^(system|system_ext|product|vendor|odm|my_[a-z]+)" "$f" 2>/dev/null | awk '{print "    "$1}' | sort -u
done

exit 0
