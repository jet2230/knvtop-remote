# bob-side patch: nvstats HTTP strata control endpoints

`nvstats_httpd.py` in this directory is the **full patched copy** of bob's
nvstats HTTP front-end
(`bob:~/.local/share/nvstats-service/service/nvstats_httpd.py`), carrying the
strata control endpoints the remote knvtop widget's Start/Stop strip and
model selector drive:

| Endpoint | What it does |
|---|---|
| `GET /api/v1/strata/status` | `{running, state, starting, stacks:[…]}` snapshot (backend/strata_ctl.py) |
| `POST /api/v1/strata/start/<model>` | launch that strata stack (`qwen4` \| `uncensored` \| `nemochonk` since 2026-12-21); pre-probed, so starting an already-running stack is a no-op that never touches the other stacks |
| `POST /api/v1/strata/stop` | stop whichever strata server is up |

The POSTs require `X-Nvstats-Control: 1` and reject any `Origin` header
(blocks drive-by browser CSRF; the widget's QML XHR and curl are unaffected).
Per-process kill/restart stays unexposed. The API remains **loopback-only** —
reachable from LAN machines only through their per-machine SSH tunnels
(`bob-nvstats-tunnel`: 127.0.0.1:18039 → bob 127.0.0.1:8039).

This reuses the control plane bob already has from the local build's guide
§5 (`backend/strata_ctl.py` + the `com.daevid.nvstats.Strata` D-Bus
interface); the HTTP endpoints are a thin wrapper over the same
`StrataControl` class, so start/stop semantics (eviction, pre-probing, the
"starting" window) are identical on both transports.

## Deploy (on bob)

bob's nvstats-service is **not** a git checkout — back the file up first:

```sh
ssh bob@192.168.0.76
cp ~/.local/share/nvstats-service/service/nvstats_httpd.py \
   ~/.local/share/nvstats-service/service/nvstats_httpd.py.bak-pre-strata-ctl
```

From the machine holding this repo:

```sh
scp system_updates/knvtop-remote/bob-side/nvstats_httpd.py \
    bob@192.168.0.76:~/.local/share/nvstats-service/service/nvstats_httpd.py
ssh bob@192.168.0.76 'systemctl --user restart nvstats.service'
```

## Verify (safe calls only)

```sh
# from any tunnel machine (atticpc/laptop), through the tunnel:
curl -s http://127.0.0.1:18039/api/v1/strata/status | head -c 300
# expect {"running":"qwen4","state":"loaded",...} (or running:null)

curl -s -X POST -H 'X-Nvstats-Control: 1' \
     http://127.0.0.1:18039/api/v1/strata/start/qwen4
# expect {"ok":true,"message":"qwen4 is already running on :8083"}  (no-op)

curl -s -X POST -H 'X-Nvstats-Control: 1' \
     http://127.0.0.1:18039/api/v1/strata/start/bogus
# expect {"ok":false,"message":"unknown model 'bogus' ..."}

# CSRF gate check — no header, expect 403:
curl -s -o /dev/null -w '%{http_code}\n' -X POST \
     http://127.0.0.1:18039/api/v1/strata/stop
```

Do **not** test `stop` or starting the *other* model while an AI session is
being served by the running server — it kills the session mid-turn (the
assistant answering you may well be running on :8083 itself).

## Rollback

```sh
ssh bob@192.168.0.76 'cp ~/.local/share/nvstats-service/service/nvstats_httpd.py.bak-pre-strata-ctl \
    ~/.local/share/nvstats-service/service/nvstats_httpd.py && systemctl --user restart nvstats.service'
```

## Telemetry companion patch: `nvstats_poll.py` (2026-12-11)

`nvstats_poll.py` in this directory is bob's patched process poller
(`bob:~/.local/share/nvstats-service/backend/nvstats_poll.py`). The stock
`strata_metrics()` polled a **hardcoded** `127.0.0.1:8083/metrics`, so while
the *uncensored* stack (:8084) was the one running, the strata card lost its
`tok_s` / `state` / queue / cache-hit fields and the widget showed only the
muted `0.0 tok/s`. The patch makes it poll **8083, then 8084, then 8085**
(nemochonk, since 2026-12-21) and use the first that answers (the stacks are
mutually exclusive, so at most one does).

Deploy / rollback on bob:

```sh
scp system_updates/knvtop-remote/bob-side/nvstats_poll.py \
    bob@192.168.0.76:~/.local/share/nvstats-service/backend/nvstats_poll.py
ssh bob@192.168.0.76 'systemctl --user restart nvstats.service'
# rollback (pre-patch copy is kept next to the live file on bob):
ssh bob@192.168.0.76 'cp ~/.local/share/nvstats-service/backend/nvstats_poll.py.bak-pre-strata-ports \
    ~/.local/share/nvstats-service/backend/nvstats_poll.py && systemctl --user restart nvstats.service'
```

Verify: `curl -s "http://127.0.0.1:18039/api/v1/sample?full=1"` while a strata
model runs — the `llm.strata[0]` entry must carry `model`, `state` and a
numeric `tok_s` while generating. The widget shows the **live** tok/s (green)
while `state` is `"generating"` and the last finished request's decode speed
(muted grey, 0.0 until a request has finished) when idle.

## Telemetry patch: context-window fill (2026-12-12)

`strata_metrics()` also returns `max_context` (the engine's context window,
from `/metrics` `engine.max_context`) and `ctx_tokens` — the tokens currently
in the conversation's context: the live prompt (+ tokens generated so far)
while a request is running, the last finished request's prompt + output when
idle. The widget renders this next to tok/s in gold, e.g. `109.4k/256k ctx`.
Deployed to bob 2026-12-12 (same scp + restart as above).

## Telemetry patch: monitor-tab stats (2026-12-22)

`strata_metrics()` gained the figures the web Monitor tab shows on its
**Model** and **Speed** cards, so the strata card carries the same run
averages the monitor does (plasmoid **1.5.4**):

- `avg_decode_tok_s` / `avg_prefill_tok_s` — the run's token-weighted
  averages from the server's `totals` (the monitor's "Decode · run
  average" / "Prefill · run average"). Same formulas as the monitor's
  `renderMonitor`: decode = `output_tokens / (decode_ms/1000)` (null when
  every request returned one token, `output == requests`); prefill counts
  only the tokens actually read (`prompt_tokens - reused`, cache reuse left
  out).
- `phase` — the live phase string while generating (e.g. "writing a tool
  call: Bash"); the card shows it in place of the bare state word.
- `total_prompt_tokens` / `total_reused` — for the prompt-reuse percentage
  the monitor's model card shows ("Prompt reused 38%").
- `since` — the run's start epoch (the monitor's "Since HH:MM").

The widget's strata-card subtitle now reads, e.g.:

    user: bob   writing a tool call: Bash   queued: 1   decode avg: 146.9 tok/s
    prefill avg: 3598 tok/s   prompt reuse: 38%   1,097 req · 1,090,483 tok out
    since 14:09   pid: 4452

(all in one wrapped line; the previous `cache hit`/`N req / Nk tok out`
segment is replaced by the richer monitor figures above). Deployed to bob
2026-12-22 (same scp + restart as above; backup
`nvstats_poll.py.bak-20261222-monitor-stats`).

**State colour** (2026-12-22, same 1.5.4): the subtitle's state word (or
the live `phase` while generating) is rendered in the state's colour via a
`<font color>` span — generating green `#34d399`, reading blue `#3aa9ff`,
queued amber `#f5b53d`, error red `#ff5a6e`, everything else (idle /
unloaded / loading) muted grey `#8e979f` — mirroring the web Monitor's
state badges / header pill (dark-theme tokens). `main.qml` builds the
span with `strataStateColor(state, queued)` and sets the card's
`subtitleAccent`; `LlmCard.qml` switches the subtitle `Text` to
`Text.StyledText` only when `subtitleAccent` is set, so the other engines'
plain-text subtitles are untouched.

**bob's desktop widget** (2026-12-22): bob's installed plasmoid was at the
1.5.3 baseline (byte-identical to the repo build), so the repo's
`main.qml` / `LlmCard.qml` / `metadata.json` were scp'd straight across
(backups `*.bak-20261222-monitor-stats` next to each file) and bob's
`plasma-plasmashell.service` restarted — no QML errors in the journal.
Bob's backend already served the new fields, so the strata card renders
the coloured state word + monitor figures immediately.

⚠ **Restarting `nvstats.service` kills the strata model server** when strata
was started through the control endpoint: it runs inside nvstats's systemd
cgroup (`app.slice/nvstats.service`), so `systemctl --user restart` takes it
down with the service (observed 2026-12-12: killed 17:28:47 during a poller
deploy, serving again 17:29:12). In-flight agent sessions on bob die
mid-turn. Deploy when idle, and re-check the strata card afterwards (or
Start it again from the widget).

## Control-plane companion: `strata_ctl.py` — latest-versions line (2026-12-16)

`strata_ctl.py` in this directory is the full patched copy of bob's
`~/.local/share/nvstats-service/backend/strata_ctl.py` — the strata control
plane the endpoints above wrap (bob's local-build guide §5a is the canonical
source; the copy is vendored so the remote build stays self-contained).
Since 2026-12-16 it also reads strata's cached signed update feed on bob
(`~/.local/share/strata/components/.updates/feed-models.json`, base64
payload, 60 s TTL) and adds

    "versions": {"app": …, "control": …, "engine": …, "q4_lite": …}

to the `/api/v1/strata/status` reply — the data behind the widget's grey
`latest: …` line under the strata status text (plasmoid **1.5.2**).
`None` when the feed cache is missing/unreadable; the widget hides the line
then. Engine/q4-lite versions are parsed from the package URLs
(`strata-engine-<ver>-…`, `strata-q4-lite-<ver>-…`); app/control come
straight from the feed payload.

Deploy on bob (⚠ same restart caveat as above — do it while idle):

```sh
scp system_updates/knvtop-remote/bob-side/strata_ctl.py \
    bob@192.168.0.76:~/.local/share/nvstats-service/backend/strata_ctl.py
ssh bob@192.168.0.76 'systemctl --user restart nvstats.service'
```

Pre-patch backup on bob: `strata_ctl.py.bak-20261216-versions` (rollback =
restore it + restart). Verify through any machine's tunnel:

```sh
curl -s http://127.0.0.1:18039/api/v1/strata/status | grep -o '"versions":{[^}]*}'
# expect e.g. "versions":{"app":"0.2.36","control":"0.1.87","engine":"0.1.84","q4_lite":"0.1.85"}
```
