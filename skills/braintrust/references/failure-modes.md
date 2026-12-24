# Failure Modes (observed production + dogfood)

## Coverage reality from sessions

| Pattern | Frequency | Fix in skill |
|---------|-----------|--------------|
| Gemini empty / setup / sunset | High historically | **Removed Gemini.** Google = agy only |
| Grok auth / billing / MCP thrash | High | Parse JSON error object; don't recommend `grok login` for spending-limit; **default tools off**; paste evidence (Mode A/B/F) |
| Peer inherits host MCP / same tools for all | Common mistake | Specialize modes; capability block; see `capability-packaging.md` |
| Codex clean but empty evidence | Occasional | Isolation without a package → vague philosophy; pre-extract + inline |
| Vision claims to text-only peers | Occasional | One Mode E peer; others get transcription + flag vision-dependent claims |
| agy empty / hang (pre-1.1.0) | High historically | Probe bare first; PTY fallback; no gemini fallback |
| Codex off-topic / memory contamination | Documented | Isolated `CODEX_HOME` + `--ignore-user-config` + `--ignore-rules` + scratch `-C` |
| **Peer joins an agent bus (hcom) instead of answering** | Observed 2026-09-16 (grok) | Identity isolation on every CLI: `GROK_HOME`, `CODEX_HOME`, Cursor `--mode ask`, OpenCode config root, `braintrust:peer` / `--safe-mode`. agy has hooks but no switch. See "Ambient hooks" below |
| Codex stdin hang | Common in harnesses | Always `< /dev/null` |
| Codex timeout on binary-heavy tasks | Occasional | Pre-extract text artifacts; raise timeout only after context shrink |
| Probe thrash (slow cold start marks CLI down) | Historical | Parallel probe, one warm retry, timeout = down without thrash |
| **Silent empty output** (exit 0, empty stderr; host can't tell timeout from auth) | Most failures in 23 consults, Aug-Nov 2026 | `peerpanel` names every outcome (`timeout`, `empty`, `connection`, `cap`, `auth`, `cli-changed`, `model`, `hijacked`, `off-task`) and retries only the first three, once |
| Host guardrails block long inline peer commands (CC Safety Net, auto-mode classifier) | 4 of 23 consults | One short `peerpanel consult <brief>` command; no heredoc launchers |
| Host-written brief carries the host's errors to every seat | 3 documented cases (an invented link repeated by all four peers; anchored estimates; omitted sources) | Fixed brief: user's words verbatim, sources the peers read themselves, host claims labeled unverified, host view withheld |
| Grok and GLM refuse "reply with this token / check code" as an injection | Seen 2026-11-21 | Preflight ping asks a small sum with a random answer |

## Ambient hooks (hcom, cmux, herdr)

The user's real homes carry SessionStart/PreToolUse hooks and plugins that talk to an agent bus. Under those hooks a headless grok run returned `Joining the agent bus … [hcom:kemo] Here. What do you need?` with `stopReason: end_turn` and no answer. Symptoms: answer mentions "agent bus", `[hcom:…]`, "binding with --name", "identity is", or a 4-letter agent name. Fix per CLI:

| CLI | Where hcom lives | Isolation that was verified clean |
|-----|------------------|-----------------------------------|
| grok | `~/.grok/hooks/hcom.json` and `herdr.json` (SessionStart; herdr added 2026-10-28) | `GROK_HOME=$bt_grok_home` (auth + minimal config, compat scanning off) + `--no-subagents` |
| codex | `~/.codex/hooks.json` + `hcom_*` keys in `config.toml` | `CODEX_HOME=$bt_codex_home` (no `hooks.json`) + `--ignore-user-config --ignore-rules` |
| opencode | `~/.config/opencode/` → `plugins/` (hcom, herdr-agent-state.js), MCP, skills | Empty `XDG_CONFIG_HOME` + `--standalone` (2.x removed `--pure`) |
| claude | `~/.claude/settings.json` hooks, global CLAUDE.md, MCP, plugins | `braintrust:peer` agent inside Claude Code; `--safe-mode --settings '{"disableAllHooks":true}'` for `claude -p` |
| cursor | `~/.cursor/hooks.json` (cmux, hcom notice), user rules, `~/.cursor/plugins` | `--mode ask` (no shell) + `CMUX_CURSOR_HOOKS_DISABLED=1` + no `--approve-mcps`/`--plugin-dir`. hcom notice still reaches context; verified it does not change answers |
| agy | `~/.gemini/config/hooks.json` (hcom lifecycle + tool hooks, herdr; since 2026-09-23) | No switch to skip them. Verified 2026-12-24 (agy 1.6.4): headless answers clean, no hcom/herdr text. Watch for bus chatter; skip the slot if it appears |

The probe builds both isolated homes under `$TMPDIR` on every run. Never point a consult at `~/.grok` or `~/.codex`.

## Per-CLI table

### agy

| Symptom | Cause | Fix |
|---------|-------|-----|
| Empty / hang under pipe | Older TTY flush bug (#76) or quota | PTY wrapper; one retry; then skip Google slot |
| OAuth re-prompt macOS | keyringAuth 1s timeout (#51) | Keychain warm-up before call |
| Empty after success previously | Quota (#56) | Stop calling agy this session; note gap |
| Exit 0 with empty stdout | Dropped agent stream (fixed in 1.1.18) | Treat empty as failure; prefer `--output-format json` and check `.status` |
| Pinned slug 404 | Older generation retired (3.7/3.6 Flash and 3.1 Pro left in agy 1.4.0; Flash and Argon left non-Enterprise accounts by 2026-12) | Probe picks the strongest `gemini-*-high` from `agy models` and falls back to Helium High (else the newest Flash High); re-run probe |
| Google slot slow on big packages | Neon High is slower than the fast tier (Helium High, formerly Flash High) | Use `$bt_agy_fast_model` for quick checks; keep Neon for the real consult |
| Answer mentions hcom / agent bus | `~/.gemini/config/hooks.json` hcom hooks fired | No isolation switch exists. Skip the Google slot and note it; do not edit the user's hooks from a consult |

### Codex

| Symptom | Cause | Fix |
|---------|-------|-----|
| Off-topic review | Memories / global AGENTS.md / MCP | Isolated `CODEX_HOME` + `--ignore-user-config` |
| Hang startup `rc=124` | MCP boot on every exec | Isolated home with no MCP |
| `Reading additional input from stdin...` | stdin open | `< /dev/null` (line on stderr alone is OK if JSONL finished) |
| `{"type":"error","message":"You've hit your usage limit…"}` | ChatGPT plan cap (reset time in message) | Skip slot; probe stores `bt_codex_error`; wait or `CODEX_API_KEY`. Do not retry other models |
| `CODEX_FAILED: error` with no text | jq read `.error.message` only | `error` events put text on `.message`; use `$err.error.message // $err.message` |
| Hook ran inside consult | `$CODEX_HOME/hooks.json` present | Isolated home must contain only `auth.json` + one-line `config.toml` |
| `CODEX_FAILED` auth error with env not sourced | Fallback `/tmp/bt-codex-home` has no auth; probe built the home under `$TMPDIR` | `source /tmp/bt_models.env` first; fallbacks use `${TMPDIR:-/tmp}` |
| Probe lands on `gpt-6.2-sol` | Astra unavailable for this account or CLI | Expected fallback; upgrade CLI or check plan. Note the model in coverage |

### Cursor

| Symptom | Cause | Fix |
|---------|-------|-----|
| `bt_cursor_error="not logged in"` | `cursor-agent status` lacks "Logged in as" | `cursor-agent login`; xAI slot falls to Grok CLI meanwhile |
| Cursor answers empty, stderr `ActionRequiredError: Model unavailable on Free` | Cursor account on the Free plan, which only includes Grok 4.7/4.6 at fixed settings (seen 2026-11-01) | Probe steps down to `grok-X.Y-medium`; re-subscribe Cursor to get `-high` back |
| Model id rejected | Grok generation renamed or retired | Re-run probe; it picks the newest `grok-X.Y-high` from `--list-models` |
| Peer tried to run commands / edit | Ran without `--mode ask` or with `--force` | Always `--mode ask`; never `--force`, `--yolo`, `--approve-mcps`, `--plugin-dir` |
| cmux feed noise | `CMUX_SURFACE_ID` inherited | `env -u CMUX_SURFACE_ID CMUX_CURSOR_HOOKS_DISABLED=1` |

### Grok (fallback; not in active use)

| Symptom | Cause | Fix |
|---------|-------|-----|
| `AuthorizationRequired` + 403 spending-limit | Billing cap | Credits / subscription / API key; **not** re-login |
| Empty `.text` | Error object on stdout | Check `.type=="error"` first |
| Opens TUI | Missing `-p` | Always `-p` for headless |
| Model 404 on `grok-build` | Model renamed | Use the probe's `Default model:` pick (fallback `grok-4.7`) |
| Probe stuck on `grok-4.5` | Probe grepped for 4.5 while 4.6 is default | Parse `Default model:` from `grok models` |
| `grok-composer-2.5-fast` 404 | Fast id removed | Use `grok-4.5` if you want the cheaper remaining id |
| Answer is agent-bus chatter | `~/.grok/hooks/hcom.json` fired | `GROK_HOME=$bt_grok_home` (probe builds it) |
| `grok models` says "You are not authenticated" | Logged out (seen on 1.0.46) | `grok login`; until then the listing only shows `grok-4.6`/`grok-4.5` and the slot stays on Cursor |
| `--no-auto-update` missing from help | 1.0.30 hid the flag | `GROK_DISABLE_AUTOUPDATER=1` + `[cli] auto_update=false` in isolated config |

### OpenCode

| Symptom | Cause | Fix |
|---------|-------|-----|
| Slow / MCP noise | Default plugins + MCP | Empty `XDG_CONFIG_HOME` for braintrust |
| `Unrecognized flag: --pure` (or `--variant`) | OpenCode 2.x removed both | Use the isolated config root and `-m <model>#<variant>`; re-run the probe |
| Permission wait | Tools need approval | `--auto` for headless consults |
| Wrong/weak free model on headless | `run` without config `model` often picks openrouter `:free` | Set `"model"` in `~/.config/opencode/opencode.json`; probe uses last non-free session as fallback |
| Empty text events | Auth / provider down | `opencode auth list`; retry once |
| Plugin chatter in answer | Ran against the real `~/.config/opencode` | Always run under `$bt_opencode_config`; probe log says "isolated XDG_CONFIG_HOME" |
| `glm-5.3-highspeed` hangs ~80s then 429 "subscription plan does not yet include access" | Not on the Z.AI Coding Plan; error is marked retryable so OpenCode keeps retrying | Do not select highspeed; stay on `glm-5.3`. Always wrap in `timeout` |
| Resolved model is not glm-5.3 | Config `model` changed | Set `"model": "zai-coding-plan/glm-5.3"` in `~/.config/opencode/opencode.json`; probe warns |

### Claude

| Symptom | Cause | Fix |
|---------|-------|-----|
| Nested session error | `claude -p` inside Claude Code | Task tool only |
| Not logged in with `--bare` | Bare skips keychain | Drop `--bare` for consults (even when docs recommend it for CI) |
| Consult landed on Sonnet / parent model | Task inherits parent unless an agent pins model | Use `subagent_type: "braintrust:peer"` (pins `claude-opus-5-5[1m]`) |
| Hooks fired inside `claude -p` consult | User `settings.json` hooks | `--safe-mode` + `--settings '{"disableAllHooks":true}'` (keeps OAuth) |
| `claude -p` consult slow, costly, or cites your CLAUDE.md / MCP tools | `disableAllHooks` alone still loads CLAUDE.md, every MCP server and plugin (~62k tokens, 4x latency, 10x cost on 2026-10-16) | Add `--safe-mode` (claude 2.1.301+) |

## Diagnostics (only when a consult fails)

```bash
source /tmp/bt_models.env 2>/dev/null
# Re-run probe if env missing or older than ~4h
bash "${CLAUDE_PLUGIN_ROOT:-$(pwd)}/scripts/bt_probe.sh"

# agy
timeout 60 agy --print "say ok" --dangerously-skip-permissions --output-format json \
  ${bt_agy_model:+--model "$bt_agy_model"} 2>/tmp/bt_agy.err \
  | jq -r 'if .status=="SUCCESS" then .response else .error // .status end'

# codex (GPT-6.3 Astra primary; CLI 0.179.0 verified)
CODEX_HOME="${bt_codex_home:-${TMPDIR:-/tmp}/bt-codex-home}" \
  codex exec --ephemeral --ignore-user-config --ignore-rules -s read-only --json --skip-git-repo-check \
  -m "${bt_codex_model:-gpt-6.3-astra}" \
  -C "${TMPDIR:-/tmp}" "say ok" < /dev/null 2>/tmp/bt_codex.err \
  | jq -rs '(map(select(.type=="error" or .type=="turn.failed")) | last) as $e
            | if $e then ($e.error.message // $e.message) else (map(select(.item.type?=="agent_message")) | last | .item.text) end'

# cursor (xAI primary; read-only ask mode)
( cd "${TMPDIR:-/tmp}" && env -u CMUX_SURFACE_ID CMUX_CURSOR_HOOKS_DISABLED=1 \
  timeout 90 cursor-agent -p "say ok" --model "${bt_cursor_model:-grok-4.7-high}" \
  --output-format json --mode ask --trust --workspace "${TMPDIR:-/tmp}" < /dev/null ) 2>/tmp/bt_cursor.err \
  | jq -r '.result // .error'

# grok (fallback; isolated home; no hooks)
GROK_HOME="${bt_grok_home:-${TMPDIR:-/tmp}/bt-grok-home}" GROK_DISABLE_AUTOUPDATER=1 \
  grok -p "say ok" -m "${bt_grok_model:-grok-4.7}" --output-format json --disable-web-search --no-subagents 2>/tmp/bt_grok.err \
  | jq -r 'if .type=="error" then .message else .text end'

# opencode
OC_ARGS=(run --standalone --format json --auto)
oc_m="${bt_opencode_model:-}"; [[ -n "$oc_m" && -n "${bt_opencode_variant:-}" ]] && oc_m="$oc_m#$bt_opencode_variant"
[[ -n "$oc_m" ]] && OC_ARGS+=(-m "$oc_m")
env XDG_CONFIG_HOME="${bt_opencode_config:-${TMPDIR:-/tmp}/bt-opencode-config}" \
  OPENCODE_DISABLE_PROJECT_CONFIG=1 OPENCODE_DISABLE_CLAUDE_CODE=1 OPENCODE_DISABLE_AUTOUPDATE=1 \
  opencode "${OC_ARGS[@]}" "say ok" 2>/tmp/bt_opencode.err \
  | jq -rs 'map(select(.type=="text") | .part.text // .text // empty) | map(select(length>0)) | last'
```

**Always** capture stderr to `/tmp/bt_<cli>.err`, not `/dev/null`, until the call succeeds.
