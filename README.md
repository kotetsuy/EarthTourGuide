# EarthTourGuide — Setup & Run Guide

A "world tour guide" demo: a VRM avatar (Koteko / Zundamon) narrates by voice
while **Google Earth** flies smoothly across the globe behind her. Built for
live exhibition use, so **stability and visual polish come first**.

- This document is the **git-clone-to-launch** guide.
- For how it works and design rationale, see **[TECHNICAL.md](TECHNICAL.md)**.
- 日本語: セットアップ手順は **[READMEJ.md](READMEJ.md)**、技術解説は **[TECHNICALJ.md](TECHNICALJ.md)**。

---

## 1. Prerequisites

| Item | Requirement |
| --- | --- |
| OS | Ubuntu 26.04 (resolute) |
| GPU / ROCm | AMD gfx1151 (e.g. Ryzen AI Max+ 395) / ROCm 10.2 (`/opt/rocm/core-10.2`) |
| Python | system 3.14 / each venv is 3.12 (pinned via `.python-version`) |
| Commands | `git` `tmux` `docker` `curl` `google-chrome` `uv` |
| Display | a `DISPLAY` for headed Chrome (here: the local `:0`) |

> See AMD's [ROCm 10 transition guide](https://rocm.docs.amd.com/en/develop/about/transition-guide-TheRock.html).
> This machine uses `/opt/rocm/core-10.2`; override `ROCM_PATH` for another installation.
> Use llama.cpp built for ROCm 10 and gfx1151.

> **Do not set `HSA_OVERRIDE_GFX_VERSION`.** The gfx1151 PyTorch wheels,
> CTranslate2-ROCm and llama.cpp are all built natively for gfx1151, so overriding the
> arch breaks them. `start_all.sh` explicitly `unset`s it in case your shell profile
> exports it.

> **Important:** this repo reuses the voice pipeline (STT/LLM/TTS/VRM) from
> [kotetsuy/AIassistant](https://github.com/kotetsuy/AIassistant) via **relative
> symlinks (`../AIassistant/...`)**. You must place and set up **AIassistant as a
> sibling directory first**.

---

## 2. Prepare the base (AIassistant)

```bash
cd ~
git clone https://github.com/kotetsuy/AIassistant.git
cd AIassistant
# Follow AIassistant's README to provide:
#   - a built llama.cpp (~/llama.cpp/build/bin/llama-server)
#   - the Qwen4 GGUF model (~/qwen4/, 3 shards)
#   - ttllm deps, VOICEVOX (docker), Kanaria v1.0, VRM model (vroid/koteko.vrm)
```

When `./start_all.sh` works inside AIassistant on its own, you're ready.

> **Shared STT environment (existing ROCm 7 dependencies)** (see AIassistant's README for the full steps):
> - Install PyTorch from the **gfx1151-specific index** (`repo.amd.com/rocm/whl/gfx1151/`):
>   `torch==2.8.0+rocm7.12.0` / `torchaudio==2.8.0a0+rocm7.12.0`. The generic
>   `whl-multi-arch` build fails at runtime with `hipErrorInvalidImage` on every GPU op.
>   Pin **torchaudio to < 2.9** (pyannote uses `torchaudio.info` / `AudioMetaData`).
> - Japanese ASR uses Kanaria v1.0 in AIassistant’s shared `ttllm/.venv-kanaria`. Run AIassistant’s `ttllm/install-kanaria.sh` to download the model. Set `KANARIA_MIGRAPHX_LIB` if MIGraphX is outside `/opt/rocm/extras-10/lib`.
> - This change does not upgrade STT PyTorch to ROCm 10. The versions above describe the existing STT dependencies, not ROCm 10 wheels.
> - `ttllm/server.py` imports `torch` at the very top — it must load before ctranslate2,
>   otherwise STT dies with `undefined symbol: _ZN9rocRoller...`.

---

## 3. Get EarthTourGuide

Clone it into the **same parent directory** as AIassistant (the symlinks point
to `../AIassistant`).

```bash
cd ~                       # same level as AIassistant
git clone https://github.com/kotetsuy/EarthTourGuide.git
cd EarthTourGuide

# verify the symlinks resolve (all should print OK)
for d in ttllm voicevox llama.cpp; do
  [ -e "$d/" ] && echo "OK  $d -> $(readlink $d)" || echo "BROKEN $d"
done
```

---

## 4. Create the Earth venv

`earth-controller`, `earth-bridge` and `tour` use Playwright + aiohttp.
Playwright drives the **system Google Chrome**, so no chromium download.

```bash
cd earth-controller
uv venv
uv pip install playwright aiohttp
cd ..
# earth-bridge and tour reuse earth-controller/.venv automatically
# (or give each its own: uv venv && uv pip install aiohttp)
```

AIassistant and EarthTourGuide use `~/AIassistant/ttllm/.venv-kanaria` for speech recognition and three-vrm. Both use the models in `~/AIassistant/bench/models/kanaria/`. Kanaria runs without PyTorch.

```bash
cd ~/AIassistant/ttllm
./install-kanaria.sh
```

### Optional Google Maps sightseeing information

Enable [Maps Experience agent tools](https://developers.google.com/maps/ai/maps-experience-agent-tools) and restrict your key to this API, or use an eligible Maps Demo Key for testing.

```bash
cd ~/EarthTourGuide
uv venv --python 3.12 earth-bridge/.venv  # only if missing
uv pip install --python earth-bridge/.venv/bin/python -r earth-bridge/requirements.txt
python3 earth-bridge/set_maps_key.py  # only if not yet registered
```

The registration script uses Ubuntu’s `secret-tool` (package `libsecret-tools`) to store the key in GNOME Keyring. Skip registration if the attributes `service google-maps account EarthTourGuide` are already set. Unlock the keyring before starting the demo.

At startup the bridge checks `GOOGLE_MAPS_API_KEY`, the keyring (5-second timeout), then the legacy file `~/.config/EarthTourGuide/maps.key`. Without a key, only Maps searches are disabled.

While a VRM viewer is connected, each local voice or tour flight sends the destination name to Google's MCP `search_places` tool. The viewer shows a Japanese summary and linked Google Maps sources. Audio and conversation history stay out of the search. The bridge does not store results or pass them to the LLM or speech engine. Playwright continues to control Earth independently.

Each flight can trigger one billable search (up to three places, no extended details). The world tour repeats all 20 searches per loop. Set API quotas and use a trusted network. Check `maps` at `http://localhost:8002/health` for `disabled`, `ready`, `searching`, `ok`, `configuration_error` or `unavailable`. Searches time out after 12 seconds without stopping the tour.

---

## 5. Launch

```bash
export DISPLAY=:0           # for headed Chrome (adjust to your env)
./start_all.sh
```

`start_all.sh` starts 7 services in the tmux session `earthtour`, waiting on each
health check before the next:

1. VOICEVOX (docker, 50021) → 2. llama-server (9931) → 3. ttllm (8001)
→ 4. earth-bridge (8002) → 5. earth-controller (headed Chrome driving Earth)
→ 6. three-vrm (8000) → 7. tour (8003); then Chrome auto-opens the VRM page.

After launch:
- The VRM page opens automatically. Each launch appends `?earthtour=<timestamp>` to avoid reusing a cached AIassistant page. To open it manually, use the URL in the startup log.
- Live Earth frame preview: <http://localhost:8002/preview>
- Logs: `tmux attach -t earthtour`

> **Click the VRM page once** on first use — Chrome's AudioContext requires a
> user gesture, so there is no sound until you click.

---

## 6. Usage

### Auto tour

```bash
# start the auto tour reading tour/tours/<id>.json (one lap)
curl -X POST http://localhost:8003/tour/start \
  -H 'Content-Type: application/json' -d '{"id":"world"}'

# start looping forever (after the last stop it wraps back to the first)
curl -X POST http://localhost:8003/tour/start \
  -H 'Content-Type: application/json' -d '{"id":"world","loop":true}'

curl -X POST http://localhost:8003/tour/stop     # stop
curl -X POST http://localhost:8003/tour/pause    # pause
curl -X POST http://localhost:8003/tour/resume   # resume
curl -X POST http://localhost:8003/tour/next     # skip to next stop
curl     http://localhost:8003/tour/status       # progress (also returns loop)
curl     http://localhost:8003/tour/list         # list tours
```

Wrapper scripts are also available:

```bash
./start_tour_loop.sh          # start the world tour looping forever
./start_tour_loop.sh kyoto    # loop a different tour id
./stop_tour.sh                # stop the tour
```

Per stop it flies to the place and the avatar narrates it automatically.
To always loop, add `"loop": true` at the top level of `tour/tours/<id>.json`
instead of passing `"loop":true` on every start.

### Interrupt with 🎤 / drive Earth by voice

Press the 🎤 button (bottom-right of the VRM page) and speak; the avatar answers
by voice. **Starting a recording auto-pauses the tour**, which resumes when the
answer finishes.

You can also **command a destination by voice** — say e.g. *"Take me to Tokyo
Tower"* / 「東京タワーを案内して」 and **Google Earth flies there and the
background switches**, no `curl` needed. When the transcript carries a "go/guide"
intent, an LLM extracts the place name and a flyTo is sent to earth-bridge. The
flyTo runs in parallel with narration, so the avatar still describes the place.

### One-off flyTo (debug)

```bash
curl -X POST http://localhost:8002/control \
  -H 'Content-Type: application/json' -d '{"cmd":"flyto","place":"Eiffel Tower"}'
```

### Add your own tour

Create `tour/tours/<id>.json` (use `world.json` as a template). The `id` is what
you pass to `/tour/start`. Edit each stop's `query` (search term) and `prompt`.

---

## 7. Stop

```bash
./stop_all.sh                  # stop everything (incl. VOICEVOX container)
./stop_all.sh --keep-voicevox  # keep VOICEVOX running
```

---

## 8. Troubleshooting

| Symptom | Check |
| --- | --- |
| No Earth / no background | `DISPLAY` correct? `http://localhost:8002/health` shows `controller_connected:true, have_frame:true`? |
| No sound | Click the VRM page once (user gesture); confirm VOICEVOX (50021) is up |
| Symlink BROKEN | Is AIassistant at `../AIassistant` and set up? |
| Tour won't start | `curl http://localhost:8003/tour/status` and the `tour` window in `tmux attach -t earthtour` |
| Kanaria runs on CPU | Check `stt.gpu_error` at `http://localhost:8001/health` and verify the MIGraphX path |
| three-vrm dies with `ModuleNotFoundError: aiohttp` | It started under system python3 (3.14). Use a venv python that has aiohttp |
| STT fails with `undefined symbol: _ZN9rocRoller...` | torch was imported after ctranslate2. Check the `import torch` at the top of `ttllm/server.py` |
| torch fails with `hipErrorInvalidImage` / `kpack_load_code_object failed` | The generic multi-arch torch is installed. Replace it with the gfx1151-specific wheels |
| `module 'torchaudio' has no attribute 'AudioMetaData'` | torchaudio is 2.9+. Downgrade to 2.8.x (`2.8.0a0+rocm7.12.0`) |
| GPU unused / HIP errors | Make sure `HSA_OVERRIDE_GFX_VERSION` is not exported (it must not be set on gfx1151) |

For constraints and design details, see **[TECHNICAL.md](TECHNICAL.md)**.

---

## License

Apache-2.0 (matching the AIassistant base).
