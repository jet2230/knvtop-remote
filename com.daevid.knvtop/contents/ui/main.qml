import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import org.kde.plasma.core as PlasmaCore
import org.kde.plasma.components as PlasmaComponents
import org.kde.kirigami as Kirigami
import org.kde.plasma.plasmoid
import org.kde.plasma.workspace.dbus as PlasmaDBus

PlasmoidItem {
    id: root

    readonly property bool inPanel: [
        PlasmaCore.Types.TopEdge,
        PlasmaCore.Types.RightEdge,
        PlasmaCore.Types.BottomEdge,
        PlasmaCore.Types.LeftEdge,
    ].includes(Plasmoid.location)

    Plasmoid.backgroundHints: PlasmaCore.Types.DefaultBackground

    property var gpu: ({ util: null, mem_used: null, mem_total: null,
                          temp: null, power_w: null, power_cap_w: null })
    property var sys: ({ ram_used: 0, ram_total: 0, swap_used: 0, swap_total: 0,
                          load1: 0, load5: 0, load15: 0, cpu: null })
    // NPU: null on hosts without one, so every NPU element below stays hidden.
    // Present but unreadable keeps the ring and legend and shows N/A.
    property var npu: null
    readonly property bool hasNpu: !!(npu && npu.present)
    readonly property bool npuReadable: hasNpu && !!npu.readable
    property var llama: []
    property var ollama: []
    property var vllm: []
    property var sglang: []
    property var tgi: []
    property var flm: []
    property var strata: []
    property var ollamaModels: []
    property var gpuProcs: []
    property string currentUser: ""
    property bool canKillAll: false

    // ---- bob power control (strip under the title) -----------------------
    // Driven by the bobpower helper on THIS machine (127.0.0.1:18040,
    // systemd user unit bobpower.service — install: system_updates/
    // bobpower/install.sh): WoL wake, SSH shutdown. bobOnline mirrors
    // needsSetup's debounce (green unless telemetry failed 3 polls in a
    // row) so plasmashell startup doesn't flash "unreachable".
    readonly property bool bobOnline: failedPollCount < 3
    property bool powerBusy: false
    property string powerMsg: ""
    property string powerError: ""

    // ---- strata engine control (popup strip) -----------------------------
    // Mirrors bob's local build (knettop-setup-guide.md §5): which stack is
    // up, whether a start is still loading its model, and the stack list —
    // polled from bob's nvstats HTTP control endpoints every 5s through the
    // same SSH tunnel as the telemetry. The defaults render before the
    // first status poll lands and double as the fallback shape if bob's
    // service predates the control endpoints.
    property var strataCtl: ({
        running: null, state: null, starting: null, versions: null,
        stacks: [
            { key: "qwen4", label: "Qwen4-35B-A3B", port: 8083,
              model: "qwen4-35b-a3b-ud-iq4_xs", installed: true, running: false },
            { key: "uncensored", label: "Qwen4-35B-A3B Uncensored", port: 8084,
              model: "qwen4-35b-a3b-uncensored", installed: true, running: false },
            { key: "nemochonk", label: "NemoChonk-Nano-95B-A7B Compact", port: 8085,
              model: "nemochonk-compact", installed: true, running: false },
        ],
    })
    // Model the Start button launches, persisted via config/main.xml.
    // Only meaningful while no server is running: starting one model
    // while another is up would evict it (VRAM fits exactly one).
    property string strataSelected:
        Plasmoid.configuration.strataModel === "uncensored" ? "uncensored"
        : Plasmoid.configuration.strataModel === "nemochonk" ? "nemochonk"
        : "qwen4"
    property bool strataBusy: false
    property string strataError: ""

    function matchesFilters(entry) {
        var user = Plasmoid.configuration.filterUser
        if (user && user !== "All Users" && entry.user !== user) return false
        // Type filter: with every box checked (the default) nothing is filtered.
        // Otherwise an entry must match at least one checked type. Without an NPU
        // the NPU box doesn't exist, so it counts as checked.
        var wantGraphic = Plasmoid.configuration.filterGraphic
        var wantCompute = Plasmoid.configuration.filterCompute
        var wantNpu = Plasmoid.configuration.filterNpu || !root.hasNpu
        if (!(wantGraphic && wantCompute && wantNpu)) {
            var t = entry.type || []
            var ok = (wantGraphic && t.indexOf("graphic") !== -1)
                  || (wantCompute && t.indexOf("compute") !== -1)
                  || (wantNpu && root.hasNpu && t.indexOf("npu") !== -1)
            if (!ok) return false
        }
        return true
    }

    // ONE process list, not two separate views: every GPU-touching process
    // (gpuProcs) merged by pid with the recognized-by-name LLM entries
    // (llama/ollama/vllm/SGLang/TGI), which may not even show up in gpuProcs at all
    // (e.g. a pure HTTP router in front of the real GPU workers has no
    // open DRM fd of its own). "AI/LLM processes only" narrows this one
    // list down to entries with a recognized kind; it does not switch to
    // a different, disjoint list.
    readonly property var unifiedProcs: {
        var byPid = {}
        for (var i = 0; i < root.gpuProcs.length; i++) {
            var g = root.gpuProcs[i]
            byPid[g.pid] = Object.assign({ kind: null }, g)
        }
        function layer(list, kind) {
            for (var j = 0; j < list.length; j++) {
                var e = list[j]
                byPid[e.pid] = Object.assign({}, byPid[e.pid] || {}, e, { kind: kind })
            }
        }
        layer(root.llama.filter(function(l) { return l.model }), "llama")
        layer(root.ollama, "ollama")
        layer(root.vllm.filter(function(v) { return v.model }), "vllm")
        layer(root.sglang.filter(function(s) { return s.model }), "sglang")
        layer(root.tgi.filter(function(t) { return t.model }), "tgi")
        layer(root.flm.filter(function(f) { return f.model }), "flm")
        layer(root.strata, "strata")
        var out = []
        for (var pid in byPid) out.push(byPid[pid])
        return out
    }

    readonly property var visibleProcs: {
        var list = root.unifiedProcs
        if (Plasmoid.configuration.llmOnly)
            list = list.filter(function(p) { return p.kind !== null })
        list = list.filter(root.matchesFilters)
        // Stable order is what keeps cards from shuffling under a scroll:
        // this list is rebuilt from scratch every poll tick (a fresh
        // /proc scan, JS object key order isn't a reliable proxy for
        // "same as last tick"), so without an explicit sort the Repeater
        // sees a different-looking array each second even when the same
        // processes are still running.
        list.sort(function(a, b) { return a.pid - b.pid })
        return list
    }

    readonly property int windowSize: 21
    property var histUtil: []
    property var histMem: []
    property var histTemp: []
    property var histPower: []
    property var histCpu: []
    property var histNpu: []
    // arrival time (ms) of each history point, for smooth time-based scrolling
    property var histTimes: []
    property int revision: 0

    property bool pollerAlive: false
    property int failedPollCount: 0
    // A few consecutive failures (not one) before showing the setup panel
    // -- avoids a flash of "not installed" during normal plasmashell
    // startup while the very first D-Bus call is still in flight.
    readonly property bool needsSetup: failedPollCount >= 3

    readonly property int tempMax: 100
    readonly property double tempFloor: 30

    // Muted secondary text: theme-aware (unlike the compact widget/graph/
    // cards, which sit on their own fixed dark Rectangle and use fixed
    // colors on purpose) since the ring row and stats row sit directly on
    // Plasma's own popup background, which follows the system color scheme.
    readonly property color mutedTextColor: Qt.rgba(
        Kirigami.Theme.textColor.r, Kirigami.Theme.textColor.g,
        Kirigami.Theme.textColor.b, 0.65)

    // line visibility toggles — persisted via config/main.xml (Plasmoid.configuration)
    // so a toggle sticks across sessions, not just plain local properties

    function fmt(v, suffix, digits) {
        if (v === null || v === undefined) return "N/A";
        return Number(v).toFixed(digits === undefined ? 0 : digits) + (suffix || "");
    }

    // Token count in k notation for the strata ctx readout: 68853 ->
    // "68.9k", 262144 -> "256k"; null (no request yet) -> en-dash.
    function fmtTok(v) {
        if (v === null || v === undefined) return "–";
        if (v >= 1000) return (Math.round(v / 100) / 10) + "k";
        return String(v);
    }

    // Plain comma-grouped count for the strata run totals (matches the web
    // monitor's fmt()): 91814183 -> "91,814,183"; null -> en-dash.
    function fmtNum(v) {
        if (v === null || v === undefined) return "–";
        return Math.round(Number(v)).toLocaleString(Qt.locale(), "f", 0);
    }

    // Seconds-since-epoch as "14:09" for the strata "since" readout; null ->
    // en-dash. Matches the web monitor's model-card "Since HH:MM".
    function fmtClock(v) {
        if (v === null || v === undefined) return "–";
        return Qt.formatTime(new Date(v * 1000), "HH:mm");
    }

    // Strata state -> colour, mirroring the web Monitor's state badges /
    // header pill (dark-theme tokens): generating = accent green, reading =
    // info blue, queued = warn amber, error = danger red, everything else
    // (idle/unloaded/loading/unknown) = the muted grey the subtitle uses.
    // Returns a hex string for the <font color> span in the strata subtitle.
    function strataStateColor(state, queued) {
        if (queued > 0) return "#f5b53d";        // queued (warn)
        switch (state) {
        case "generating": return "#34d399";     // generating (accent)
        case "reading":    return "#3aa9ff";     // reading (info)
        case "error":      return "#ff5a6e";     // error (danger)
        default:           return "#8e979f";     // idle / unloaded / unknown (muted)
        }
    }

    // "   device: NPU|GPU", only on hosts that have an NPU (otherwise nothing,
    // so GPU-only setups stay uncluttered).
    function deviceTag(entry) {
        if (!root.hasNpu) return "";
        var onNpu = entry.kind === "flm" || (entry.type && entry.type.indexOf("npu") !== -1);
        return "   device: " + (onNpu ? "NPU" : "GPU");
    }

    function mb(v) {
        if (v === null || v === undefined) return "N/A";
        return (v / 1024).toFixed(1) + " GiB";
    }

    function bytes(v) {
        if (v === null || v === undefined) return "N/A";
        return (v / 1073741824).toFixed(1) + " GiB";
    }

    function pctNorm(v, floor, max) {
        if (v === null || v === undefined) return 0;
        var p = (v - floor) * 100 / (max - floor);
        return Math.max(0, Math.min(100, p));
    }

    function latest(arr) {
        if (!arr || arr.length === 0) return 0;
        var v = arr[arr.length - 1];
        return v === null || v === undefined ? 0 : Number(v);
    }

    function pushSample(s) {
        if (s.gpu) gpu = s.gpu;
        if (s.sys) sys = s.sys;
        npu = s.npu || null;
        if (s.llm) {
            llama = s.llm.llama || [];
            ollama = s.llm.ollama || [];
            vllm = s.llm.vllm || [];
            sglang = s.llm.sglang || [];
            tgi = s.llm.tgi || [];
            flm = s.llm.flm || [];
            strata = s.llm.strata || [];
            ollamaModels = s.llm.ollama_models || [];
        }
        gpuProcs = s.gpu_procs || [];
        if (s.current_user) currentUser = s.current_user;
        if (s.can_kill_all !== undefined) canKillAll = s.can_kill_all;
        function push(arr, v) {
            arr.push(v === null || v === undefined ? null : Number(v));
            // a few points beyond the visible window stay in the buffer so the
            // line keeps running off the left edge instead of snapping
            while (arr.length > windowSize + 4) arr.shift();
        }
        push(histUtil, gpu.util);
        push(histMem, (gpu.mem_used !== null && gpu.mem_total)
                      ? gpu.mem_used * 100 / gpu.mem_total : null);
        push(histTemp, gpu.temp);
        var pwrMax = gpu.power_cap_w || 100;
        push(histPower, (gpu.power_w !== null)
                         ? Math.min(100, gpu.power_w * 100 / pwrMax) : null);
        push(histCpu, sys.cpu);
        push(histNpu, npuReadable ? npu.util : null);
        push(histTimes, Date.now());
        revision++;
    }

    // REMOTE variant: the HTTP API deliberately exposes no control
    // endpoints, so this just retries the poll instead of restarting a
    // daemon on bob.
    function restartPoller() {
        failedPollCount = 0;
        root.poll();
    }

    // REMOTE variant: process control is disabled. The HTTP API is
    // read-only by design (no kill/restart endpoints), and the card
    // buttons are hidden via killable/restartable below.
    function procAction(verb, pid) {
        console.warn("knvtop-remote: process control is disabled in this build");
    }

    function killProcess(pid) { procAction("kill", pid) }
    function restartProcess(pid) { procAction("restart", pid) }

    // ---- bob power control -----------------------------------------------
    // verb is "on" (WoL) or "off" (SSH shutdown). POSTs carry the
    // X-Bobpower-Control header the helper requires (blocks drive-by
    // browser requests). The helper runs on THIS machine — if it's not
    // installed here, status 0 and the error line says so.
    function powerAction(verb) {
        var xhr = new XMLHttpRequest();
        xhr.open("POST", "http://127.0.0.1:18040/power/" + verb, true);
        xhr.timeout = 20000;
        powerBusy = true;
        powerMsg = "";
        powerError = "";
        xhr.setRequestHeader("X-Bobpower-Control", "1");
        xhr.onreadystatechange = function() {
            if (xhr.readyState !== XMLHttpRequest.DONE) return;
            powerBusy = false;
            if (xhr.status === 200) {
                try {
                    var r = JSON.parse(xhr.responseText);
                    if (r.ok) { powerMsg = r.message || "done"; powerError = ""; }
                    else { powerError = r.message || "failed"; powerMsg = ""; }
                } catch (e) {
                    powerError = "bad response from the bobpower helper";
                }
            } else if (xhr.status === 0) {
                powerError = "bobpower helper not reachable — install system_updates/bobpower on this machine (listens on 127.0.0.1:18040)";
            } else {
                powerError = "bobpower helper HTTP " + xhr.status;
            }
            console.warn("knvtop-remote: power " + verb + " ->", xhr.status, xhr.responseText);
        };
        xhr.send();
    }

    // Open an agent session (Hermes/Claude) for whichever strata model is
    // currently running: the bobpower helper on THIS machine launches the
    // matching wrapper in a terminal window (qwen4/uncensored ->
    // models/strata-qwen4-35b-a3b[-uncensored]-<name>.sh, nemochonk ->
    // models/strata-nemochonk-compact-<name>.sh) — the wrappers are
    // interactive CLI sessions, so they need a real TTY. Only meaningful
    // while a model is up.
    function agentAction(name) {
        var stack = root.strataCtl.running;
        if (!stack) return;
        var xhr = new XMLHttpRequest();
        xhr.open("POST", "http://127.0.0.1:18040/agent/" + stack + "/" + name, true);
        xhr.timeout = 15000;
        strataBusy = true;
        xhr.setRequestHeader("X-Bobpower-Control", "1");
        xhr.onreadystatechange = function() {
            if (xhr.readyState !== XMLHttpRequest.DONE) return;
            strataBusy = false;
            if (xhr.status === 200) {
                try {
                    var r = JSON.parse(xhr.responseText);
                    root.strataError = r.ok ? "" : (r.message || "launch failed");
                } catch (e) {
                    root.strataError = "bad response from the bobpower helper";
                }
            } else if (xhr.status === 0) {
                root.strataError = "bobpower helper not reachable — install system_updates/bobpower on this machine (listens on 127.0.0.1:18040)";
            } else {
                root.strataError = "bobpower helper HTTP " + xhr.status;
            }
            console.warn("knvtop-remote: agent " + stack + "/" + name + " ->", xhr.status, xhr.responseText);
        };
        xhr.send();
    }

    // ---- strata engine control --------------------------------------------
    // Same behaviour as bob's local build (knettop-setup-guide.md §5c),
    // over HTTP instead of D-Bus: GET /api/v1/strata/status,
    // POST /api/v1/strata/start/<model>, POST /api/v1/strata/stop — all
    // through the existing SSH tunnel (127.0.0.1:18039 -> bob :8039).
    // "Label  (:port)" for a stack key, for the status line and tooltips.
    function strataLabelFor(key) {
        var stacks = root.strataCtl.stacks || []
        for (var i = 0; i < stacks.length; i++)
            if (stacks[i].key === key)
                return stacks[i].label + "  (:" + stacks[i].port + ")"
        return key || "strata"
    }

    // Derived, not stored: the 5s status poll keeps strataCtl fresh and
    // this follows it. Amber while a start is loading its model, green
    // once the server answers "ready", grey when nothing is running.
    readonly property string strataStatusText: {
        if (root.strataCtl.starting)
            return "Starting " + root.strataLabelFor(root.strataCtl.starting)
                 + " — loading model, this takes 1–3 min…"
        if (root.strataCtl.running)
            return root.strataCtl.state === "loading"
                 ? root.strataLabelFor(root.strataCtl.running) + " — loading model…"
                 : root.strataLabelFor(root.strataCtl.running) + " — running"
        return "strata server stopped"
    }

    // Latest published versions from bob's cached update feed (strata_ctl
    // adds `versions` to /api/v1/strata/status; older services omit it and
    // the line stays hidden). One line under the status text.
    readonly property string strataVersionsText: {
        var v = root.strataCtl.versions
        if (!v) return ""
        var parts = []
        if (v.app) parts.push("app " + v.app)
        if (v.control) parts.push("control " + v.control)
        if (v.engine) parts.push("engine " + v.engine)
        if (v.q4_lite) parts.push("q4-lite " + v.q4_lite)
        if (v.nemochonk) parts.push("nemochonk " + v.nemochonk)
        return parts.length > 0 ? "latest: " + parts.join(" · ") : ""
    }

    // verb is "status", "start" or "stop". Start's model rides in the URL
    // path (/api/v1/strata/start/<model>), mirroring the D-Bus interface's
    // no-arguments design.
    function strataAction(verb, model) {
        var isStatus = verb === "status"
        var xhr = new XMLHttpRequest();
        if (isStatus) {
            xhr.open("GET", "http://127.0.0.1:18039/api/v1/strata/status", true);
            xhr.timeout = 10000;
        } else {
            var path = "/api/v1/strata/" + verb
            if (verb === "start") path += "/" + (model || root.strataSelected)
            xhr.open("POST", "http://127.0.0.1:18039" + path, true);
            // Start can take a while on the eviction path (stop the other
            // server, sleep 5, launch); bob's controller caps its script
            // runs at 150s.
            xhr.timeout = 170000;
            xhr.setRequestHeader("X-Nvstats-Control", "1");
            root.strataBusy = true;
        }
        xhr.onreadystatechange = function() {
            if (xhr.readyState !== XMLHttpRequest.DONE) return;
            if (!isStatus) root.strataBusy = false;
            if (xhr.status === 200) {
                try {
                    var r = JSON.parse(xhr.responseText);
                    if (isStatus) {
                        root.strataCtl = r;
                        root.strataError = "";
                    } else {
                        // {ok, message}: a failure message shows red under
                        // the status line, same as bob's local build.
                        root.strataError = r.ok ? "" : (r.message || "failed");
                        if (!r.ok) console.warn("knvtop-remote: strata " + verb + " failed:", r.message);
                    }
                } catch (e) {
                    if (!isStatus) root.strataError = "bad response from bob's control API";
                    console.warn("knvtop-remote: strata " + verb + " JSON parse failed:", e);
                }
            } else {
                // Status failures stay silent (bob off / tunnel down shows
                // in the power strip + setup panel, not here). Action
                // failures get a line and a status resync.
                if (!isStatus) {
                    root.strataError = "HTTP " + xhr.status
                        + (xhr.status === 0 ? " (tunnel down?)" : "")
                    root.strataAction("status")
                }
                console.warn("knvtop-remote: strata " + verb + " failed:", xhr.status);
            }
        };
        xhr.send();
    }

    // REMOTE variant: poll bob's nvstats HTTP API through the SSH tunnel
    // (laptop 127.0.0.1:18039 -> bob 127.0.0.1:8039; systemd user unit
    // bob-nvstats-tunnel). The ?full=1 payload is the same full sample
    // the local D-Bus Sample.Get returns, so pushSample() is unchanged.
    function poll() {
        var xhr = new XMLHttpRequest();
        xhr.open("GET", "http://127.0.0.1:18039/api/v1/sample?full=1", true);
        xhr.timeout = 5000;
        xhr.onreadystatechange = function() {
            if (xhr.readyState !== XMLHttpRequest.DONE) return;
            if (xhr.status === 200) {
                try {
                    pushSample(JSON.parse(xhr.responseText));
                    pollerAlive = true;
                    failedPollCount = 0;
                } catch (e) {
                    pollerAlive = false;
                    failedPollCount++;
                }
            } else {
                // status 0 = tunnel/network failure, 503 = service starting
                pollerAlive = false;
                failedPollCount++;
            }
        };
        xhr.send();
    }

    Timer {
        interval: 1000
        repeat: true
        running: true
        onTriggered: root.poll()
    }

    // Keep the strata control strip fresh (which server is up, loading vs
    // ready, start progress) on its own cadence — the 1s telemetry poll
    // only carries strata metrics while a server is already running.
    // Failures (bob off, tunnel down) stay silent; the power strip and
    // setup panel carry the unreachable state instead.
    Timer {
        interval: 5000
        repeat: true
        running: true
        triggeredOnStart: true
        onTriggered: root.strataAction("status")
    }

    // ---- compact: overlaid graph + clickable legend -------------------
    compactRepresentation: Item {
        Layout.fillWidth: inPanel
        Layout.fillHeight: inPanel
        Layout.minimumWidth: inPanel ? 160 : 280
        Layout.minimumHeight: inPanel ? 50 : 120
        Layout.preferredWidth: inPanel ? 220 : 360
        Layout.preferredHeight: inPanel ? 70 : 160
        width: inPanel ? 220 : 360
        height: inPanel ? 70 : 160

        Rectangle {
            anchors.fill: parent
            anchors.margins: 2
            color: "#101418"
            radius: 3

            Item {
                id: graphArea
                anchors.fill: parent
                anchors.bottomMargin: 12

                Sparkline {
                    anchors.fill: parent
                    visible: Plasmoid.configuration.showGpu
                    values: root.histUtil; times: root.histTimes; windowSec: root.windowSize - 1
                    revision: root.revision
                    maximum: 100
                    lineColor: "#4d9fff"
                    capacity: root.windowSize
                }
                Sparkline {
                    anchors.fill: parent
                    visible: Plasmoid.configuration.showMem
                    values: root.histMem; times: root.histTimes; windowSec: root.windowSize - 1
                    revision: root.revision
                    maximum: 100
                    lineColor: "#e8c33a"
                    capacity: root.windowSize
                }
                Sparkline {
                    anchors.fill: parent
                    visible: Plasmoid.configuration.showTemp
                    values: root.histTemp; times: root.histTimes; windowSec: root.windowSize - 1
                    revision: root.revision
                    maximum: root.tempMax
                    lineColor: "#b07fe8"
                    capacity: root.windowSize
                }
                Sparkline {
                    anchors.fill: parent
                    visible: Plasmoid.configuration.showPower
                    values: root.histPower; times: root.histTimes; windowSec: root.windowSize - 1
                    revision: root.revision
                    maximum: 100
                    lineColor: "#3ddc84"
                    capacity: root.windowSize
                }
                Sparkline {
                    anchors.fill: parent
                    visible: Plasmoid.configuration.showCpu
                    values: root.histCpu; times: root.histTimes; windowSec: root.windowSize - 1
                    revision: root.revision
                    maximum: 100
                    lineColor: "#ff8c42"
                    capacity: root.windowSize
                }
                Sparkline {
                    anchors.fill: parent
                    visible: root.npuReadable && Plasmoid.configuration.showNpu
                    values: root.histNpu; times: root.histTimes; windowSec: root.windowSize - 1
                    revision: root.revision
                    maximum: 100
                    lineColor: "#ec60a0"
                    capacity: root.windowSize
                }

                MouseArea {
                    anchors.fill: parent
                    cursorShape: Qt.PointingHandCursor
                    onClicked: root.expanded = !root.expanded
                }
            }

            // clickable legend
            Row {
                anchors.bottom: parent.bottom
                anchors.left: parent.left
                anchors.leftMargin: 4
                spacing: 4

                Repeater {
                    model: [
                        { label: "GPU", color: "#4d9fff", prop: "showGpu" },
                        { label: "GTT", color: "#e8c33a", prop: "showMem" },
                        { label: "TMP", color: "#b07fe8", prop: "showTemp" },
                        { label: "PWR", color: "#3ddc84", prop: "showPower" },
                        { label: "CPU", color: "#ff8c42", prop: "showCpu" },
                    ].concat(root.hasNpu ? [{ label: root.npuReadable ? "NPU" : "NPU N/A", color: "#ec60a0", prop: "showNpu" }] : [])
                    delegate: Item {
                        width: modelData.label.length > 3 ? 52 : 28
                        height: 10
                        Row {
                            anchors.fill: parent
                            spacing: 1
                            Rectangle {
                                width: 6; height: 2
                                anchors.verticalCenter: parent.verticalCenter
                                color: modelData.color
                                opacity: Plasmoid.configuration[modelData.prop] ? 1 : 0.3
                            }
                            Label {
                                anchors.verticalCenter: parent.verticalCenter
                                text: modelData.label
                                font.pointSize: 7.5
                                color: Plasmoid.configuration[modelData.prop] ? "#8a9199" : "#4a4f55"
                                opacity: Plasmoid.configuration[modelData.prop] ? 1 : 0.4
                            }
                        }
                        MouseArea {
                            anchors.fill: parent
                            cursorShape: Qt.PointingHandCursor
                            onClicked: Plasmoid.configuration[modelData.prop] = !Plasmoid.configuration[modelData.prop]
                        }
                    }
                }
            }
        }
    }

    // ---- full representation: detail panel ---------------------------
    // Plasma sizes the popup dialog from Layout.preferred/minimumWidth/Height
    // hints on this root item, not from a raw width/height assignment — an
    // Item wrapper carrying those hints (matching corestrip's FullView.qml)
    // is what keeps the dialog from ending up wider than the ScrollView
    // actually filling it.
    fullRepresentation: Item {
        Layout.minimumWidth: inPanel ? 420 : 440
        Layout.preferredWidth: inPanel ? 480 : 520
        Layout.minimumHeight: 320
        Layout.preferredHeight: inPanel ? 440 : 540

        ScrollView {
            id: scrollView
            anchors.fill: parent
            // No explicit background here on purpose: the ring row and
            // stats row are meant to sit on Plasma's own popup background,
            // which follows the system light/dark color scheme (the graph
            // and cards below have their own fixed dark Rectangle, by
            // design, like nvtop's terminal panels). Ring.qml's text and
            // the stats Row's text use PlasmaCore.Theme colors so they stay
            // legible against either.
            // ColumnLayout { width: parent.width } inside a ScrollView is a
            // classic trap: "parent" here is the ScrollView's internal
            // Flickable, whose own width can settle smaller than the
            // ScrollView's actual width depending on how contentWidth gets
            // established, leaving content narrower than the popup with a
            // permanent gap on the right. ScrollView.availableWidth is
            // derived directly from the control's own (non-circular) width
            // and is the documented way to size content to fill it exactly.
            contentWidth: availableWidth

            ColumnLayout {
                width: scrollView.availableWidth
                spacing: 8

                // title top-left; configure + pin top-right (pin rightmost),
                // same button pattern as e.g. org.kde.desktopcontainment's
                // FolderViewLayer.qml
                RowLayout {
                    Layout.fillWidth: true
                    spacing: 2

                    Text {
                        text: "knvtop - BOB 192.168.0.76"
                        color: Kirigami.Theme.textColor
                        font.bold: true
                        font.pointSize: 10
                    }

                    Item { Layout.fillWidth: true }

                    PlasmaComponents.ToolButton {
                        icon.name: "configure"
                        onClicked: Plasmoid.internalAction("configure").trigger()
                        PlasmaComponents.ToolTip { text: "Configure…" }
                    }
                    PlasmaComponents.ToolButton {
                        checkable: true
                        icon.name: "window-pin"
                        onCheckedChanged: root.hideOnWindowDeactivate = !checked
                        PlasmaComponents.ToolTip { text: "Keep open" }
                    }
                }

                // ---- bob power strip ---------------------------------------
                // Always visible — including while bob is unreachable, which
                // is exactly when the Wake button is needed (the setup panel
                // below replaces the telemetry content, not this strip).
                // Dark Rectangle with fixed colors, same treatment as the
                // graph, the strata strip and the cards. Drives the local
                // bobpower helper (127.0.0.1:18040): WoL wake + SSH shutdown.
                Rectangle {
                    Layout.fillWidth: true
                    Layout.topMargin: 2
                    implicitHeight: powerCol.implicitHeight + 12
                    color: "#101418"
                    radius: 3

                    ColumnLayout {
                        id: powerCol
                        anchors.left: parent.left
                        anchors.right: parent.right
                        anchors.verticalCenter: parent.verticalCenter
                        anchors.leftMargin: 10
                        anchors.rightMargin: 10
                        spacing: 4

                        RowLayout {
                            Layout.fillWidth: true
                            spacing: 8

                            // status dot: green = telemetry answering,
                            // grey = unreachable (bob off? tunnel down?)
                            Rectangle {
                                Layout.alignment: Qt.AlignVCenter
                                implicitWidth: 9
                                implicitHeight: 9
                                radius: 4.5
                                color: root.bobOnline ? "#3ddc84" : "#8a9199"
                            }

                            Text {
                                Layout.alignment: Qt.AlignVCenter
                                Layout.fillWidth: true
                                text: root.bobOnline
                                      ? "bob 192.168.0.76 — online"
                                      : "bob 192.168.0.76 — unreachable (off?)"
                                color: "#dfe3e8"
                                font.bold: true
                                font.pointSize: 8.5
                                elide: Text.ElideRight
                            }

                            PlasmaComponents.BusyIndicator {
                                Layout.alignment: Qt.AlignVCenter
                                Layout.preferredWidth: 16
                                Layout.preferredHeight: 16
                                running: root.powerBusy
                                visible: root.powerBusy
                            }

                            // Two-click ConfirmButtons, same pattern as the
                            // strata strip and the process cards. Wake is
                            // safe any time (WoL to a running machine is
                            // ignored); Shut down arms as "Shut down?".
                            ConfirmButton {
                                Layout.alignment: Qt.AlignVCenter
                                idleIcon: "media-playback-start"
                                armedText: "Wake?"
                                tip: "Wake bob over the LAN (WoL magic packet) — safe even if bob is already on"
                                enabled: !root.powerBusy
                                onConfirmed: root.powerAction("on")
                            }
                            ConfirmButton {
                                Layout.alignment: Qt.AlignVCenter
                                idleIcon: "system-shutdown"
                                armedText: "Shut down?"
                                tip: "Shut bob down: silent SSH shutdown where bob allows passwordless sudo, otherwise a terminal window opens for its password"
                                enabled: !root.powerBusy
                                onConfirmed: root.powerAction("off")
                            }
                        }

                        // last action's result: muted = success, red = failure
                        RowLayout {
                            Layout.fillWidth: true
                            visible: root.powerMsg.length > 0 || root.powerError.length > 0
                            spacing: 8

                            Text {
                                Layout.fillWidth: true
                                text: root.powerError.length > 0 ? root.powerError : root.powerMsg
                                color: root.powerError.length > 0 ? "#ff6b6b" : "#8a9199"
                                font.pointSize: 7.5
                                wrapMode: Text.Wrap
                            }
                        }
                    }
                }

                // Shown instead of the normal content when bob's telemetry
                // is unreachable. REMOTE variant: reads bob's nvstats HTTP
                // API over the SSH tunnel (bob-nvstats-tunnel.service).
                ColumnLayout {
                    Layout.fillWidth: true
                    visible: root.needsSetup
                    spacing: 6

                    Text {
                        Layout.fillWidth: true
                        text: "bob's telemetry unreachable"
                        color: Kirigami.Theme.negativeTextColor
                        font.bold: true
                        font.pointSize: 10
                    }
                    Text {
                        Layout.fillWidth: true
                        text: "This widget shows bob's resources over an SSH tunnel to bob's nvstats HTTP API. Check bob is on and the tunnel is up:"
                        color: Kirigami.Theme.textColor
                        font.pointSize: 8
                        wrapMode: Text.Wrap
                    }
                    Rectangle {
                        Layout.fillWidth: true
                        Layout.topMargin: 4
                        color: "#101418"
                        radius: 3
                        implicitHeight: setupCmds.implicitHeight + 16
                        Text {
                            id: setupCmds
                            anchors.fill: parent
                            anchors.margins: 8
                            text: "systemctl --user status bob-nvstats-tunnel\n"
                                + "systemctl --user restart bob-nvstats-tunnel\n"
                                + "curl -s http://127.0.0.1:18039/health"
                            color: "#c8ccd2"
                            font.pointSize: 8
                            font.family: "monospace"
                            wrapMode: Text.Wrap
                        }
                    }
                    Text {
                        Layout.fillWidth: true
                        Layout.topMargin: 4
                        text: "Remote variant: live view of bob with strata start/stop and power controls (use Wake above if bob is off). Per-process kill/restart stays disabled. bob's own desktop runs the full local build."
                        color: root.mutedTextColor
                        font.pointSize: 8
                        wrapMode: Text.Wrap
                    }
                }

                ColumnLayout {
                    Layout.fillWidth: true
                    visible: !root.needsSetup
                    spacing: 8

                // 5 ring gauges in widget order: GPU MEM TMP PWR CPU (click to toggle line).
                // Not Layout.fillWidth: the row is only as wide as its 5 fixed-size
                // rings need — Qt.AlignHCenter centers that within the popup instead
                // of leaving it left-anchored with dead space to the right.
                // fillWidth + side margins: the rings flex between 44 and 72 px so the
                // row never touches the popup edges, however many gauges there are
                // (an NPU adds a sixth).
                RowLayout {
                    Layout.fillWidth: true
                    Layout.leftMargin: 14
                    Layout.rightMargin: 14
                    Layout.bottomMargin: 4
                    spacing: 6

                    Repeater {
                        model: [
                            { key: "showGpu", label: "GPU SYS", color: "#4d9fff",
                              ratio: (root.gpu.util || 0) / 100,
                              text: root.fmt(root.gpu.util, "%") },
                            { key: "showMem", label: "GTT SYS", color: "#e8c33a",
                              ratio: (root.gpu.mem_used !== null && root.gpu.mem_total)
                                     ? Math.min(1, root.gpu.mem_used / root.gpu.mem_total) : 0,
                              text: (root.gpu.mem_used !== null && root.gpu.mem_total)
                                    ? root.fmt(root.gpu.mem_used * 100 / root.gpu.mem_total, "%") : "N/A" },
                            { key: "showTemp", label: "TMP", color: "#b07fe8",
                              ratio: Math.min(1, (root.gpu.temp || 0) / root.tempMax),
                              text: root.fmt(root.gpu.temp, "°") },
                            { key: "showPower", label: "PWR", color: "#3ddc84",
                              ratio: Math.min(1, (root.gpu.power_w || 0) / (root.gpu.power_cap_w || 100)),
                              text: root.fmt(root.gpu.power_w, "W") },
                            { key: "showCpu", label: "CPU", color: "#ff8c42",
                              ratio: (root.sys.cpu || 0) / 100,
                              text: root.fmt(root.sys.cpu, "%") },
                        ].concat(root.hasNpu ? [
                            { key: "showNpu", label: "NPU", color: "#ec60a0",
                              ratio: root.npuReadable ? (root.npu.util || 0) / 100 : 0,
                              text: root.npuReadable ? root.fmt(root.npu.util, "%") : "N/A" },
                        ] : [])
                        delegate: Item {
                            Layout.fillWidth: true
                            Layout.minimumWidth: 44
                            Layout.preferredWidth: 64
                            Layout.maximumWidth: 72
                            Layout.preferredHeight: 64
                            Ring {
                                anchors.fill: parent
                                ratio: modelData.ratio
                                ringColor: modelData.color
                                valueText: modelData.text
                                label: modelData.label
                                active: Plasmoid.configuration[modelData.key]
                            }
                            MouseArea {
                                anchors.fill: parent
                                cursorShape: Qt.PointingHandCursor
                                onClicked: Plasmoid.configuration[modelData.key] = !Plasmoid.configuration[modelData.key]
                            }
                        }
                    }
                }

                // stats chips, centered like the ring row above. Row, not
                // Flow: Flow needs a width to decide when to wrap, and
                // without one explicitly set (same trap as the ScrollView
                // width issue above) it wrapped unpredictably even though
                // these 3 short chips comfortably fit on one line. Row's
                // implicitWidth is just the sum of its children, so it
                // doesn't have that problem.
                Row {
                    Layout.alignment: Qt.AlignHCenter
                    Layout.topMargin: 2
                    spacing: 12

                    // Bold only the number that actually changes tick to
                    // tick (used/load); the total (78.0 GiB, 92.0 GiB) is
                    // fixed for this machine and stays normal weight so the
                    // live value is what pops out.
                    Text {
                        textFormat: Text.StyledText
                        text: "GTT " + (root.gpu.mem_used !== null && root.gpu.mem_total
                              ? "<b>" + (root.gpu.mem_used / 1024).toFixed(1) + "</b> GiB/"
                                + (root.gpu.mem_total / 1024).toFixed(1) + " GiB"
                              : "N/A")
                        color: root.mutedTextColor; font.pointSize: 8
                    }
                    Text {
                        textFormat: Text.StyledText
                        text: "sys <b>" + (root.sys.ram_used / 1073741824).toFixed(1) + "</b> GiB/"
                            + (root.sys.ram_total / 1073741824).toFixed(1) + " GiB"
                        color: root.mutedTextColor; font.pointSize: 8
                    }
                    Text {
                        textFormat: Text.StyledText
                        text: "load <b>" + root.sys.load1.toFixed(2) + "</b>"
                        color: root.mutedTextColor; font.pointSize: 8
                    }
                }

                // graph section

                Rectangle {
                    Layout.fillWidth: true
                    Layout.preferredHeight: 96
                    color: "#101418"
                    radius: 3
                    Item {
                        anchors.fill: parent
                        anchors.margins: 2
                        Sparkline { anchors.fill: parent; visible: Plasmoid.configuration.showGpu; values: root.histUtil; times: root.histTimes; windowSec: root.windowSize - 1; revision: root.revision; maximum: 100; lineColor: "#4d9fff"; capacity: root.windowSize }
                        Sparkline { anchors.fill: parent; visible: Plasmoid.configuration.showMem; values: root.histMem; times: root.histTimes; windowSec: root.windowSize - 1; revision: root.revision; maximum: 100; lineColor: "#e8c33a"; capacity: root.windowSize }
                        Sparkline { anchors.fill: parent; visible: Plasmoid.configuration.showTemp; values: root.histTemp; times: root.histTimes; windowSec: root.windowSize - 1; revision: root.revision; maximum: root.tempMax; lineColor: "#b07fe8"; capacity: root.windowSize }
                        Sparkline { anchors.fill: parent; visible: Plasmoid.configuration.showPower; values: root.histPower; times: root.histTimes; windowSec: root.windowSize - 1; revision: root.revision; maximum: 100; lineColor: "#3ddc84"; capacity: root.windowSize }
                        Sparkline { anchors.fill: parent; visible: Plasmoid.configuration.showCpu; values: root.histCpu; times: root.histTimes; windowSec: root.windowSize - 1; revision: root.revision; maximum: 100; lineColor: "#ff8c42"; capacity: root.windowSize }
                        Sparkline { anchors.fill: parent; visible: root.npuReadable && Plasmoid.configuration.showNpu; values: root.histNpu; times: root.histTimes; windowSec: root.windowSize - 1; revision: root.revision; maximum: 100; lineColor: "#ec60a0"; capacity: root.windowSize }
                    }
                }

                // ---- strata engine control strip ------------------------------
                // Start/Stop bob's strata model server and pick which model
                // to start. Sits directly above the process list because the
                // strata card it controls lives in that list. Dark Rectangle
                // like the graph and cards below (fixed colors on purpose);
                // status is polled from bob's nvstats HTTP control endpoints
                // every 5s via strataAction("status").
                Rectangle {
                    Layout.fillWidth: true
                    Layout.topMargin: 2
                    implicitHeight: strataStripCol.implicitHeight + 14
                    color: "#101418"
                    radius: 3

                    ColumnLayout {
                        id: strataStripCol
                        anchors.left: parent.left
                        anchors.right: parent.right
                        anchors.verticalCenter: parent.verticalCenter
                        anchors.leftMargin: 10
                        anchors.rightMargin: 10
                        spacing: 6

                        RowLayout {
                            Layout.fillWidth: true
                            spacing: 8

                            // status dot: green = ready, pulsing amber =
                            // starting/loading, grey = stopped
                            Rectangle {
                                id: strataDot
                                Layout.alignment: Qt.AlignVCenter
                                implicitWidth: 9
                                implicitHeight: 9
                                radius: 4.5
                                color: root.strataCtl.starting
                                       || (root.strataCtl.running && root.strataCtl.state === "loading")
                                       ? "#e8c33a"
                                       : root.strataCtl.running ? "#3ddc84" : "#8a9199"
                                SequentialAnimation on opacity {
                                    running: strataDot.color === "#e8c33a"
                                    loops: Animation.Infinite
                                    NumberAnimation { from: 1; to: 0.3; duration: 600 }
                                    NumberAnimation { from: 0.3; to: 1; duration: 600 }
                                }
                            }

                            ColumnLayout {
                                Layout.fillWidth: true
                                spacing: 1

                                Text {
                                    Layout.fillWidth: true
                                    text: root.strataStatusText
                                    color: "#dfe3e8"
                                    font.bold: true
                                    font.pointSize: 8.5
                                    elide: Text.ElideRight
                                }
                                Text {
                                    Layout.fillWidth: true
                                    visible: root.strataVersionsText.length > 0
                                    text: root.strataVersionsText
                                    color: "#8a9199"
                                    font.pointSize: 7.5
                                    elide: Text.ElideRight
                                }
                                Text {
                                    Layout.fillWidth: true
                                    visible: root.strataError.length > 0
                                    text: root.strataError
                                    color: "#ff6b6b"
                                    font.pointSize: 7.5
                                    wrapMode: Text.Wrap
                                }
                            }

                            PlasmaComponents.BusyIndicator {
                                Layout.alignment: Qt.AlignVCenter
                                Layout.preferredWidth: 16
                                Layout.preferredHeight: 16
                                running: root.strataBusy
                                visible: root.strataBusy
                            }

                            // Two-click Start/Stop (same ConfirmButton as the
                            // cards): icon when idle, warning icon + "Start?"
                            // / "Stop?" when armed. The action follows the
                            // current state — stop the server when one is up
                            // (or starting), start the selected model when
                            // none is. Switching models = stop, pick, start.
                            // ⚠ Stopping kills any AI session bob is serving
                            // (including this machine's own agent session).
                            ConfirmButton {
                                Layout.alignment: Qt.AlignVCenter
                                readonly property bool serverUp:
                                    root.strataCtl.running || !!root.strataCtl.starting
                                idleIcon: serverUp ? "media-playback-stop" : "media-playback-start"
                                armedText: serverUp ? "Stop?" : "Start?"
                                tip: serverUp
                                     ? "Stop the strata server (frees its ~10 GiB VRAM) — kills any AI session bob is serving"
                                     : "Start " + root.strataLabelFor(root.strataSelected)
                                       + " — loading the model takes 1–3 min"
                                enabled: !root.strataBusy
                                onConfirmed: root.strataAction(serverUp ? "stop" : "start")
                            }
                        }

                        RowLayout {
                            Layout.fillWidth: true
                            Layout.leftMargin: 17  // align under the status text (dot 9 + spacing 8)
                            spacing: 8

                            Text {
                                Layout.alignment: Qt.AlignVCenter
                                text: "start with:"
                                color: "#8a9199"
                                font.pointSize: 7.5
                            }
                            // Static model array on purpose: binding this to
                            // the (fresh every 5s) strataCtl.stacks would
                            // rebuild the popup and reset the selection.
                            PlasmaComponents.ComboBox {
                                id: strataModelPick
                                Layout.alignment: Qt.AlignVCenter
                                // Explicit implicit size (width matches the
                                // preferred width below): the template derives
                                // both from its TextField contentItem, which
                                // QML flags as binding loops once the combo
                                // sits in a Layout. 24px tall lines up with
                                // the strip's other compact controls.
                                implicitWidth: 260
                                implicitHeight: Kirigami.Units.gridUnit * 1.5
                                Layout.preferredWidth: 260
                                model: [
                                    { key: "qwen4", label: "Qwen4-35B-A3B  (:8083)" },
                                    { key: "uncensored", label: "Qwen4-35B-A3B Uncensored  (:8084)" },
                                    { key: "nemochonk", label: "NemoChonk-95B-A7B Compact  (:8085)" },
                                ]
                                textRole: "label"
                                currentIndex: root.strataSelected === "nemochonk" ? 2
                                              : root.strataSelected === "uncensored" ? 1 : 0
                                // Locked while a model is up (loaded or still
                                // starting): the stacks are mutually exclusive
                                // (one at a time on bob's VRAM), so switching
                                // means Stop -> pick -> Start. Enabling the
                                // pick mid-session would suggest a switch that
                                // can't happen without a stop anyway.
                                enabled: !root.strataBusy
                                         && !root.strataCtl.running
                                         && !root.strataCtl.starting
                                onActivated: {
                                    var pick = model[index]
                                    if (!pick) return
                                    root.strataSelected = pick.key
                                    Plasmoid.configuration.strataModel = pick.key
                                }
                                PlasmaComponents.ToolTip {
                                    text: (root.strataCtl.running || root.strataCtl.starting)
                                          ? "A model is loaded — Stop it first to switch"
                                          : "Model the Start button launches"
                                }
                            }
                            Item { Layout.fillWidth: true }
                        }

                        RowLayout {
                            Layout.fillWidth: true
                            Layout.leftMargin: 17  // align under the status text (dot 9 + spacing 8)
                            spacing: 8

                            Text {
                                Layout.alignment: Qt.AlignVCenter
                                text: "open agent:"
                                color: "#8a9199"
                                font.pointSize: 7.5
                            }
                            // Launch the agent wrapper matching whichever
                            // stack is running (qwen4 -> :8083, uncensored
                            // -> :8084): bobpower opens the corresponding
                            // models/strata-...-<name>.sh in a terminal on
                            // THIS machine. Disabled while no model is up —
                            // the wrappers would point at a dead endpoint.
                            Repeater {
                                model: [
                                    { name: "hermes", label: "Hermes" },
                                    { name: "claude", label: "Claude" },
                                ]
                                delegate: PlasmaComponents.ToolButton {
                                    readonly property bool modelUp: !!root.strataCtl.running
                                    Layout.alignment: Qt.AlignVCenter
                                    text: modelData.label
                                    icon.name: "utilities-terminal"
                                    icon.width: 12
                                    icon.height: 12
                                    implicitHeight: 22
                                    palette.buttonText: Kirigami.Theme.textColor
                                    enabled: modelUp && !root.strataBusy
                                    PlasmaComponents.ToolTip {
                                        text: root.strataCtl.running
                                              ? "Open a " + modelData.label + " session on "
                                                + root.strataLabelFor(root.strataCtl.running)
                                                + " (terminal window)"
                                              : "Start a model first — this opens the "
                                                + modelData.label + " wrapper for whichever strata model is running"
                                    }
                                    onClicked: root.agentAction(modelData.name)
                                }
                            }
                            Item { Layout.fillWidth: true }
                        }
                    }
                }

                // One process list. "AI/LLM processes only" narrows it to
                // entries with a recognized kind (see root.visibleProcs);
                // it doesn't switch to a separate, disjoint view -- with it
                // off you get everything, LLM entries included.
                Repeater {
                    model: root.visibleProcs
                    delegate: LlmCard {
                        titleColor: modelData.kind === "llama" ? "#4d9fff"
                                  : modelData.kind === "ollama" ? "#e8c33a"
                                  : modelData.kind === "vllm" ? "#b07fe8"
                                  : modelData.kind === "sglang" ? "#3ddc84"
                                  : modelData.kind === "tgi" ? "#ff8c42"
                                  : modelData.kind === "flm" ? "#ec60a0"
                                  : modelData.kind === "strata" ? "#00a8a8"
                                  : Kirigami.Theme.positiveTextColor
                        // pid/port/model filename are already in the gray
                        // cmdline/flags text below for llama/vllm, so
                        // they're dropped from the bold title there; pid
                        // moves into the subtitle instead, de-emphasized
                        title: modelData.kind === "llama"
                                   ? "llama.cpp" + (modelData.alias ? "  [" + modelData.alias + "]" : "")
                             : modelData.kind === "ollama"
                                   ? "ollama" + (modelData.subcmd ? "  " + modelData.subcmd : "")
                              : modelData.kind === "vllm"
                                    ? "vllm" + (modelData.model ? "  [" + modelData.model + "]" : "")
                              : modelData.kind === "sglang"
                                    ? "SGLang" + (modelData.model ? "  [" + modelData.model + "]" : "")
                              : modelData.kind === "tgi"
                                    ? "Hugging Face TGI" + (modelData.model ? "  [" + modelData.model + "]" : "")
                              : modelData.kind === "flm"
                                    ? "FastFlowLM" + (modelData.model ? "  [" + modelData.model + "]" : "")
                              : modelData.kind === "strata"
                                    ? "strata" + (modelData.model ? "  [" + modelData.model + "]" : "")
                              : modelData.name
                        pid: modelData.pid
                        // Show the kill button if we have passwordless sudo
                        // (can kill any user's process), or if this process
                        // is owned by the same user as the knvtop service.
                        killable: false // remote variant: process control disabled (HTTP API is read-only)
                        onKillRequested: (p) => root.killProcess(p)
                        // Restart = `systemctl restart` on the service that
                        // owns this pid (modelData.unit, "system:x.service"
                        // or "user:x.service"; null when it isn't in one).
                        // System units need the service's passwordless sudo.
                        unit: modelData.unit ? modelData.unit.split(":")[1] : ""
                        restartable: false // remote variant: process control disabled (HTTP API is read-only)
                        onRestartRequested: (p) => root.restartProcess(p)
                        device: (root.hasNpu && (modelData.kind === "flm" || (modelData.type && modelData.type.indexOf("npu") !== -1))) ? "NPU" : "GPU"
                        gpuPct: modelData.gpu_pct
                        vramKb: modelData.vram_kb
                        cpuPct: modelData.cpu_pct
                        hostMemKb: modelData.rss_kb
                        // Strata tok/s gets the standout line: bold, bigger
                        // font. Live generation speed while the engine is
                        // generating (green); between generations it keeps
                        // showing the LAST FINISHED request's decode speed,
                        // muted grey (updated on every finished request —
                        // never a stale frozen number), per user request
                        // 2026-12-11: "show how many are being used".
                        highlightText: modelData.kind === "strata"
                            ? (typeof modelData.tok_s === "number"
                                ? modelData.tok_s.toFixed(1) + " tok/s"
                                : "0.0 tok/s")
                            : ""
                        // Green only while a request is actively generating
                        // (matches the web monitor's pill: generating = the
                        // accent colour, everything else reads muted). The
                        // idle number is the last finished request's decode
                        // speed, shown grey so it never reads as "now".
                        highlightColor: modelData.kind === "strata"
                            && modelData.state === "generating"
                            && typeof modelData.tok_s === "number"
                            ? "#3ddc84" : "#8a9199"
                        // Context-window fill next to tok/s (gold, second
                        // highlight segment): current ctx tokens / total ctx.
                        // Live prompt+generated while generating; the last
                        // finished request's prompt+output when idle; "–"
                        // until a request has run (2026-12-12).
                        highlightText2: modelData.kind === "strata"
                            ? root.fmtTok(modelData.ctx_tokens) + "/"
                              + root.fmtTok(modelData.max_context) + " ctx"
                            : ""
                        subtitle: modelData.kind === "llama"
                                      ? "user: " + (modelData.user || "N/A")
                                        + root.deviceTag(modelData)
                                        + "   ngl: " + (modelData.ngl || "N/A")
                                        + "   ctx: " + (modelData.ctx || "N/A")
                                        + "   parallel: " + (modelData.parallel || "N/A")
                                        + "   threads: " + (modelData.threads || "N/A")
                                        + "   pid: " + modelData.pid
                                   : modelData.kind === "strata"
                                      ? "user: " + (modelData.user || "N/A")
                                        + root.deviceTag(modelData)
                                        // State word (or the live phase while
                                        // generating) in its state colour —
                                        // mirrors the web Monitor's badges /
                                        // pill: generating green, reading blue,
                                        // queued amber, error red, else grey.
                                        + "   <font color=\"" + root.strataStateColor(modelData.state, modelData.queued) + "\">"
                                        + (modelData.state === "generating"
                                            && modelData.phase
                                            ? modelData.phase : (modelData.state || "n/a"))
                                        + "</font>"
                                        + (modelData.queued ? "  queued: " + modelData.queued : "")
                                        + "   decode avg: " + (typeof modelData.avg_decode_tok_s === "number"
                                            ? modelData.avg_decode_tok_s.toFixed(1) + " tok/s" : "–")
                                        + "   prefill avg: " + (typeof modelData.avg_prefill_tok_s === "number"
                                            ? modelData.avg_prefill_tok_s.toFixed(0) + " tok/s" : "–")
                                        + (modelData.total_prompt_tokens ? "   prompt reuse: "
                                            + Math.round(100 * (modelData.total_reused || 0) / modelData.total_prompt_tokens) + "%" : "")
                                        + (modelData.total_requests ? "   " + root.fmtNum(modelData.total_requests)
                                            + " req · " + root.fmtNum(modelData.total_output_tokens) + " tok out" : "")
                                        + (modelData.since ? "   since " + root.fmtClock(modelData.since) : "")
                                        + "   pid: " + modelData.pid
                                   : modelData.kind === "ollama" || modelData.kind === "vllm"
                                      || modelData.kind === "sglang" || modelData.kind === "tgi" || modelData.kind === "flm"
                                      ? "user: " + (modelData.user || "N/A")
                                        + root.deviceTag(modelData)
                                        + "   pid: " + modelData.pid
                                  : "user: " + modelData.user
                                    + "   type: " + (modelData.type && modelData.type.length ? modelData.type.join("+") : "N/A")
                                    + root.deviceTag(modelData)
                                    + "   pid: " + modelData.pid
                        cmdline: modelData.kind === "ollama" ? modelData.cmdline : ""
                        argv: modelData.argv || []
                        // Strata only: the subtitle's state word is wrapped
                        // in a <font color> span, so the card renders it as
                        // StyledText. The other engines leave this null and
                        // keep the plain-text subtitle.
                        subtitleAccent: modelData.kind === "strata"
                            ? root.strataStateColor(modelData.state, modelData.queued)
                            : null
                    }
                }

                // ollama — one card per loaded model, same treatment as
                // llama.cpp/vllm (ollama doesn't expose CLI flags per model,
                // so the subtitle carries the equivalent info instead).
                // Not a "process" (no PID), so it sits outside unifiedProcs
                // and isn't affected by the checkbox or User/Type filters
                // -- always shown alongside whichever process view is up.
                Repeater {
                    model: root.ollamaModels
                    delegate: LlmCard {
                        titleColor: "#e8c33a"
                        title: "ollama  [" + modelData.name + "]"
                        subtitle: "params: " + (modelData.parameter_size || "N/A")
                             + "   quant: " + (modelData.quantization || "N/A")
                             + "   vram: " + (modelData.size_vram ? (modelData.size_vram / 1073741824).toFixed(1) + " GiB" : "N/A")
                    }
                }
                }
            }
        }
    }

    // ---- hover tooltip: custom QML view --------------------------------
    toolTipItem: ToolTipView {
        gpu: root.gpu
        sys: root.sys
        npu: root.npu
        flm: root.flm
        llama: root.llama
        ollamaModels: root.ollamaModels
    }

    Plasmoid.contextualActions: [
        PlasmaCore.Action {
            text: i18n("Restart poller")
            icon.name: "view-refresh"
            onTriggered: root.restartPoller()
        }
    ]
}
