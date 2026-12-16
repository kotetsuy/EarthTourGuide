#!/usr/bin/env bash
# EarthTourGuide パイプライン一括起動スクリプト。
# AIassistant の start_all.sh を踏襲し、Earth 2サービスを追加したもの。
#
# 起動順:
#   1. VOICEVOX (docker)              :50021
#   2. llama-server (qwen4)         :9931
#   3. ttllm (音声認識 ↔ llama)       :8001  → /warmup 叩く
#   4. earth-bridge (フレーム中継)    :8002
#   5. earth-controller (Earth 操作 + screencast)   ← bridge にフレーム供給
#   6. three-vrm (VRM + ライブ背景)   :8000
#   7. Chrome で zundamon.html を開く
#
# 各サービスは tmux セッション "earthtour" の別ウィンドウで走る。
#   tmux attach -t earthtour     (ログ)
#   tmux kill-session -t earthtour (全停止) もしくは ./stop_all.sh
set -euo pipefail

export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
export PULSE_SERVER="${PULSE_SERVER:-unix:${XDG_RUNTIME_DIR}/pulse/native}"
# ヘッド付き Chrome（earth-controller / 表示用）に必要なディスプレイ
export DISPLAY="${DISPLAY:-:0}"

SESSION="earthtour"
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

LLAMA_BIN="${LLAMA_BIN:-$HOME/llama.cpp/build/bin/llama-server}"
QWEN_MODEL="${QWEN_MODEL:-$HOME/qwen4/Qwen4-35B-A3B-Q4_K-00001-of-00003.gguf}"
LLAMA_HOST="127.0.0.1"
# ttllm 側 (AIassistant/ttllm を symlink で共有している) の LLAMA_SERVER_URL 既定値が
# 2026-08-16 に 8080 → 9931 に変わったので、こちらも合わせる。ずれていると STT は
# 通るのに LLM に到達できず「応答なし」になる。上流 ggml-org/llama.cpp#26508 の予告に
# 先回りした変更で、AIassistant 側は 3764957 で対応済み。
LLAMA_PORT="9931"
LLAMA_CTX="8192"
LLAMA_NGL="99"
# 並列スロット数。2 にすると音声コマンドの行き先抽出(短い /chat)を
# ナレーション生成と同時に処理でき、flyTo が即座に始まる。
# -c(=8192) はスロットに分割されるため (2 なら各 4096)、追加 VRAM はほぼ不要。
LLAMA_PARALLEL="2"

VOICEVOX_CONTAINER="voicevox_engine"
VOICEVOX_IMAGE="voicevox/voicevox_engine:cpu-ubuntu24.04-0.26.0"

TTLLM_DIR="${ROOT}/ttllm"
THREE_VRM_DIR="${ROOT}/three-vrm"
EARTH_BRIDGE_DIR="${ROOT}/earth-bridge"
EARTH_CONTROLLER_DIR="${ROOT}/earth-controller"
TOUR_DIR="${ROOT}/tour"

# ttllm は AIassistant と共有。MIGraphX は core-10.2 の外にある。
KANARIA_MIGRAPHX_LIB="${KANARIA_MIGRAPHX_LIB:-/opt/rocm/extras-10/lib}"
KANARIA_DEVICE="${KANARIA_DEVICE:-gpu}"
export TTLLM_VENV="${TTLLM_VENV:-${ROOT}/ttllm/.venv}"
WHISPERX_VENV="${WHISPERX_VENV:-$HOME/whisperx/whisperX-rocm/.venv}"

BROWSER_URL="http://localhost:8000/zundamon.html"

# ROCm 10 の SDK を選択。別配置の場合は ROCM_PATH で指定する。
# gfx1151 ネイティブビルドにはアーキテクチャの偽装は不要。
unset HSA_OVERRIDE_GFX_VERSION
export ROCM_PATH="${ROCM_PATH:-/opt/rocm/core-10.2}"
export HIP_VISIBLE_DEVICES="${HIP_VISIBLE_DEVICES:-0}"
export AMDGPU_TARGETS="${AMDGPU_TARGETS:-gfx1151}"
export PATH="${ROCM_PATH}/bin:${PATH}"
export LD_LIBRARY_PATH="${ROCM_PATH}/lib:${ROCM_PATH}/lib/llvm/lib:/usr/local/lib${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"

# ---- helpers ------------------------------------------------------------
log()  { printf '\033[1;34m[launch]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[launch]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[launch]\033[0m %s\n' "$*" >&2; exit 1; }

wait_http() {
    local name="$1" url="$2" timeout="${3:-120}" start now
    start=$(date +%s)
    log "waiting for ${name} (${url}) ..."
    while true; do
        if curl -sf -o /dev/null -m 2 "$url"; then
            log "  ${name} is up"; return 0
        fi
        now=$(date +%s)
        (( now - start > timeout )) && die "${name} did not come up within ${timeout}s"
        sleep 2
    done
}

new_window() {
    local name="$1" cmd="$2"
    tmux new-window -t "$SESSION" -n "$name"
    # 既存 tmux サーバや shell profile の古い環境を起動直前に上書きする。
    local runtime_env
    printf -v runtime_env 'unset HSA_OVERRIDE_GFX_VERSION; export ROCM_PATH=%q HIP_VISIBLE_DEVICES=%q AMDGPU_TARGETS=%q LD_LIBRARY_PATH=%q PATH=%q TTLLM_VENV=%q; ' \
        "$ROCM_PATH" "$HIP_VISIBLE_DEVICES" "$AMDGPU_TARGETS" "$LD_LIBRARY_PATH" "$PATH" "$TTLLM_VENV"
    tmux send-keys -t "${SESSION}:${name}" "${runtime_env}${cmd}" C-m
}

# ---- preflight ----------------------------------------------------------
[[ -f "${ROCM_PATH}/lib/libamdhip64.so" ]] || die "ROCm SDK が見つかりません: ${ROCM_PATH} (ROCM_PATH を指定してください)"
[[ -x "${TTLLM_VENV}/bin/python" ]] || die "ttllm の共用 venv がありません: ${TTLLM_VENV}"
command -v tmux          >/dev/null || die "tmux がありません"
command -v docker        >/dev/null || die "docker がありません"
command -v curl          >/dev/null || die "curl がありません"
command -v google-chrome >/dev/null || warn "google-chrome が見つかりません (Chrome 起動はスキップ)"

[[ -x "$LLAMA_BIN"                ]] || die "llama-server が見つかりません: $LLAMA_BIN"
[[ -f "$QWEN_MODEL"               ]] || die "Qwen モデルが見つかりません: $QWEN_MODEL"
if [[ "$QWEN_MODEL" == *-00001-of-00003.gguf ]]; then
    for shard in 00002 00003; do
        part="${QWEN_MODEL%-00001-of-00003.gguf}-${shard}-of-00003.gguf"
        [[ -f "$part" ]] || die "Qwen モデルが見つかりません: $part"
    done
fi
[[ -x "$TTLLM_DIR/run.sh"         ]] || die "ttllm/run.sh がありません"
[[ -d "$THREE_VRM_DIR"            ]] || die "three-vrm ディレクトリがありません"
[[ -x "$EARTH_BRIDGE_DIR/run.sh"  ]] || die "earth-bridge/run.sh がありません"
[[ -x "$EARTH_CONTROLLER_DIR/run.sh" ]] || die "earth-controller/run.sh がありません"
[[ -x "$TOUR_DIR/run.sh"          ]] || die "tour/run.sh がありません"

# three-vrm は aiohttp に依存する。Ubuntu 26.04 の system python3 (3.14) には aiohttp が
# 入っていないため、aiohttp を持つ python を venv から探す（共用 STT venv → WhisperX venv → earth-controller/.venv）。
THREE_VRM_PY=""
for cand in "${TTLLM_VENV}/bin/python" "${WHISPERX_VENV}/bin/python" "${EARTH_CONTROLLER_DIR}/.venv/bin/python" "$(command -v python3 || true)"; do
    [[ -n "$cand" && -x "$cand" ]] || continue
    if "$cand" -c 'import aiohttp' >/dev/null 2>&1; then THREE_VRM_PY="$cand"; break; fi
done
[[ -n "$THREE_VRM_PY" ]] || die "aiohttp 入りの python が見つかりません (例: VIRTUAL_ENV=${TTLLM_VENV} uv pip install aiohttp)"
log "three-vrm python: ${THREE_VRM_PY}"

# earth-controller は headed Chrome を出すため、DISPLAY が実在しないと起動できない。
# 未設定時の既定 :10.0 がこのマシンに無く Earth 背景が出ない事故があったので fail-fast にする。
DISPLAY_NUM="${DISPLAY#:}"; DISPLAY_NUM="${DISPLAY_NUM%%.*}"
[[ -S "/tmp/.X11-unix/X${DISPLAY_NUM}" ]] || die "DISPLAY=${DISPLAY} が存在しません (earth-controller の headed Chrome に必要)"

# ポート占有チェック。AIassistant など旧サーバが 8000/8001 を掴んだまま残っていると、
# 本プロジェクトのサーバが bind 失敗で即死し、生き残った旧サーバ（Earth 背景なし・旧アバター
# レイアウト）が配信され続ける。ヘルスチェックは旧サーバが応答して通ってしまうため、ここで止める。
for p in 8000 8001 8002 8003; do
    if ss -tln | grep -q ":${p} "; then
        die "port ${p} が既に使用中です。旧サーバ（aiassistant セッション等）を停止してください: tmux kill-session -t aiassistant"
    fi
done

if tmux has-session -t "$SESSION" 2>/dev/null; then
    log "既存の tmux セッション ${SESSION} を終了します"
    tmux kill-session -t "$SESSION"
fi

# ---- 1. VOICEVOX (docker) ----------------------------------------------
log "VOICEVOX コンテナ (${VOICEVOX_CONTAINER}) を起動します"
if docker ps --format '{{.Names}}' | grep -qx "$VOICEVOX_CONTAINER"; then
    log "  すでに running"
elif docker ps -a --format '{{.Names}}' | grep -qx "$VOICEVOX_CONTAINER"; then
    docker start "$VOICEVOX_CONTAINER" >/dev/null
else
    log "  コンテナが無いので新規作成します"
    docker run -d --name "$VOICEVOX_CONTAINER" --restart unless-stopped \
        -p 50021:50021 -v voicevox_engine_data_20261026:/home/user/.local/share/voicevox-engine "$VOICEVOX_IMAGE" --host 0.0.0.0 >/dev/null
fi

tmux new-session -d -s "$SESSION" -n voicevox \
    "docker logs -f --tail 50 ${VOICEVOX_CONTAINER}"
wait_http "VOICEVOX" "http://localhost:50021/version" 60

# ---- 2. llama-server ----------------------------------------------------
printf -v LLAMA_CMD '%q -m %q --host %q --port %q -ngl %q -c %q --parallel %q -fit off' \
    "$LLAMA_BIN" "$QWEN_MODEL" "$LLAMA_HOST" "$LLAMA_PORT" "$LLAMA_NGL" "$LLAMA_CTX" "$LLAMA_PARALLEL"
new_window "llama" "$LLAMA_CMD"
wait_http "llama-server" "http://${LLAMA_HOST}:${LLAMA_PORT}/health" 600

# ---- 3. ttllm -----------------------------------------------------------
printf -v TTLLM_CMD 'cd %q && STT_BACKEND=kanaria KANARIA_DEVICE=%q KANARIA_MIGRAPHX_LIB=%q ./run.sh' \
    "$TTLLM_DIR" "$KANARIA_DEVICE" "$KANARIA_MIGRAPHX_LIB"
new_window "ttllm" "$TTLLM_CMD"
wait_http "ttllm" "http://localhost:8001/health" 60

log "Kanaria を warmup ..."
curl -fsS -X POST -m 300 http://localhost:8001/warmup -o /dev/null ||
    die "Kanaria の初期化に失敗しました。tmux の ttllm ログを確認してください"
asr_device=$(curl -fsS -m 10 http://localhost:8001/health | "$TTLLM_VENV/bin/python" -c '
import json, sys
stt = json.load(sys.stdin)["stt"]
if stt["backend"] != "kanaria" or not stt["loaded"]:
    sys.exit("Kanaria is not active")
print(stt["device"])
') || die "ポート 8001 の ttllm で Kanaria の起動を確認できません"
log "日本語音声認識: Kanaria ($asr_device)"
if [[ "$KANARIA_DEVICE" == gpu && "$asr_device" == cpu ]]; then
    warn "Kanaria が CPU に切り替わりました。ttllm のログと MIGraphX の配置を確認してください"
fi

# ---- 4. earth-bridge (port 8002) ---------------------------------------
new_window "earth-bridge" "cd ${EARTH_BRIDGE_DIR} && ./run.sh"
wait_http "earth-bridge" "http://localhost:8002/health" 30

# ---- 5. earth-controller (Earth 操作 + screencast) ---------------------
# ヘッド付き Chrome を DISPLAY 上に出す。bridge にフレームを供給。
new_window "earth-controller" "cd ${EARTH_CONTROLLER_DIR} && DISPLAY=${DISPLAY} ./run.sh"
# controller の起動完了は controller_connected で確認（Earth ブートに時間がかかる）
log "earth-controller の bridge 接続を待ちます ..."
for i in $(seq 1 60); do
    if curl -sf -m 2 http://localhost:8002/health | grep -q '"controller_connected": true'; then
        log "  earth-controller connected"; break
    fi
    sleep 2
    if (( i == 60 )); then
        warn "  controller が bridge に接続しませんでした。"
        warn "  → Earth ライブ背景は出ず、静止画フォールバックになります。"
        warn "  → earth-controller ウィンドウのログを確認してください: tmux attach -t ${SESSION}"
    fi
done

# ---- 6. three-vrm -------------------------------------------------------
new_window "three-vrm" "cd ${THREE_VRM_DIR} && ${THREE_VRM_PY} server.py"
wait_http "three-vrm" "http://localhost:8000/status" 30

# ---- 7. tour サービス (port 8003) --------------------------------------
new_window "tour" "cd ${TOUR_DIR} && ./run.sh"
wait_http "tour" "http://localhost:8003/health" 30

# ---- 8. Chrome ----------------------------------------------------------
if command -v google-chrome >/dev/null; then
    log "Chrome で ${BROWSER_URL} を開きます"
    # 起動元のシェルが終了しても、表示用 Chrome を tmux セッションで維持する。
    printf -v BROWSER_CMD 'DISPLAY=%q google-chrome --new-window %q' "$DISPLAY" "$BROWSER_URL"
    new_window "browser" "$BROWSER_CMD"
else
    warn "Chrome 起動はスキップ。手動で ${BROWSER_URL} を開いてください"
fi

cat <<EOF

=========================================================================
 EarthTourGuide パイプラインが起動しました。

   VOICEVOX        : http://localhost:50021/docs
   llama-server    : http://localhost:${LLAMA_PORT}/health
   ttllm           : http://localhost:8001/docs
   earth-bridge    : http://localhost:8002/health
                     フレーム確認: http://localhost:8002/preview
   tour            : http://localhost:8003/health
   three-vrm       : ${BROWSER_URL}   ← Chrome で自動オープン
                     右下の 🎤 ボタンで PTT（録音中はツアーが自動 pause）

 ツアー開始 / 停止:
   curl -X POST http://localhost:8003/tour/start -H 'Content-Type: application/json' -d '{"id":"world"}'
   curl -X POST http://localhost:8003/tour/stop

 単発 flyTo (手動):
   curl -X POST http://localhost:8002/control \\
     -H 'Content-Type: application/json' \\
     -d '{"cmd":"flyto","place":"Eiffel Tower"}'

 tmux:
   tmux attach -t ${SESSION}        (ログを見る)
   ./stop_all.sh                    (全部止める)
=========================================================================
EOF
