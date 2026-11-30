#!/bin/bash
set -e
cd work

echo ">>> 删除 AVB"
# 用进程替换而不是管道：管道里 sed 失败时 set -e 会直接把脚本带走（上次就是死在这）
while IFS= read -r -d '' f; do
  if ! sed -i -E -e 's/,avb_keys=[^ ]*//g' -e 's/,avb=[^ ]*//g' -e 's/,verify[^ ]*//g' "$f" 2>/tmp/sed.err; then
    echo "    ! 跳过 $f: $(head -1 /tmp/sed.err 2>/dev/null)"
  fi
done < <(find coloros/ -name "fstab*" -type f -print0 2>/dev/null)
find coloros/ -name "vbmeta*" -delete 2>/dev/null || true

if [ "${PATCH_OPENID:-true}" = "true" ]; then
  SERIAL="${SERIAL_NO:-}"
  if [ -z "$SERIAL" ]; then
    SERIAL=$(grep -m1 'ro.serialno=' base/system/build.prop 2>/dev/null | cut -d= -f2 || true)
  fi
  if [ -n "$SERIAL" ]; then
    for prop in vendor.gsm.serial gsm.serial; do
      grep -q "^${prop}=" coloros/vendor/build.prop 2>/dev/null || echo "${prop}=${SERIAL}" >> coloros/vendor/build.prop
    done
  fi
fi

if [ -n "${PUNCH_HOLE_POSITION:-}" ]; then
  grep -q 'ro.oplus.display.screenhole.position' coloros/my_product/build.prop 2>/dev/null || \
    echo "ro.oplus.display.screenhole.position=${PUNCH_HOLE_POSITION}" >> coloros/my_product/build.prop
fi

if [ "${REPLACE_SELINUX:-false}" = "true" ]; then
  for dir in system/etc/selinux system_ext/etc/selinux product/etc/selinux vendor/etc/selinux; do
    if [ -d "base/$dir" ] && [ -d "coloros/$dir" ]; then
      rm -rf "coloros/$dir"
      cp -a "base/$dir" "coloros/$dir"
    fi
  done
fi

if [ "${PATCH_FIRST_API_LEVEL:-true}" = "true" ]; then
  BASE_API=$(grep -m1 'ro.product.first_api_level=' base/system/build.prop 2>/dev/null | cut -d= -f2)
  [ -n "$BASE_API" ] && grep -q 'ro.product.first_api_level=' coloros/system/build.prop 2>/dev/null || \
    echo "ro.product.first_api_level=${BASE_API}" >> coloros/system/build.prop
fi

if [ -d "../config/patches" ]; then
  # 注意：目录里只有 .gitkeep 时，glob 不展开，[ -f ] 返回 1，
  # 在 set -e 下会让整个脚本「无声」退出（就是卡了两轮的那个坑）
  shopt -s nullglob
  for p in ../config/patches/*.sh; do
    bash "$p" || echo "    ! 补丁失败: $p"
  done
  shopt -u nullglob
fi
exit 0