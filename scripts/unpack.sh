#!/bin/bash
set -e
cd work

report() {
  echo ">>> 磁盘剩余: $(df -h . | awk 'NR==2 {print $4}')"
}

extract_tree() {
  local img="$1" part="$2" mnt=".mnt_${part}"
  rm -rf "$part"
  # --xattrs 必须显式给：fsck.erofs 只有在 check_decomp && dump_xattrs 同时为真时
  # 才会调用 erofs_sys_lsetxattr 写回扩展属性；--extract 只置 check_decomp，
  # dump_xattrs 默认 false（erofs-utils 1.9.4 fsck/main.c:182,481,1086）。
  # 缺这个参数时，即使 root 解包也拿不到 security.selinux，产物是无标签文件树。
  if fsck.erofs --xattrs --extract="$part" "$img" >/dev/null 2>&1; then
    return 0
  fi
  rm -rf "$part"
  mkdir -p "$mnt"
  if sudo mount -o loop,ro "$img" "$mnt" 2>/dev/null; then
    mkdir -p "$part"
    cp -a "$mnt/." "$part" 2>/dev/null || true
    sudo umount "$mnt" 2>/dev/null || true
    rmdir "$mnt" 2>/dev/null || true
    if [ -n "$(ls -A "$part" 2>/dev/null)" ]; then
      return 0
    fi
  fi
  rmdir "$mnt" 2>/dev/null || true
  return 1
}

unpack_rom() {
  local name=$1
  local zip="../download/$name.zip"
  mkdir -p "$name"
  pushd "$name" >/dev/null

  echo ">>> [$name] 解压 zip"
  unzip -o -q "$zip"
  rm -f "$zip"

  if [ -f payload.bin ]; then
    echo ">>> [$name] 解析 payload.bin"
    payload-dumper-go -o . payload.bin
    rm -f payload.bin payload_properties.txt care_map.pb
  fi

  if [ -f super.img ]; then
    echo ">>> [$name] 展开 super.img"
    simg2img super.img super.raw.img
    rm -f super.img
    lpunpack super.raw.img .
    rm -f super.raw.img
  fi

  echo ">>> [$name] 镜像清单"
  ls -lS *.img 2>/dev/null | head -40 || true
  report

  echo ">>> [$name] 展开文件树"
  for img in *.img; do
    [ -f "$img" ] || continue
    part="${img%.img}"
    case "$part" in
      vbmeta*|boot|init_boot|vendor_boot|dtbo|recovery|super_empty|super) continue ;;
    esac
    if extract_tree "$img" "$part"; then
      rm -f "$img"
      echo "    ✓ $part"
    else
      rm -rf "$part"
      echo "    ✗ ${part}（保留原镜像，打包时原样带入）"
    fi
  done

  popd >/dev/null
  report
}

unpack_rom base
unpack_rom coloros

echo ">>> 解包完成"
ls -la base/ | head -30
ls -la coloros/ | head -40
report
