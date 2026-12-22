"""Control plane for the local strata model servers.

This is the logic behind the knvtop widget's Start/Stop button and model
selector, exposed on D-Bus by service/nvstats_service.py as the
com.daevid.nvstats.Strata interface. Three mutually exclusive stacks share
the one GPU (VRAM fits exactly one model at a time):

    qwen4        :8083   model qwen4-35b-a3b-ud-iq4_xs
    uncensored   :8084   model qwen4-35b-a3b-uncensored
    nemochonk    :8085   model nemochonk-compact (Mistral 5 Nano 95B-A7B)

Each stack's start-strata.sh evicts the *other* stacks' servers before
launching its own (and checks its own port only afterwards), so every
method here pre-probes with /v1/models first: starting an already-running
stack is a no-op that never runs the script, and therefore never touches
the other stack either. All methods are safe to call repeatedly.
"""

import base64
import json
import os
import re
import subprocess
import time

HOME = os.path.expanduser("~")

STACKS = {
    "qwen4": {
        "label": "Qwen4-35B-A3B",
        "port": 8083,
        "dir": os.path.join(HOME, "playground", "ai_local",
                            "strata_qwen4-35b-a3b"),
        "model": "qwen4-35b-a3b-ud-iq4_xs",
    },
    "uncensored": {
        "label": "Qwen4-35B-A3B Uncensored",
        "port": 8084,
        "dir": os.path.join(HOME, "playground", "ai_local",
                            "strata_qwen4-35b-a3b-uncensored"),
        "model": "qwen4-35b-a3b-uncensored",
    },
    "nemochonk": {
        "label": "NemoChonk-Nano-95B-A7B Compact",
        "port": 8085,
        "dir": os.path.join(HOME, "playground", "ai_local",
                            "strata_nemochonk-compact"),
        "model": "nemochonk-compact",
    },
}
STACK_ORDER = ("qwen4", "uncensored", "nemochonk")

# /v1/models answers during the model load with data[0].status.value
# "loading", so a started server shows up as running right away. The
# "starting" flag only covers the gap between the launch script returning
# and the port first answering; keep it for this long before giving up on
# it (model load takes 1-3 min; strata's own runtime waits up to 600s).
STARTING_WINDOW = 600

# Signed update feed cache (stable channel) the strata updater keeps on
# disk. Read-only here: the widget shows the latest published versions
# next to the running stacks. Payload is base64; engine/shape versions
# live in the package URLs (strata-engine-<ver>-…, strata-q4-lite-<ver>-…,
# strata-nemochonk-<ver>-…).
FEED_PATH = os.path.join(HOME, ".local", "share", "strata", "components",
                         ".updates", "feed-models.json")
_FEED_CACHE = {"ts": 0.0, "val": None}
_FEED_TTL = 60


def _ver_tuple(v):
    return tuple(int(x) for x in v.split("."))


def _latest_versions():
    """Latest published versions from the cached feed, 60s TTL.

    Returns {app, control, engine, q4_lite, nemochonk} with version strings,
    or None when the feed cache is missing/unreadable (widget hides the line).
    """
    now = time.time()
    if _FEED_CACHE["val"] is not None and now - _FEED_CACHE["ts"] < _FEED_TTL:
        return _FEED_CACHE["val"]
    out = None
    try:
        with open(FEED_PATH) as f:
            feed = json.load(f)
        payload = json.loads(base64.b64decode(feed["payload"]))
        out = {
            "app": (payload.get("app") or {}).get("version"),
            "control": (payload.get("control") or {}).get("version"),
        }
        for src, outkey, pat in (
                ("engine", "engine", r"strata-engine-([0-9][0-9.]*)-linux-x86_64"),
                ("shape_engines", "q4_lite",
                 r"strata-q4-lite-([0-9][0-9.]*)-linux-x86_64"),
                ("shape_engines", "nemochonk",
                 r"strata-nemochonk-([0-9][0-9.]*)-linux-x86_64")):
            vers = []
            for pk in (payload.get(src) or {}).get("packages", []):
                m = re.search(pat, pk.get("url", ""))
                if m:
                    vers.append(_ver_tuple(m.group(1)))
            if vers:
                out[outkey] = ".".join(str(x) for x in max(vers))
    except Exception:
        out = None
    _FEED_CACHE["ts"] = now
    _FEED_CACHE["val"] = out
    return out


def _probe(key):
    """(running, state) for one stack. /v1/models answers during the model
    load with data[0].status.value "loading" and once the engine is up with
    "loaded"; anything else that answers counts as loaded."""
    port = STACKS[key]["port"]
    try:
        out = subprocess.run(
            ["curl", "-s", "--max-time", "2",
             "http://127.0.0.1:{}/v1/models".format(port)],
            capture_output=True, text=True, timeout=4,
        ).stdout
        data = json.loads(out)
    except Exception:
        return False, None
    if not isinstance(data, dict) or not data.get("data"):
        return False, None
    value = (data["data"][0].get("status") or {}).get("value")
    return True, value or "loaded"


def _run_script(script, timeout):
    """Run a stack script with bash. Returns (ok, one-line output).

    Output is collapsed to a single line for display in the widget's
    control strip; the full log stays in the stack's launch.log.
    """
    try:
        r = subprocess.run(
            ["bash", script], capture_output=True, text=True, timeout=timeout,
        )
    except subprocess.TimeoutExpired:
        return False, "timed out after {}s".format(timeout)
    except OSError as e:
        return False, str(e)
    out = " ".join(((r.stdout or "") + (r.stderr or "")).split())
    return r.returncode == 0, out or "exit code {}".format(r.returncode)


class StrataControl:
    """Stateful controller: remembers a recent start so the widget can show
    "starting — loading model…" during the window before the port answers."""

    def __init__(self):
        self._starting_key = None
        self._starting_ts = 0.0

    def status(self):
        """Snapshot dict for the widget. Bounded work: at most two 2s curls.

        Returns {running, state, starting, stacks:[{key, label, port, model,
        installed, running}], versions:{app, control, engine, q4_lite}}.
        running/state describe whichever stack is up (qwen4 is checked
        first); starting is set while a requested start has not yet
        produced a listening server. versions is the latest published set
        from the cached update feed (None if the feed is unreadable).
        """
        running = None
        state = None
        for key in STACK_ORDER:
            up, st = _probe(key)
            if up:
                running, state = key, st
                break

        starting = self._starting_key
        if starting and (running == starting
                         or time.time() - self._starting_ts > STARTING_WINDOW):
            self._starting_key = None
            starting = None

        stacks = []
        for key in STACK_ORDER:
            s = STACKS[key]
            stacks.append({
                "key": key,
                "label": s["label"],
                "port": s["port"],
                "model": s["model"],
                "installed": os.path.isdir(s["dir"]),
                "running": key == running,
            })
        return {
            "running": running,
            "state": state,
            "starting": starting,
            "stacks": stacks,
            "versions": _latest_versions(),
        }

    def start(self, key):
        """Start the named stack. Returns (ok, message).

        Pre-probes the target: if it is already up, report that and return
        without running anything (start-strata.sh would evict the other
        stack first and only then notice its own server is running).
        """
        if key not in STACKS:
            return False, "unknown model {!r} (expected one of {})".format(
                key, ", ".join(STACK_ORDER))
        stack = STACKS[key]
        script = os.path.join(stack["dir"], "start-strata.sh")
        if not os.path.exists(script):
            return False, "start script not found: {}".format(script)

        up, _ = _probe(key)
        if up:
            return True, "{} is already running on :{}".format(
                key, stack["port"])

        self._starting_key = key
        self._starting_ts = time.time()
        ok, out = _run_script(script, timeout=150)
        if ok:
            return True, out or "starting {} on :{} — loading model".format(
                key, stack["port"])
        self._starting_key = None
        return False, out

    def stop(self):
        """Stop whichever strata server is running. Returns (ok, message)."""
        running = None
        for key in STACK_ORDER:
            up, _ = _probe(key)
            if up:
                running = key
                break
        self._starting_key = None
        if not running:
            return True, "no strata server is running"
        script = os.path.join(STACKS[running]["dir"], "stop-strata.sh")
        if not os.path.exists(script):
            return False, "stop script not found: {}".format(script)
        ok, out = _run_script(script, timeout=120)
        if ok:
            return True, out or "stopped {}".format(running)
        return False, out