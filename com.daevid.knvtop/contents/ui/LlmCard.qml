import QtQuick
import QtQuick.Layouts

// Reusable card for one LLM process (llama.cpp / Ollama / vLLM / SGLang / TGI entry).
// Extracted from 3x near-identical Rectangle+ColumnLayout blocks in
// main.qml's fullRepresentation.
Rectangle {
    id: card

    property string title
    property color titleColor: "#4d9fff"
    property string subtitle: ""
    // Optional second colour for the subtitle's highlighted segment (the
    // strata card's state word, 2026-12-22): set alongside a subtitle built
    // with <font color> spans and textFormat: Text.StyledText. Default
    // null → the subtitle renders as plain text in `subtitleColor` (the
    // other engines' cards are unaffected).
    property color subtitleAccent: null
    property string cmdline: ""
    // pid > 0 → show the kill button; 0/undefined → hide it.
    property int pid: 0
    // Only true when this process is killable by the current user: either
    // we have passwordless sudo (can kill any user's process), or the
    // process is owned by the same user as the knvtop service.
    property bool killable: false
    // Emitted after the two-click confirm; main.qml owns the D-Bus call so
    // the card doesn't need to know about it.
    signal killRequested(int pid)
    // True when the process lives in a systemd service we're allowed to
    // restart; `unit` is that service's name (shown in the tooltip).
    property bool restartable: false
    property string unit: ""
    signal restartRequested(int pid)
    // Live per-process stats row, shown between the title and subtitle
    // when any of them is available (all null → row hidden). null renders
    // as N/A -- e.g. GPU%/VRAM read /proc/<pid>/fdinfo, which the kernel
    // restricts to same-uid-or-root, so a process owned by a different
    // user than this poller (a real, current case: llama.cpp running
    // under its own service account) always shows N/A for those two.
    // "NPU" for NPU-backed processes; stays "GPU" everywhere else.
    property string device: "GPU"
    property var gpuPct: null
    property var vramKb: null
    property var cpuPct: null
    property var hostMemKb: null
    // Optional standout metric line (strata tok/s + ctx fill), rendered
    // between the title and the stats row: bold, larger than every other
    // line, in its own colour. Empty string hides the row entirely.
    // highlightText2 sits next to highlightText in a second colour (strata
    // ctx tokens / total ctx, 2026-12-12); empty hides just that segment.
    property string highlightText: ""
    property color highlightColor: "#3ddc84"
    property string highlightText2: ""
    property color highlightColor2: "#e8c33a"
    property int highlightPointSize: 12

    function fmtPct(v) { return (v === null || v === undefined) ? "N/A" : v.toFixed(0) + "%" }
    function fmtMiB(kb) { return (kb === null || kb === undefined) ? "N/A" : (kb / 1024).toFixed(0) + " MiB" }
    // Raw argv (not the flattened cmdline string) so each flag can be
    // paired with its own value unambiguously -- a value containing spaces
    // (e.g. a JSON flag argument) is one argv element but can't be
    // re-split correctly out of a joined string. argv[0] (the binary path)
    // is skipped.
    property var argv: []

    // A token starting with "-" that isn't a bare negative number (e.g.
    // "-0.5") is a flag name; the next token is its value unless that next
    // token is itself a flag, in which case this one is a boolean switch.
    readonly property var flags: {
        var out = []
        for (var i = 1; i < argv.length; i++) {
            var tok = argv[i]
            if (!/^-(?!\d)/.test(tok)) continue
            var key = tok.replace(/^-+/, "")
            var value = ""
            if (i + 1 < argv.length && !/^-(?!\d)/.test(argv[i + 1])) {
                value = argv[i + 1]
                i++
            }
            out.push({ key: key, value: value })
        }
        out.sort(function(a, b) { return a.key.localeCompare(b.key) })
        return out
    }

    Layout.fillWidth: true
    color: "#1a1f25"
    radius: 3
    // ColumnLayout sizes children from Layout.preferredHeight/implicitHeight,
    // not a plain height: binding — a raw `height:` here never reaches the
    // outer layout, so a card with wrapped multi-line cmdline text just
    // overflows its own Rectangle and paints over whatever comes next.
    implicitHeight: col.implicitHeight + 16

    ColumnLayout {
        id: col
        anchors.fill: parent
        anchors.margins: 8
        spacing: 3

        RowLayout {
            Layout.fillWidth: true
            spacing: 4

            Text {
                Layout.fillWidth: true
                text: card.title
                color: card.titleColor
                font.bold: true
                font.pointSize: 9
                wrapMode: Text.Wrap
            }

            // Restart the systemd service that owns this process (e.g. to
            // reload llama.cpp config). Hidden when there isn't one.
            ConfirmButton {
                visible: card.restartable && card.pid > 0
                idleIcon: "view-refresh"
                armedText: "Restart? Click"
                tip: "Restart service " + card.unit
                onConfirmed: card.restartRequested(card.pid)
            }

            ConfirmButton {
                visible: card.killable && card.pid > 0
                idleIcon: "application-exit"
                armedText: "Kill? Click"
                tip: "Kill process " + card.pid
                onConfirmed: card.killRequested(card.pid)
            }
        }
        RowLayout {
            Layout.fillWidth: true
            visible: card.highlightText.length > 0
            spacing: 8
            Text {
                text: card.highlightText
                color: card.highlightColor
                font.bold: true
                font.pointSize: card.highlightPointSize
                // NoWrap like the stats row: the value changes every tick and a
                // width-threshold crossing would hop the card height.
                wrapMode: Text.NoWrap
            }
            Text {
                visible: card.highlightText2.length > 0
                text: card.highlightText2
                color: card.highlightColor2
                font.bold: true
                font.pointSize: card.highlightPointSize
                wrapMode: Text.NoWrap
            }
        }
        Text {
            Layout.fillWidth: true
            visible: card.gpuPct !== null || card.vramKb !== null
                  || card.cpuPct !== null || card.hostMemKb !== null
            text: card.device + " (proc): " + card.fmtPct(card.gpuPct)
                + "   " + card.device + " MEM (proc): " + card.fmtMiB(card.vramKb)
                + "   CPU: " + card.fmtPct(card.cpuPct)
                + "   RSS: " + card.fmtMiB(card.hostMemKb)
            color: "#aeb4bb"
            font.pointSize: 8
            // NOT wrapped, deliberately: this line's numbers change every
            // poll tick, and a digit-count crossing a width threshold
            // (e.g. "9%" -> "10%") would make it intermittently wrap to
            // two lines and back, changing this card's height and hopping
            // the scroll position under the user every second. It always
            // comfortably fits the card width unwrapped; NoWrap trades an
            // impossible-in-practice overflow for a guaranteed-stable
            // height instead.
            wrapMode: Text.NoWrap
        }
        Text {
            Layout.fillWidth: true
            visible: card.subtitle.length > 0
            text: card.subtitle
            // StyledText so the strata card can colour its state word via
            // <font color> spans (2026-12-22). The other engines' subtitles
            // carry no markup, so they render unchanged in subtitleColor.
            textFormat: card.subtitleAccent !== null ? Text.StyledText : Text.PlainText
            color: "#aeb4bb"
            font.pointSize: 8
            wrapMode: Text.Wrap
        }
        // CLI flags as a wrapping key/value table, sorted alphabetically --
        // only shown when argv was supplied (llama.cpp/vllm); falls back to
        // the raw cmdline text otherwise (e.g. the trivial "ollama serve").
        Flow {
            Layout.fillWidth: true
            Layout.topMargin: 2
            visible: card.argv.length > 0
            spacing: 5

            Repeater {
                model: card.flags
                delegate: Row {
                    spacing: 4
                    Text {
                        text: modelData.key + ":"
                        color: "#8a9199"
                        font.pointSize: 7
                        font.family: "monospace"
                    }
                    Text {
                        text: modelData.value.length > 0 ? modelData.value : "on"
                        color: "#c8ccd2"
                        font.pointSize: 7
                        font.family: "monospace"
                    }
                }
            }
        }

        Text {
            Layout.fillWidth: true
            visible: card.cmdline.length > 0 && card.argv.length === 0
            text: card.cmdline
            color: "#6a7078"
            font.pointSize: 7
            font.family: "monospace"
            wrapMode: Text.Wrap
        }
    }
}
