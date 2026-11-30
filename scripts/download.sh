#!/bin/bash
set -e
BASE_URL=$1
COLOROS_ARG=$2
mkdir -p work/download
cd work/download

echo ">>> 下载底包"
aria2c -x16 -s16 --file-allocation=none "$BASE_URL" -o base.zip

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
    # Android 版本候选：17.x（ColorOS 17/Find X10）、16.x（X8）、15.x、14.x
    candidates+=(
      "${model}_17.A.00_0000_000000000000"
      "${model}_17.C.00_0000_000000000000"
      "${model}_17.F.00_0000_000000000000"
      "${model}_16.A.00_0000_000000000000"
      "${model}_16.C.00_0000_000000000000"
      "${model}_16.F.00_0000_000000000000"
      "${model}_15.A.00_0000_000000000000"
      "${model}_15.C.00_0000_000000000000"
      "${model}_14.A.00_0000_000000000000"
      "${model}_14.C.00_0000_000000000000"
    )
  fi

  for ver in "${candidates[@]}"; do
    for mode in 0 1; do
      echo ">>> 查询 Oplus OTA: model=$model ota=$ver mode=$mode" >&2
      local raw
      raw=$(oplus-updater --model="$model" --region=CN --mode="$mode" "$ver" 2>/dev/null || true)
      local url
      url=$(printf '%s\n' "$raw" | sed 's/\x1b\[[0-9;]*m//g' | python3 -c '
import sys, json, re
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

echo ">>> 下载 ColorOS 包"
if [[ "$COLOROS_ARG" == oplus:* ]]; then
  COLOROS_URL=$(resolve_oplus_url "$COLOROS_ARG")
  if [ -z "$COLOROS_URL" ]; then
    echo ">>> 错误: 无法从 OPPO 服务器获取 $COLOROS_ARG 的 OTA 下载链接"
    exit 1
  fi
  echo ">>> 已获取动态直链，开始下载..."
  aria2c -x16 -s16 --file-allocation=none --user-agent="Dalvik/2.1.0" "$COLOROS_URL" -o coloros.zip \
    || curl -fL -A "Dalvik/2.1.0" "$COLOROS_URL" -o coloros.zip
else
  aria2c -x16 -s16 --file-allocation=none "$COLOROS_ARG" -o coloros.zip
fi

ls -lh
