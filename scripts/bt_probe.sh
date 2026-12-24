#!/usr/bin/env bash
# Braintrust model probe - discovers installed + AUTHENTICATED CLIs and best models.
#
# Members (no Gemini CLI): Claude (host-dependent), agy, Codex, xAI (Cursor CLI or Grok CLI), OpenCode.
# Runs checks in PARALLEL. Cache: /tmp/bt_models.env
#
# Usage:
#   bash scripts/bt_probe.sh
#   # or, when skill is installed as a plugin:
#   bash "${CLAUDE_PLUGIN_ROOT:-.}/scripts/bt_probe.sh"
#
# Design notes (2026-11-21 dogfood):
#  * Gemini CLI is NOT probed. Google voice = agy only.
#  * Every peer runs IDENTITY-ISOLATED. Ambient agent-bus hooks (hcom), MCP servers,
#    memories and plugins in the user's real home hijack headless consults (a grok
#    consult once "joined the agent bus" instead of answering). Isolation per CLI:
#      codex    -> CODEX_HOME=$TMPDIR/bt-codex-home (auth only) + --ignore-user-config + --ignore-rules
#      grok     -> GROK_HOME=$TMPDIR/bt-grok-home (auth only; hooks/MCP/compat scanning off) + --no-subagents
#      cursor   -> user's normal login + --mode ask (read-only: no shell, so no hcom join) +
#                  no --approve-mcps + cmux hooks off (CMUX_CURSOR_HOOKS_DISABLED=1).
#                  ~/.cursor/plugins may still load; never pass --plugin-dir.
#      opencode -> XDG_CONFIG_HOME=$TMPDIR/bt-opencode-config (empty: no plugins, MCP, skills, hcom.ts)
#                  + OPENCODE_DISABLE_PROJECT_CONFIG=1 + OPENCODE_DISABLE_CLAUDE_CODE=1 + run --standalone.
#                  OpenCode 2.x removed --pure and --variant; auth stays in ~/.local/share/opencode.
#      claude   -> Task tool inside Claude Code; else claude -p --safe-mode (no CLAUDE.md/MCP/plugins/hooks,
#                  keeps keychain auth) + --settings '{"disableAllHooks":true}'
#      agy      -> plain --print. hcom/herdr hooks live in ~/.gemini/config/hooks.json (since
#                  2026-09-23) and agy has no switch to skip them; verified 2026-12-24 (agy 1.6.4)
#                  that headless answers stay clean and register no hcom agent.
#  * xAI slot: Cursor CLI (cursor-agent) first, Grok CLI second, one xAI voice per consult.
#    Cursor pins the newest `grok-X.Y-high` it lists (grok-4.7-high as of 2026-11-21); on the
#    Cursor Free plan, which refuses -high, it steps down to the same generation at -medium.
#    Cursor has no flag to skip ~/.cursor/hooks.json or user rules, so the hcom notice
#    line and rules still reach context; ask mode keeps them from turning into actions.
#  * Grok CLI default comes from `grok models` ("Default model:"); fallback grok-4.7.
#  * Codex primary model is gpt-6.3-astra (GPT-6.3 Astra, frontier). Fallback order: gpt-6.3-astra ->
#    gpt-6.2-astra -> gpt-6.2-sol (fast workhorse) -> product default. Because --ignore-user-config is set, we MUST pass -m.
#    A usage-limit error is reported verbatim (bt_codex_error) instead of "empty/timeout".
#  * OpenCode uses the user's configured/default model (opencode.json "model",
#    else last non-free session model). Expected id contains glm-5.3 (zai-coding-plan/glm-5.3);
#    the probe warns when it does not. If the resolved id contains glm-5.3, bt_opencode_variant=max,
#    passed as `-m <model>#max` (OpenCode 2.x syntax).
#  * agy Google pin is the strongest `gemini-*-high` slug `agy models` lists: newest generation
#    first, then family rank neon > carbon > (unknown) > argon > hydrogen > flash.
#    gemini-4-neon-high as of 2026-12-24. bt_agy_fast_model is gemini-helium-high when listed (Google's
#    fast tier since 2026-12-18; Flash is Enterprise-only), else the newest gemini-*-flash-high.
#  * Claude consult default is claude-opus-5-5[1m] (Opus 5.5, 1M context), held at Drew's request
#    (2026-12-24) although Opus 5.6 exists; do not bump in a refresh. Liveness probe uses haiku.
#  * agy 1.1.0+ works bare-piped; PTY wrapper is a durable fallback.

set -u
echo "--- Braintrust Model Probe (parallel) ---"
D=$(mktemp -d "${TMPDIR:-/tmp}/bt_probe.XXXXXX")
trap 'rm -rf "$D"' EXIT
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if command -v timeout &>/dev/null; then TO="timeout"
elif command -v gtimeout &>/dev/null; then TO="gtimeout"
else TO=""; fi
rt() { if [ -n "$TO" ]; then $TO "$@"; else shift; "$@"; fi; }  # exit 124 == timed out

# --- Clean-slate Codex profile (no memories, no MCP, no global AGENTS.md) ---
# macOS gives each user a private $TMPDIR. Without one, use a per-user cache folder:
# fixed names in a shared /tmp let another account plant a profile and catch the copied auth.json.
_bt_tmp="${TMPDIR:-$HOME/.cache/braintrust}"
_bt_tmp="${_bt_tmp%/}"
mkdir -p "$_bt_tmp"
private_dir() {  # private_dir <dir>: create mode 700, refuse a symlink or a folder someone else owns
  if [ -L "$1" ] || { [ -e "$1" ] && [ ! -O "$1" ]; }; then
    echo "braintrust: refusing $1 (symlink or not owned by you); delete it and rerun the probe" >&2
    exit 1
  fi
  mkdir -p "$1" && chmod 700 "$1"
}
bt_codex_home="${_bt_tmp}/bt-codex-home"
private_dir "$bt_codex_home"
printf '# braintrust isolated profile: no memories, no MCP, no hooks, no global AGENTS.md\n' > "$bt_codex_home/config.toml"
[ -f "$HOME/.codex/auth.json" ] && cp "$HOME/.codex/auth.json" "$bt_codex_home/auth.json" 2>/dev/null

# --- Clean-slate OpenCode config root (OpenCode 2.x has no --pure) ---
# An empty XDG_CONFIG_HOME hides ~/.config/opencode (plugins incl. hcom.ts/herdr, MCP, skills).
# Auth lives in ~/.local/share/opencode/auth.json and is unaffected.
bt_opencode_config="${_bt_tmp}/bt-opencode-config"
private_dir "$bt_opencode_config"
mkdir -p "$bt_opencode_config/opencode"
oc_run() { local t="$1"; shift; (cd "$_bt_tmp" && rt "$t" env XDG_CONFIG_HOME="$bt_opencode_config" \
  OPENCODE_DISABLE_PROJECT_CONFIG=1 OPENCODE_DISABLE_CLAUDE_CODE=1 OPENCODE_DISABLE_AUTOUPDATE=1 "$@"); }

# --- Clean-slate Grok profile (no hooks, no MCP, no plugins, no Claude/Cursor compat scanning) ---
# ~/.grok/hooks/*.json (e.g. hcom) fire on SessionStart and hijack headless answers.
bt_grok_home="${_bt_tmp}/bt-grok-home"
private_dir "$bt_grok_home"
[ -f "$HOME/.grok/auth.json" ] && cp "$HOME/.grok/auth.json" "$bt_grok_home/auth.json" 2>/dev/null
cat > "$bt_grok_home/config.toml" << 'TOML'
# braintrust isolated grok profile: no hooks, no MCP, no plugins, no compat scanning
[cli]
auto_update = false
[models]
default = "grok-4.7"
[compat.claude]
hooks = false
mcps = false
skills = false
rules = false
agents = false
[compat.cursor]
hooks = false
mcps = false
skills = false
rules = false
agents = false
TOML

# --- agy PTY wrapper (fallback for non-TTY flush bugs) ---
# Lives in a private per-user folder (mode 700), never at a fixed /tmp path another account
# could plant first. Manual launches find it through bt_agy_pty in /tmp/bt_models.env.
bt_tools="${_bt_tmp}/bt-tools"
private_dir "$bt_tools"
PTY_SRC="$SCRIPT_DIR/bt_agy_pty.py"
PTY_BIN="$bt_tools/bt_agy_pty.py"
if [ -f "$PTY_SRC" ]; then
  cp "$PTY_SRC" "$PTY_BIN"
else
  # Inline minimal fallback if script missing from install
  cat > "$PTY_BIN" << 'PY'
#!/usr/bin/env python3
import os, pty, select, subprocess, sys, time, re, struct, fcntl, termios
if len(sys.argv) < 3:
    sys.stderr.write("usage: bt_agy_pty.py <timeout_s> <cmd...>\n"); sys.exit(2)
deadline = float(sys.argv[1]); cmd = sys.argv[2:]
master, slave = pty.openpty()
try:
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 60, 220, 0, 0))
except Exception:
    pass
p = subprocess.Popen(cmd, stdin=slave, stdout=slave, stderr=slave, close_fds=True)
os.close(slave)
buf = bytearray(); start = time.time(); timed_out = False
while True:
    if time.time() - start > deadline:
        p.kill(); timed_out = True; break
    r, _, _ = select.select([master], [], [], 1.0)
    if master in r:
        try:
            data = os.read(master, 65536)
        except OSError:
            break
        if not data:
            break
        buf += data
    if p.poll() is not None:
        try:
            while True:
                rr, _, _ = select.select([master], [], [], 0.2)
                if master not in rr:
                    break
                d = os.read(master, 65536)
                if not d:
                    break
                buf += d
        except OSError:
            pass
        break
try:
    p.wait(timeout=5)
except Exception:
    pass
raw = buf.decode("utf-8", "replace")
raw = re.sub(r"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)", "", raw)
raw = re.sub(r"\x1b\[[0-9;?]*[ -/]*[@-~]", "", raw)
raw = re.sub(r"[\x00-\x08\x0b\x0c\x0e-\x1f]", "", raw).replace("\r", "")
clean = raw.strip()
sys.stderr.write(f"[agy-pty] rc={p.poll()} timed_out={timed_out} rawbytes={len(buf)} clean={len(clean)}\n")
if timed_out: sys.exit(124)
if not clean: sys.exit(1)
sys.stdout.write(clean + "\n"); sys.exit(0)
PY
fi
# macOS keychain warm-up (antigravity-cli#51)
security find-generic-password -s "Antigravity Safe Storage" >/dev/null 2>&1 || true

# --- Antigravity (agy) - ONLY Google path ---
# Pin the strongest Gemini "High" slug the account lists: newest generation first, then the
# family rank neon > carbon > unknown > argon > hydrogen > flash (gemini-4-neon-high as of
# 2026-12-24). Families are ranked explicitly because several now share a generation. The fast
# fallback is gemini-helium-high when listed (no generation number, so it never ranks as the pin),
# else the newest gemini-*-flash-high.
# Parse --output-format json (.status / .response). Text + PTY remain fallbacks.
_agy_rank() {
  grep -oE '^gemini-[0-9]+(\.[0-9]+)?-[a-z]+-high' \
    | awk '{n=split($0,p,"-"); split(p[2],v,"."); mi=(v[2]==""?0:v[2]); f=p[3]; fl=(f=="neon")?5:(f=="carbon")?4:(f=="argon")?2:(f=="hydrogen")?1:(f=="flash")?0:3; print v[1], mi, fl, $0}' \
    | sort -k1,1n -k2,2n -k3,3n | tail -1 | awk '{print $4}'
}
resolve_agy_model() { printf '%s\n' "$1" | _agy_rank; }
resolve_agy_fast_model() {
  if printf '%s\n' "$1" | grep -qE '^gemini-helium-high([[:space:]]|$)'; then echo gemini-helium-high; return; fi
  printf '%s\n' "$1" | grep -E '^gemini-[0-9]+(\.[0-9]+)?-flash-high' | _agy_rank
}
agy_ok() {  # agy_ok <model>: one-word liveness; sets agy_needs_pty
  local model="$1" out rc response=""
  agy_needs_pty=false
  local args=(agy --print "Reply with the single word: ok" --dangerously-skip-permissions --output-format json)
  [ -n "$model" ] && args+=(--model "$model")
  out=$(rt 45 "${args[@]}" 2>/dev/null); rc=$?
  response=$(printf '%s\n' "$out" | jq -r '.response // empty' 2>/dev/null)
  if ! echo "$response" | grep -qi ok; then
    args=(agy --print "Reply with the single word: ok" --dangerously-skip-permissions)
    [ -n "$model" ] && args+=(--model "$model")
    rt 45 "${args[@]}" > "$D/agy.raw" 2>/dev/null; rc=$?
    response=$(head -5 "$D/agy.raw")
  fi
  if ! echo "$response" | grep -qi ok; then
    if [ "$rc" = "124" ] || [ -z "$response" ]; then
      out=$(python3 "$PTY_BIN" 60 "${args[@]}" 2>/dev/null | head -5)
      agy_needs_pty=true
      response=$out
    fi
  fi
  echo "$response" | grep -qi ok
}
probe_agy() {
  printf 'bt_agy_available=false\nbt_agy_needs_pty=false\nbt_agy_model=\nbt_agy_fast_model=\n' > "$D/agy.env"
  command -v agy &>/dev/null || { echo "Antigravity (agy): not installed" > "$D/agy.log"; return; }
  local listing model fast picked=""
  agy_needs_pty=false
  listing=$(rt 30 agy models 2>/dev/null) || true
  model=$(resolve_agy_model "$listing")
  fast=$(resolve_agy_fast_model "$listing")
  if agy_ok "$model"; then
    picked="$model"
  elif [ -n "$fast" ] && [ "$fast" != "$model" ] && agy_ok "$fast"; then
    picked="$fast"
  else
    echo "Antigravity (agy): empty/timeout (auth or quota)" > "$D/agy.log"
    return
  fi
  printf 'bt_agy_available=true\nbt_agy_needs_pty=%s\nbt_agy_model=%s\nbt_agy_fast_model=%s\n' "$agy_needs_pty" "$picked" "$fast" > "$D/agy.env"
  echo "Antigravity (agy): available [Google AI only; pty=$agy_needs_pty; model=${picked:-account-tier}; fast=${fast:-none}]" > "$D/agy.log"
}

# --- Codex (isolated clean-slate + ignore-user-config; primary model gpt-6.3-astra) ---
# GPT-6.3 Astra is the frontier OpenAI model for this slot (verified on Codex CLI 0.179.0).
# Fallback order: gpt-6.3-astra -> gpt-6.2-astra (CLI older than 0.177.3) -> gpt-6.2-sol -> product default.
# Usage-limit / auth errors are captured from the JSONL `error` event and reported.
probe_codex() {
  printf 'bt_codex_available=false\nbt_codex_model=gpt-6.3-astra\nbt_codex_error=\n' > "$D/codex.env"
  command -v codex &>/dev/null || { echo "Codex: not installed" > "$D/codex.log"; return; }
  local out rc model="" ver err="" raw="$D/codex.jsonl"
  ver=$(codex --version 2>/dev/null | head -1)
  for model in "gpt-6.3-astra" "gpt-6.2-astra" "gpt-6.2-sol" ""; do
    for a in 1 2; do
      local margs=()
      [ -n "$model" ] && margs=(-m "$model")
      rt 70 env CODEX_HOME="$bt_codex_home" codex exec --ephemeral --ignore-user-config --ignore-rules \
        -s read-only --json --skip-git-repo-check "${margs[@]}" -C "${TMPDIR:-/tmp}" \
        "Reply with the single word: ok" < /dev/null > "$raw" 2>/dev/null; rc=$?
      out=$(jq -rs 'map(select(.item.type? == "agent_message")) | last | .item.text // empty' "$raw" 2>/dev/null)
      err=$(jq -rs '(map(select(.type=="error" or .type=="turn.failed")) | last) as $e
                    | if $e then ($e.error.message // $e.message // $e.error // $e.type | tostring) else empty end' "$raw" 2>/dev/null)
      if [ -n "$out" ] && [ "$out" != "null" ]; then
        printf 'bt_codex_available=true\nbt_codex_model=%s\nbt_codex_error=\n' "${model:-}" > "$D/codex.env"
        break 2
      fi
      # usage limit / auth: no point retrying other models
      if printf '%s' "$err" | grep -qiE 'usage limit|quota|credits|unauthorized|not logged in|login'; then
        printf 'bt_codex_available=false\nbt_codex_model=%s\nbt_codex_error="%s"\n' "$model" "$(printf '%s' "$err" | tr -d '\n"'"'"'`$\\' | cut -c1-200)" > "$D/codex.env"
        break 2
      fi
      [ "$rc" = "124" ] && break
    done
  done
  if grep -q 'bt_codex_available=true' "$D/codex.env"; then
    # shellcheck disable=SC1090
    . "$D/codex.env"
    if [ "${bt_codex_model:-}" = "gpt-6.3-astra" ]; then
      echo "Codex: available ($ver; model=gpt-6.3-astra / GPT-6.3 Astra; isolated + --ignore-user-config)" > "$D/codex.log"
    elif [ -z "${bt_codex_model:-}" ]; then
      echo "Codex: available ($ver; product default; Astra and Sol unavailable — upgrade: npm i -g @openai/codex@latest)" > "$D/codex.log"
    else
      echo "Codex: available ($ver; model=${bt_codex_model} fallback; Astra unavailable; isolated + --ignore-user-config)" > "$D/codex.log"
    fi
  elif [ -n "$err" ]; then
    echo "Codex: unavailable ($ver) — $(printf '%s' "$err" | tr -d '\n' | cut -c1-160)" > "$D/codex.log"
  else
    echo "Codex: empty/timeout after Astra + Sol + default warm-up ($ver). npm i -g @openai/codex@latest" > "$D/codex.log"
  fi
}

# --- Grok (Grok Build; xAI fallback only; advertised default from `grok models`, fallback grok-4.7) ---
# Last live answer on grok 1.0.92 (2026-11-21) from the isolated GROK_HOME; flags rechecked on 1.0.116; Cursor still fills the xAI slot first.
resolve_grok_model() {
  local listing default cand
  listing=$(rt 30 env GROK_HOME="$bt_grok_home" GROK_DISABLE_AUTOUPDATER=1 grok models 2>/dev/null) || true
  default=$(printf '%s\n' "$listing" | sed -n 's/^Default model:[[:space:]]*//p' | head -1 | tr -d '[:space:]')
  if [ -n "$default" ]; then
    echo "$default"
    return
  fi
  for cand in grok-4.7 grok-4.6 grok-4.5 grok-build; do
    printf '%s\n' "$listing" | grep -q "$cand" && { echo "$cand"; return; }
  done
  echo "grok-4.7"
}

probe_grok() {
  printf 'bt_grok_available=false\nbt_grok_model=grok-4.7\n' > "$D/grok.env"
  command -v grok &>/dev/null || { echo "Grok: not installed" > "$D/grok.log"; return; }
  local out rc model
  model=$(resolve_grok_model)
  for a in 1 2; do
    rt 50 env GROK_HOME="$bt_grok_home" GROK_DISABLE_AUTOUPDATER=1 grok -p "Reply with the single word: ok" -m "$model" --output-format json --disable-web-search --no-subagents > "$D/grok.raw" 2>/dev/null; rc=$?
    out=$(jq -r 'select(.type!="error") | .text // empty' "$D/grok.raw" 2>/dev/null)
    if [ -n "$out" ] && [ "$out" != "null" ]; then
      printf 'bt_grok_available=true\nbt_grok_model=%s\n' "$model" > "$D/grok.env"
      break
    fi
    [ "$rc" = "124" ] && break
  done
  grep -q "bt_grok_available=true" "$D/grok.env" \
    && echo "Grok: available ($model; isolated GROK_HOME, hooks/MCP off)" > "$D/grok.log" \
    || echo "Grok: empty/unauthenticated/billing (parse JSON .message; grok login only if not a billing cap)" > "$D/grok.log"
}

# --- Cursor CLI (xAI slot primary: newest Grok "high" model Cursor lists) ---
# Uses the normal Cursor login. Guardrails: --mode ask (read-only), no --approve-mcps,
# cmux hooks gated off by env, cwd outside any repo.
cursor_bin() { command -v cursor-agent 2>/dev/null || command -v agent 2>/dev/null; }
cursor_run() { local t="$1"; shift; (cd "${TMPDIR:-/tmp}" && rt "$t" env -u CMUX_SURFACE_ID CMUX_CURSOR_HOOKS_DISABLED=1 "$@"); }
resolve_cursor_model() {
  local listing="$1"
  printf '%s\n' "$listing" \
    | grep -oE '^(cursor-)?grok-[0-9]+\.[0-9]+-high( |$)' | tr -d ' ' \
    | sed -E 's/^(cursor-)?grok-([0-9]+)\.([0-9]+)-high$/\2 \3 &/' \
    | sort -k1,1n -k2,2n | tail -1 | awk '{print $3}'
}
probe_cursor() {
  printf 'bt_cursor_available=false\nbt_cursor_model=grok-4.7-high\nbt_cursor_error=\n' > "$D/cursor.env"
  local bin; bin=$(cursor_bin)
  [ -n "$bin" ] || { echo "Cursor CLI: not installed" > "$D/cursor.log"; return; }
  local status listing model out ver raw="$D/cursor.json"
  ver=$("$bin" --version 2>/dev/null | head -1)
  status=$(cursor_run 30 "$bin" status 2>&1)
  if ! printf '%s' "$status" | grep -qi 'logged in as'; then
    printf 'bt_cursor_available=false\nbt_cursor_model=grok-4.7-high\nbt_cursor_error="not logged in"\n' > "$D/cursor.env"
    echo "Cursor CLI: installed ($ver) but not logged in (cursor-agent login)" > "$D/cursor.log"
    return
  fi
  listing=$(cursor_run 30 "$bin" --list-models 2>/dev/null) || true
  model=$(resolve_cursor_model "$listing")
  [ -n "$model" ] || model="grok-4.7-high"
  local note="" err_file="$D/cursor.err"
  local tries=0
  while [ "$tries" -lt 2 ]; do
    cursor_run 90 "$bin" -p "Reply with the single word: ok" \
      --model "$model" --output-format json --mode ask --trust --workspace "${TMPDIR:-/tmp}" \
      < /dev/null > "$raw" 2>"$err_file"
    out=$(jq -r 'select(.is_error != true) | .result // empty' "$raw" 2>/dev/null)
    if echo "$out" | grep -qi ok; then
      printf 'bt_cursor_available=true\nbt_cursor_model=%s\nbt_cursor_error=\n' "$model" > "$D/cursor.env"
      break
    fi
    # Cursor Free refuses the -high/-xhigh Grok variants (ActionRequiredError on stderr,
    # empty stdout) but includes the same generation at -medium. Step down once, with
    # a fresh attempt budget, so the recorded model is always one that was tried.
    if [ -z "$note" ] && grep -q 'unavailable on Free' "$err_file" 2>/dev/null && [ "${model%-high}" != "$model" ]; then
      model="${model%-high}-medium"; note="; Cursor Free plan, -high refused"; tries=0; continue
    fi
    tries=$((tries + 1))
  done
  if grep -q 'bt_cursor_available=true' "$D/cursor.env"; then
    echo "Cursor CLI: available ($ver; model=$model; --mode ask, cmux hooks off$note)" > "$D/cursor.log"
  else
    local err
    err=$(jq -r 'select(.is_error == true) | .result // .error // empty' "$raw" 2>/dev/null)
    [ -n "$err" ] || err=$(grep -m1 -E 'Error|error' "$err_file" 2>/dev/null)
    err=$(printf '%s' "$err" | tr -d '\n"'"'"'`$\\' | cut -c1-160)
    printf 'bt_cursor_available=false\nbt_cursor_model=%s\nbt_cursor_error="%s"\n' "$model" "$err" > "$D/cursor.env"
    echo "Cursor CLI: no answer from $model ($ver)${err:+ — $err}" > "$D/cursor.log"
  fi
}

# --- OpenCode (user's configured/default model; never hardcode a vendor id) ---
# Resolution matches "what I get when I open opencode":
#   1) opencode.json "model" (project, then global)
#   2) most recent non-free session model in local DB (TUI last-selection stand-in)
#   3) omit -m (OpenCode headless default — often a weak free model)
resolve_opencode_model() {
  local m="" cfg
  for cfg in \
    "${OPENCODE_CONFIG:-}" \
    "$PWD/opencode.json" \
    "$PWD/.opencode/opencode.json" \
    "$HOME/.config/opencode/opencode.json"
  do
    [ -n "$cfg" ] && [ -f "$cfg" ] || continue
    m=$(jq -r '.model // empty' "$cfg" 2>/dev/null)
    [ -n "$m" ] && [ "$m" != "null" ] && { echo "$m"; return; }
  done
  if command -v sqlite3 &>/dev/null && [ -f "$HOME/.local/share/opencode/opencode.db" ]; then
    m=$(sqlite3 "$HOME/.local/share/opencode/opencode.db" \
      "SELECT model FROM session WHERE model IS NOT NULL AND model != '' ORDER BY time_updated DESC LIMIT 40;" 2>/dev/null \
      | python3 -c '
import sys, json
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    try:
        m = json.loads(line)
    except Exception:
        continue
    mid = str(m.get("id") or "")
    pid = str(m.get("providerID") or "")
    if not mid:
        continue
    if mid.endswith(":free") or ":free/" in mid:
        continue
    if pid and mid.startswith(pid + "/"):
        full = mid
    elif pid:
        full = f"{pid}/{mid}"
    else:
        full = mid
    print(full)
    break
' 2>/dev/null)
    [ -n "$m" ] && { echo "$m"; return; }
  fi
  echo ""
}

probe_opencode() {
  printf 'bt_opencode_available=false\nbt_opencode_model=\nbt_opencode_variant=\n' > "$D/opencode.env"
  command -v opencode &>/dev/null || { echo "OpenCode: not installed" > "$D/opencode.log"; return; }
  local model out rc src="default" variant=""
  model=$(resolve_opencode_model)
  if [ -n "$model" ]; then
    if ( [ -f "$HOME/.config/opencode/opencode.json" ] && jq -e --arg m "$model" '(.model // "") == $m' "$HOME/.config/opencode/opencode.json" >/dev/null 2>&1 ) \
      || ( [ -f "$PWD/opencode.json" ] && jq -e --arg m "$model" '(.model // "") == $m' "$PWD/opencode.json" >/dev/null 2>&1 ); then
      src="config"
    else
      src="last-session"
    fi
  fi
  local cmd=(opencode run --standalone --format json --auto)
  local mflag="$model"
  case "$model" in *glm-5.3*) mflag="$model#max" ;; esac
  [ -n "$model" ] && cmd+=(-m "$mflag")
  cmd+=("Reply with the single word: ok")
  for a in 1 2; do
    oc_run 60 "${cmd[@]}" > "$D/opencode.raw" 2>/dev/null; rc=$?
    out=$(jq -rs 'map(select(.type=="text") | .part.text // .text // empty) | map(select(length>0)) | last // empty' "$D/opencode.raw" 2>/dev/null)
    if echo "$out" | grep -qi ok; then
      if [ -z "$model" ] && command -v sqlite3 &>/dev/null && [ -f "$HOME/.local/share/opencode/opencode.db" ]; then
        model=$(sqlite3 "$HOME/.local/share/opencode/opencode.db" \
          "SELECT model FROM session WHERE model IS NOT NULL ORDER BY time_updated DESC LIMIT 1;" 2>/dev/null \
          | python3 -c 'import sys,json; m=json.loads(sys.stdin.read() or "{}"); mid=m.get("id") or ""; pid=m.get("providerID") or "";
print(mid if (pid and mid.startswith(pid+"/")) else (f"{pid}/{mid}" if pid and mid else mid))' 2>/dev/null)
        src="headless-default"
      fi
      variant=""
      case "$model" in
        *glm-5.3*) variant="max" ;;
      esac
      printf 'bt_opencode_available=true\nbt_opencode_model=%s\nbt_opencode_variant=%s\n' "$model" "$variant" > "$D/opencode.env"
      break
    fi
    [ "$rc" = "124" ] && break
  done
  if grep -q true "$D/opencode.env"; then
    local warn=""
    case "$model" in *glm-5.3*) ;; *) warn="; WARN expected a glm-5.3 id (set \"model\": \"zai-coding-plan/glm-5.3\" in ~/.config/opencode/opencode.json)" ;; esac
    echo "OpenCode: available (model=${model:-unset}; source=$src; variant=${variant:-}; isolated XDG_CONFIG_HOME, --standalone${warn})" > "$D/opencode.log"
  else
    echo "OpenCode: found but no model responded (auth: opencode auth login; set model in ~/.config/opencode/opencode.json)" > "$D/opencode.log"
  fi
}

# --- Claude CLI (for hosts that are NOT Claude Code) ---
probe_claude() {
  local cmodel="claude-opus-5-5[1m]"
  printf 'bt_claude_cli_available=false\nbt_claude_model=%s\n' "$cmodel" > "$D/claude.env"
  command -v claude &>/dev/null || { echo "Claude CLI: not installed" > "$D/claude.log"; return; }
  # Nested sessions inside Claude Code are blocked; probe still records CLI presence.
  # Liveness: only when not already inside Claude Code.
  if [ -n "${CLAUDECODE:-}" ] || [ -n "${CLAUDE_CODE_ENTRYPOINT:-}" ]; then
    printf 'bt_claude_cli_available=false\nbt_claude_model=%s\n' "$cmodel" > "$D/claude.env"
    echo "Claude: host is Claude Code (use Task tool / braintrust:peer agent; nested claude -p blocked)" > "$D/claude.log"
    return
  fi
  local out
  out=$(rt 45 claude -p "Reply with the single word: ok" --model haiku --output-format json --no-session-persistence --safe-mode --settings '{"disableAllHooks":true}' 2>/dev/null | jq -r '.result // empty' 2>/dev/null)
  if echo "$out" | grep -qi ok; then
    printf 'bt_claude_cli_available=true\nbt_claude_model=%s\n' "$cmodel" > "$D/claude.env"
    echo "Claude CLI: available (haiku probe ok; consult model $cmodel; --safe-mode + hooks off)" > "$D/claude.log"
  else
    echo "Claude CLI: installed but not authenticated (claude /login) or nested" > "$D/claude.log"
  fi
}

probe_agy & probe_codex & probe_cursor & probe_grok & probe_opencode & probe_claude &
wait

cat "$D"/agy.log "$D"/codex.log "$D"/cursor.log "$D"/grok.log "$D"/opencode.log "$D"/claude.log 2>/dev/null
echo "Claude host path: Task tool (braintrust:peer agent) when inside Claude Code; claude -p --safe-mode otherwise"

set -a
# shellcheck disable=SC1090
. "$D/agy.env"
. "$D/codex.env"
. "$D/cursor.env"
. "$D/grok.env"
. "$D/opencode.env"
. "$D/claude.env"
set +a

# xAI slot: Cursor first, Grok CLI second; one xAI voice per consult.
if [ "${bt_cursor_available:-false}" = "true" ]; then bt_xai_via=cursor
elif [ "${bt_grok_available:-false}" = "true" ]; then bt_xai_via=grok
else bt_xai_via=; fi
echo "xAI slot: ${bt_xai_via:-unavailable}"

cat > "$D/models.env" << EOF
bt_agy_available=${bt_agy_available:-false}
bt_agy_needs_pty=${bt_agy_needs_pty:-false}
bt_agy_pty=${PTY_BIN}
bt_agy_model=${bt_agy_model:-}
bt_agy_fast_model=${bt_agy_fast_model:-}
bt_codex_available=${bt_codex_available:-false}
bt_codex_home=${bt_codex_home:-${TMPDIR:-/tmp}/bt-codex-home}
bt_codex_model=${bt_codex_model-gpt-6.3-astra}
bt_codex_error="${bt_codex_error:-}"
bt_cursor_available=${bt_cursor_available:-false}
bt_cursor_model=${bt_cursor_model:-grok-4.7-high}
bt_cursor_error="${bt_cursor_error:-}"
bt_grok_available=${bt_grok_available:-false}
bt_grok_home=${bt_grok_home:-${TMPDIR:-/tmp}/bt-grok-home}
bt_grok_model=${bt_grok_model:-grok-4.7}
bt_xai_via=${bt_xai_via:-}
bt_opencode_available=${bt_opencode_available:-false}
bt_opencode_model=${bt_opencode_model:-}
bt_opencode_variant=${bt_opencode_variant:-}
bt_opencode_config=${bt_opencode_config:-${TMPDIR:-/tmp}/bt-opencode-config}
bt_claude_cli_available=${bt_claude_cli_available:-false}
bt_claude_model="${bt_claude_model:-claude-opus-5-5[1m]}"
bt_probe_ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
bt_probe_version=1.17.3
bt_probe_in_claude_code=$( [ -n "${CLAUDECODE:-}${CLAUDE_CODE_ENTRYPOINT:-}" ] && echo true || echo false )
EOF
# Rename into place with rename(2): a plain write would follow a symlink planted at the shared /tmp path,
# and mv would move the file into a directory a symlink points at. rename replaces the link itself.
python3 -c 'import os, sys; os.replace(sys.argv[1], sys.argv[2])' "$D/models.env" /tmp/bt_models.env \
  || { echo "bt_probe: cannot write /tmp/bt_models.env; if someone else owns it, delete it and rerun" >&2; exit 1; }

echo "--- Results cached to /tmp/bt_models.env ---"
cat /tmp/bt_models.env
