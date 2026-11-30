#!/bin/bash
set -e

BASE_URL=$1
COLOROS_ARG=$2
mkdir -p work/download
cd work/download

file_size() { stat -c%s "$1" 2>/dev/null || echo 0; }

# ============================================================
# 通用下载：支持 302 重定向 + 断点续传 + 签名过期后重新解析
# ============================================================
resolve_final() {
  local url="$1" loc
  loc=$(curl -sS -o /dev/null -w '%{redirect_url}' --max-time 90 -A "Mozilla/5.0" "$url" 2>/dev/null || true)
  if [ -n "$loc" ]; then printf '%s' "$loc"; else printf '%s' "$url"; fi
}

download_resumable() {
  local entry="$1" out="$2" min_bytes="${3:-0}"
  local part="${out}.part" attempt=0
  : > "$part"
  while [ "$attempt" -lt 40 ]; do
    attempt=$((attempt + 1))
    local final total have
    final=$(resolve_final "$entry")
    total=$(curl -sIL --max-time 90 -A "Mozilla/5.0" "$final" 2>/dev/null \
      | awk 'BEGIN{IGNORECASE=1} /^content-length:/{gsub("\r","",$2); v=$2} END{print v}' | tr -dc '0-9')
    have=$(file_size "$part")
    echo ">>> [第 ${attempt} 次] 已下载 $(( have / 1048576 )) MiB / 远端 $(( ${total:-0} / 1048576 )) MiB"
    if [ -n "$total" ] && [ "$have" -ge "$total" ]; then
      mv -f "$part" "$out"
      echo ">>> 下载完成: $out ($(( $(file_size "$out") / 1048576 )) MiB)"
      return 0
    fi
    if curl -fL --retry 2 --retry-delay 3 --connect-timeout 30 \
        --speed-time 180 --speed-limit 30000 \
        -C - -o "$part" "$final"; then
      have=$(file_size "$part")
      if { [ -n "$total" ] && [ "$have" -ge "$total" ]; } || [ "$have" -ge "$min_bytes" ]; then
        mv -f "$part" "$out"
        echo ">>> 下载完成: $out ($(( have / 1048576 )) MiB)"
        return 0
      fi
      echo ">>> 文件大小不足，重试"
    fi
    sleep 5
  done
  echo ">>> 错误: 多次重试后仍未下载完成 ($entry)"
  return 1
}

# ============================================================
# OPPO 官方 OTA 查询（oplus-updater）
# ============================================================
resolve_oplus_url() {
  local spec="$1"
  local model="${spec#oplus:}"
  local ota_ver=""
  if [[ "$model" == *:* ]]; then
    ota_ver="${model#*:}"
    model="${model%%:*}"
  fi

  local candidates=()
  if [ -n "$ota_ver" ]; then
    candidates+=("$ota_ver")
  else
    # OPPO ColorOS 的 ota_version 前缀是 11（自 ColorOS 12 起固定），不是 Android 版本号
    candidates+=(
      "${model}_11.A.00_0000_000000000000"
      "${model}_11.C.00_0000_000000000000"
      "${model}_11.F.00_0000_000000000000"
      "${model}_16.A.00_0000_000000000000"
      "${model}_15.A.00_0000_000000000000"
    )
  fi

  for ver in "${candidates[@]}"; do
    for mode in 0 1; do
      echo ">>> 查询 Oplus OTA: model=$model ota=$ver mode=$mode" >&2
      local raw url
      raw=$(oplus-updater --model="$model" --region=CN --mode="$mode" --ota-version="$ver" 2>/dev/null || true)
      url=$(printf '%s\n' "$raw" | sed 's/\x1b\[[0-9;]*m//g' | python3 -c '
import sys, json
text = sys.stdin.read()
start = text.find("{")
if start == -1:
    sys.exit(0)
try:
    data = json.loads(text[start:])
except Exception:
    sys.exit(0)
def find_url(obj):
    if isinstance(obj, dict):
        for k in ("url", "down_url", "downloadUrl"):
            v = obj.get(k)
            if isinstance(v, str) and v.startswith("http"):
                return v
        for v in obj.values():
            res = find_url(v)
            if res:
                return res
    elif isinstance(obj, list):
        for item in obj:
            res = find_url(item)
            if res:
                return res
    return ""
print(find_url(data))
')
      if [ -n "$url" ]; then
        echo "$url"
        return 0
      fi
    done
  done
  return 1
}

echo ">>> 下载底包"
aria2c -x16 -s16 --file-allocation=none --retry-wait=5 -m 0 "$BASE_URL" -o base.zip \
  || download_resumable "$BASE_URL" base.zip 1000000000

echo ">>> 下载 ColorOS 包"
if [[ "$COLOROS_ARG" == oplus:* ]]; then
  COLOROS_URL=$(resolve_oplus_url "$COLOROS_ARG") || COLOROS_URL=""
  if [ -z "$COLOROS_URL" ]; then
    echo ">>> 错误: 无法从 OPPO 服务器获取 $COLOROS_ARG 的 OTA 下载链接"
    exit 1
  fi
  echo ">>> 已获取动态直链，开始下载..."
  download_resumable "$COLOROS_URL" coloros.zip 5000000000
elif [[ "$COLOROS_ARG" == *"download-handler.php"* ]]; then
  echo ">>> 检测到中转型链接，使用可续传下载（签名会定期刷新）"
  download_resumable "$COLOROS_ARG" coloros.zip 5000000000
else
  aria2c -x16 -s16 --file-allocation=none --retry-wait=5 -m 0 --user-agent="Mozilla/5.0" \
      "$COLOROS_ARG" -o coloros.zip \
    || download_resumable "$COLOROS_ARG" coloros.zip 5000000000
fi

echo ">>> 下载结果"
ls -lh
echo ">>> 剩余磁盘"
df -h .
