#!/bin/bash
set -e
cd work

PACK_MODE="${PACK_MODE:-zip}"
SUPER_SIZE="${SUPER_SIZE:-8589934592}"
OUT=output
mkdir -p "$OUT"
KERNEL_HAS_EROFS="${KERNEL_HAS_EROFS:-true}"
KERNEL_HAS_EROFS_LZ4="${KERNEL_HAS_EROFS_LZ4:-true}"

# 命名参数：优先 CFG_，其次直接变量，最后默认值
DEVICE="${CFG_DEVICE_MODEL:-${DEVICE_MODEL:-cannon}}"
SYSTEM_NAME="${CFG_DEVICE_SYSTEM_NAME:-${SYSTEM_NAME:-ColorOS}}"
ANDROID_VER="${ANDROID_VER:-17}"
ANDROID_TAG="A${ANDROID_VER}"
DATE_TAG=$(date +%y%m%d)

build_one() {
  local name="$1"
  # erofs-utils 1.4（Ubuntu 22.04 自带）：支持 -zlz4 / --all-root / -T，
  # 但不支持 -b 和 --mount-point。参数按「新版本→老版本」降级尝试。
  if [ "$KERNEL_HAS_EROFS_LZ4" = "true" ]; then
    mkfs.erofs -zlz4 --all-root -T 1230768000 --mount-point="/$name" "$name.img" "$name" 2>/tmp/mkfs.err && return 0
    mkfs.erofs -zlz4 --all-root -T 1230768000 "$name.img" "$name" 2>>/tmp/mkfs.err && return 0
    mkfs.erofs -zlz4 -T 1230768000 "$name.img" "$name" 2>>/tmp/mkfs.err && return 0
  else
    mkfs.erofs --all-root -T 1230768000 --mount-point="/$name" "$name.img" "$name" 2>/tmp/mkfs.err && return 0
    mkfs.erofs --all-root -T 1230768000 "$name.img" "$name" 2>>/tmp/mkfs.err && return 0
    mkfs.erofs -T 1230768000 "$name.img" "$name" 2>>/tmp/mkfs.err && return 0
  fi
  return 1
}

pack_partitions() {
  cd coloros
  for dir in */; do
    name="${dir%/}"
    case "$name" in output|verify|META-INF|.mnt_*) continue ;; esac
    [ -d "$name" ] || continue
    [ -f "$name.img" ] && continue
    echo ">>> 打包 $name"
    if [ "$KERNEL_HAS_EROFS" = "true" ] && build_one "$name"; then
      ls -lh "$name.img"
      continue
    fi
    echo "    erofs 打包失败，回退 ext4"
    head -3 /tmp/mkfs.err 2>/dev/null || true
    if command -v make_ext4fs >/dev/null 2>&1; then
      SIZE_MB=$(($(du -sk "$name" | cut -f1) / 1024 + 100))
      make_ext4fs -s -l "${SIZE_MB}M" -a "/$name" "$name.img" "$name"
    else
      echo "    ! 没有可用的打包工具，跳过 $name"
      return 1
    fi
  done
  cd ..
}

build_zip() {
  cd "$OUT"
  mkdir -p META-INF/com/google/android
  cat > META-INF/com/google/android/updater-script << 'EOFS'
ui_print("========================================");
ui_print("ColorOS Port");
ui_print("========================================");
package_extract_dir("system", "/system");
package_extract_dir("vendor", "/vendor");
package_extract_dir("my_product", "/my_product");
package_extract_dir("my_stock", "/my_stock");
ui_print("Done!");
EOFS
  cat > META-INF/com/google/android/update-binary << 'EOFB'
#!/sbin/sh
OUTFD=$2
ZIPFILE=$3
unzip -o "$ZIPFILE" 'META-INF/com/google/android/updater-script' -d /tmp > /dev/null
. /tmp/META-INF/com/google/android/updater-script
EOFB
  chmod +x META-INF/com/google/android/update-binary
  cp ../coloros/*.img . 2>/dev/null || true

  ZIP_NAME="${DEVICE}-${SYSTEM_NAME}-${ANDROID_TAG}-${DATE_TAG}.zip"
  zip -r "$ZIP_NAME" META-INF/ *.img 2>/dev/null
  echo ">>> 卡刷包: $OUT/$ZIP_NAME"
  cd ..
}

build_super() {
  PARTITIONS=()
  total=0
  echo ">>> 分区镜像清单"
  for img in coloros/*.img; do
    [ -f "$img" ] || continue
    name=$(basename "$img" .img)
    case "$name" in super|vbmeta|vbmeta_system|vbmeta_vendor|boot|init_boot|vendor_boot|dtbo) continue ;; esac
    size=$(stat -c%s "$img")
    total=$((total + size))
    printf "    %-16s %8s MB\n" "$name" "$((size / 1048576))"
    PARTITIONS+=("$name:$size")
  done
  echo ">>> 镜像合计 $((total / 1048576)) MB / super 上限 $((SUPER_SIZE / 1048576)) MB"
  if [ "$total" -gt "$SUPER_SIZE" ]; then
    echo ">>> 错误: 分区合计超过 super 分区大小，lpmake 会失败。"
    echo "    请增加 debloat 项，或减少纳入的分区。"
    exit 1
  fi

  # super 头部元数据占 4MB，group 可用空间必须扣掉，否则 lpmake 报 not enough space
  GROUP_SIZE=$((SUPER_SIZE - 4194304))

  LPM_ARGS=(
    --device-size="$SUPER_SIZE"
    --metadata-size=65536
    --metadata-slots=2
    --block-size=4096
    --group=main:"$GROUP_SIZE"
    --output="$OUT/${DEVICE}-${SYSTEM_NAME}-${ANDROID_TAG}-${DATE_TAG}-super.img"
  )
  for item in "${PARTITIONS[@]}"; do
    name="${item%%:*}"
    size="${item##*:}"
    LPM_ARGS+=(--partition="$name:readonly:$size:main")
    LPM_ARGS+=(--image="$name=coloros/$name.img")
  done
  lpmake "${LPM_ARGS[@]}"
  ls -lh "$OUT"/*super.img
  echo ">>> super.img: $OUT/${DEVICE}-${SYSTEM_NAME}-${ANDROID_TAG}-${DATE_TAG}-super.img"
}

pack_partitions

if [ -f "coloros/system.img" ]; then
  IMG_NAME="${DEVICE}-${SYSTEM_NAME}-${ANDROID_TAG}-${DATE_TAG}-system.img"
  cp "coloros/system.img" "$OUT/$IMG_NAME"
  echo ">>> 系统镜像: $OUT/$IMG_NAME"
fi

case "$PACK_MODE" in
  zip)   build_zip ;;
  super) build_super ;;
  both)  build_zip; build_super ;;
esac

echo ">>> 产物"
ls -lh "$OUT"
df -h .
