#!/usr/bin/env bash
# basalt pack の設定候補を、llama-swap を止めずに測る tuner。
#
#   ./basalt-tune.sh [max-running|baseline] [vram-reserve-mib] [max-context]
#   例) ./basalt-tune.sh 4 300 131072
#
# llama-swap は pi/omp の実行に使うので止めない。代わりに unload API (llama/default.nix の
# llama-swap-pre-sleep と同じ) で全モデルを落としてから、llama-swap 管理外の計測用コンテナを
# 18084 (nginx リレー 18082 の上流 18083 を使わない) に立てる。API key なしで叩けるように
# --api-key を付けずに起動するので、llama-swap 側には一切干渉しない。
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
WORK=$(mktemp -d /tmp/basalt-tune.XXXXXX)
SRC_CFG="$(dirname "$0")/basalt-config-swift.json"
SRC_PROF=/basalt-data/config-swift/.cache/basalt/swift.prof
MODEL=swift1.5-flash-next:125b-a6b-basalt

chmod 777 "$WORK"   # engine (root) が /data に書く
cp "$SRC_PROF" "$WORK/swift.prof" 2>/dev/null || echo "expert-profile が無い (配置学習から始める)"

python3 - "$SRC_CFG" "$MR" "$VRES" "$CTX" "$WORK" <<'PY'
import json, os, sys
src, mr, vr, ctx, work = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4]), sys.argv[5]
cfg = json.load(open(src))
cfg['engine']['vram-reserve-mib'] = vr
cfg['engine']['max-context'] = ctx
cfg['engine']['checkpoint-pool-mib'] = 4096
cfg['engine']['expert-profile-save'] = '/data/swift.prof'
if mr != 'baseline':
    cfg['models'][0]['max-running'] = int(mr)
json.dump(cfg, open(os.path.join(work, 'basalt_config.json'), 'w'), indent=2)
print(f"config: max-running={mr} vram-reserve={vr} max-context={ctx}")
PY

# 排他: 稼働中のコンテナを止めて llama-swap に全モデル unload させる
docker stop -t 120 basalt >/dev/null 2>&1
docker stop -t 120 strata >/dev/null 2>&1
curl -s -X POST --max-time 180 http://127.0.0.1:8081/api/models/unload >/dev/null
sleep 3
echo "containers: $(docker ps --format '{{.Names}}' | tr '\n' ' ')"

docker run -d --rm --name basalt-tune --device=nvidia.com/gpu=all \
  -p 127.0.0.1:18084:8080 --ulimit memlock=-1:-1 --shm-size 2g --stop-timeout 120 \
  -v "$WORK":/data -v /var/lib/llama/models:/models:ro \
  basalt:0.7.1 >/dev/null

for _ in $(seq 1 30); do
  [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:18084/health)" = "200" ] && break
  sleep 4
done
docker logs basalt-tune 2>&1 | grep -E "slots:|expert cache|hc8|error" | tail -4

for i in 1 2 3; do
  C=$(docker ps --format '{{.Names}}' | tr '\n' ',')
  R=$(python3 "$HOME/bin/bench_llm.py" out "http://127.0.0.1:18084" "$MODEL" 2>&1 | grep DECODE | head -1)
  echo "run$i [$C] $R"
done
L=$(ls -t "$WORK/.cache/basalt/"*/engine.log 2>/dev/null | head -1)
[ -n "$L" ] && grep -E "300 generated|hit rate" "$L" | tail -3

docker stop -t 120 basalt-tune >/dev/null 2>&1
echo "after: $(docker ps --format '{{.Names}}' | tr '\n' ' ')"
