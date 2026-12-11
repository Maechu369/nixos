#!/usr/bin/env bash
# basalt pack の設定候補を、llama-swap を止めずに測る tuner。
#
#   ./basalt-tune.sh [max-running|baseline] [vram-reserve-mib] [max-context] [decode数]
#   例) ./basalt-tune.sh 4 300 131072          # 300 token 通常測定
#       ./basalt-tune.sh baseline 300 131072 3000  # 3000 token 長時間 decode
#
#   追加: RAM_RESERVE_MIB=512 ./basalt-tune.sh ...  # engine の ram-reserve を変える
#         (ram-reserve は floor と safety headroom 両方を減らすので SSD expert に効く)
#       PACK=official ./basalt-tune.sh ...             # 公式 pack (Qwen3.8-FN-UD) を測る
#         既定は PACK=swift。alias / expert-profile は選んだ config から自動的に辿る。
#       TUNE_PROF=/path/x.prof ./basalt-tune.sh ...    # 配置プロファイル差し替え。pack を変えた
#         時は 1 回目で学習した $WORK/.cache/basalt/*/swift*.prof をこれに渡して 2 回目を測る
#         (学習済み steady state だけが残る)。
#
# llama-swap は pi/omp の実行に使うので止めない。代わりに unload API (llama/default.nix の
# llama-swap-pre-sleep と同じ) で全モデルを落としてから、llama-swap 管理外の計測用コンテナを
# 18084 (nginx リレー 18082 の上流 18083 を使わない) に立てる。API key なしで叩けるように
# --api-key を付けずに起動するので、llama-swap 側には一切干渉しない。
#
# 排他は stop → unload → 0 容器を確認 → 起動 の順でやる。コンテナを止めてもリクエストが
# 届くと llama-swap がモデルを再ロードして VRAM を掴むので、unload 後に「稼働 0」を 3 秒
# 確認してからでないと計測コンテナを起動しない (二重ロード防止)。
#
# 計測は client 側 ~/bin/bench_llm.py と engine 側 engine.log。各 run の前後に docker ps を
# 印字するので、Strata 等が割り込んだ run は除外できる。最後に計測用コンテナを止めて
# llama-swap 管理に戻す。
#
# 注意点:
#   * 元にする設定は basalt-config-swift.json (pack / expert-profile へのパス)。公式 pack を
#     測るなら basalt-config.json を読むように書き換えること。
#   * expert-profile (swift.prof) は /basalt-data/config-swift/.cache/basalt/ に root で書かれる。
#     読めるのでコピーして /data に置く (配置学習済みの状態から測る。無いと初回 10 tok/s 台)。
set -u
MR="${1:-baseline}"
VRES="${2:-700}"
CTX="${3:-262144}"
N="${4:-300}"
IMG="${BASALT_IMAGE:-basalt:0.7.2}"
RAMRES="${RAM_RESERVE_MIB:-}"
RAMRES="${RAM_RESERVE_MIB:-}"
PACK="${PACK:-swift}"
if [ "$PACK" = official ]; then
  SRC_CFG="$(dirname "$0")/basalt-config.json"; DATA=/basalt-data/config
else
  SRC_CFG="$(dirname "$0")/basalt-config-swift.json"; DATA=/basalt-data/config-swift
fi
# expert-profile は config の expert-profile-save から導する (pack を変えても追従する)
if [ -z "${TUNE_PROF:-}" ]; then
  TUNE_PROF="$DATA/$(python3 -c "import json,sys;print(json.load(open('$SRC_CFG'))['engine']['expert-profile-save'].split('/')[-1])")"
fi
SRC_PROF="$TUNE_PROF"
PROF=$(basename "$SRC_PROF")
export PROF
MODEL=$(python3 -c "import json,sys;print(json.load(open('$SRC_CFG'))['models'][0]['alias'])")
PACKFILE=$(python3 -c "import json,sys;print(json.load(open('$SRC_CFG'))['models'][0]['model'].split('/')[-1])")
[ -f "/var/lib/llama/models/$PACKFILE" ] || { echo "pack が無い: /var/lib/llama/models/$PACKFILE"; exit 1; }
WORK=$(mktemp -d /tmp/basalt-tune.XXXXXX)
GPULOG="$WORK/gpu.csv"

chmod 777 "$WORK"   # engine (root) が /data に書く
echo "pack=$PACK alias=$MODEL file=$PACKFILE profile=$PROF"
cp "$SRC_PROF" "$WORK/$PROF" 2>/dev/null || echo "expert-profile が無い (配置学習から始める)"

python3 - "$SRC_CFG" "$MR" "$VRES" "$CTX" "$WORK" "$RAMRES" <<'PY'
import json, os, sys
src, mr, vr, ctx, work, ramres = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4]), sys.argv[5], sys.argv[6]
cfg = json.load(open(src))
cfg['engine']['vram-reserve-mib'] = vr
cfg['engine']['max-context'] = ctx
cfg['engine']['checkpoint-pool-mib'] = 4096
cfg['engine']['expert-profile-save'] = '/data/' + os.environ['PROF']
if ramres:
    cfg['engine']['ram-reserve-mib'] = int(ramres)
if mr != 'baseline':
    cfg['models'][0]['max-running'] = int(mr)
json.dump(cfg, open(os.path.join(work, 'basalt_config.json'), 'w'), indent=2)
print(f"config: max-running={mr} vram-reserve={vr} max-context={ctx} ram-reserve={ramres or 'config'}")
PY

# 排他: 稼働中のコンテナを止めて llama-swap に全モデル unload させる
docker stop -t 120 basalt >/dev/null 2>&1
docker stop -t 120 strata >/dev/null 2>&1
curl -s -X POST --max-time 180 http://127.0.0.1:8081/api/models/unload >/dev/null
sleep 3
echo "containers: $(docker ps --format '{{.Names}}' | tr '\n' ' ')"

# GPU を掴んでいるコンテナが 0 になるまで待つ (download 等の GPU なし容器は待たない)
gpu_users() {
  for c in $(docker ps -q); do
    b=$(docker inspect -f '{{.HostConfig.DeviceBindings}}' "$c" 2>/dev/null)
    case "$b" in *nvidia*) docker inspect -f '{{.Name}}' "$c";; esac
  done
}
for _ in $(seq 1 30); do
  [ -z "$(gpu_users)" ] && break
  sleep 1
done
if [ -n "$(gpu_users)" ]; then
  echo "GPU を掴んだままのコンテナ: $(gpu_users)"; kill "$SAMPLER" 2>/dev/null; exit 1
fi

# 1 秒刻みで GPU を採る
(
  echo "time, gpu%, mem%, mem_used_MiB, power_W, sm_MHz, containers" > "$GPULOG"
  while true; do
    G=$(nvidia-smi --query-gpu=utilization.gpu,utilization.memory,memory.used,power.draw,clocks.sm \
          --format=csv,noheader,nounits 2>/dev/null | tr -d ' ')
    C=$(docker ps --format '{{.Names}}' | tr '\n' ',')
    printf '%s,%s,[%s]\n' "$(date +%H:%M:%S)" "$G" "$C" >> "$GPULOG"
    sleep 1
  done
) &
SAMPLER=$!

if ! RUN_OUT=$(docker run -d --rm --name basalt-tune --device=nvidia.com/gpu=all \
  -p 127.0.0.1:18084:8080 --ulimit memlock=-1:-1 --shm-size 2g --stop-timeout 120 \
  -v "$WORK":/data -v /var/lib/llama/models:/models:ro \
  "$IMG" 2>&1); then
  echo "docker run 失敗: $RUN_OUT"; echo "稼働: $(docker ps --format '{{.Names}}' | tr '\n' ',')"; exit 1
fi
echo "basalt-tune=$RUN_OUT"

for _ in $(seq 1 90); do
  [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:18084/health)" = "200" ] && break
  sleep 4
done
if [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:18084/health)" != "200" ]; then
  echo "health 不通 = engine が起動していない。ログ末尾:"; docker logs basalt-tune 2>&1 | tail -8
  kill "$SAMPLER" 2>/dev/null; docker stop -t 30 basalt-tune >/dev/null 2>&1; exit 1
fi
docker logs basalt-tune 2>&1 | grep -iE "slots:|expert cache|experts on SSD|ram floor|free vram|complement|ram copy|error" | tail -6

for i in 1 2 3; do
  C=$(docker ps --format '{{.Names}}' | tr '\n' ',')
  R=$(python3 "$HOME/bin/bench_llm.py" out "http://127.0.0.1:18084" "$MODEL" "$N" 2>&1 | grep DECODE | head -1)
  echo "run$i [$C] $R"
done
kill "$SAMPLER" 2>/dev/null
L=$(ls -t "$WORK/.cache/basalt/"*/engine.log 2>/dev/null | head -1)
[ -n "$L" ] && grep -E "${N} generated|hit rate" "$L" | tail -3

python3 - "$GPULOG" <<'PY'
import csv, sys, statistics as st
rows = [r for r in csv.reader(open(sys.argv[1]))][1:]
g = [int(float(r[1])) for r in rows]
m = [int(float(r[2])) for r in rows]
p = [float(r[4]) for r in rows]
c = [int(r[5]) for r in rows]
print(f"GPU サンプル {len(g)} 件  1 秒刻み")
print(f"  util     avg {st.mean(g):.0f}%  median {st.median(g):.0f}%  max {max(g)}  0% の空白 {g.count(0)}/{len(g)}")
print(f"  memory   avg {st.mean(m):.0f}%  median {st.median(m):.0f}%  max {max(m)}")
print(f"  power    avg {st.mean(p):.0f} W  max {max(p):.0f} W   clock avg {st.mean(c):.0f} / max {max(c)} MHz")
PY

docker stop -t 120 basalt-tune >/dev/null 2>&1
echo "after: $(docker ps --format '{{.Names}}' | tr '\n' ' ')"
