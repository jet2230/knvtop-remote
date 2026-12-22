# knvtop-remote

The knvtop Plasma 6 widget, patched as a **remote-monitor variant**: a panel
widget on one machine shows another machine's GPU telemetry over an SSH
tunnel, plus a control strip for the model server running on that machine.

Lineage: upstream [DAE51D/knvtop](https://github.com/DAE51D/knvtop) at
**1.4.0** + local patches, versioned on this fork's own scheme **1.5.0 →
1.5.4** — 1.5.0 control strips, 1.5.1 context-window readout, 1.5.2
latest-versions line, 1.5.3 nemochonk stack in the picker, 1.5.4 the web
Monitor's run figures + colour-coded state word on the strata card. Upstream
has moved on to 2.0.0 (D-Bus local variant); this tree deliberately stays on
the 1.4.0 base + patches and is not merged back.

## What it adds over upstream 1.4.0

- `poll()` → XMLHttpRequest against the **remote machine's** nvstats HTTP
  API through an SSH tunnel (`bob-nvstats-tunnel.service`,
  `127.0.0.1:18039 → remote 127.0.0.1:8039`). The payload is identical to
  D-Bus `Sample.Get`, so everything else in the UI is upstream's.
- **Strata control strip**: status dot (running / starting / stopped),
  two-click Start/Stop, model picker (qwen4 :8083 / uncensored :8084 /
  nemochonk :8085), a latest-versions line read from the server's update
  feed, and agent-launch buttons that open an agent session in a terminal.
- **Power strip**: Wake-on-LAN + Shut down for the remote machine, via a
  loopback helper on the widget's machine.
- **Strata card subtitle**: the server web Monitor's run figures — decode /
  prefill run averages, prompt-cache reuse %, request and output-token
  totals, run start time — with the state word (or the live phase string
  while generating) colour-coded per the Monitor's badges.
- Process kill/restart disabled: the HTTP API exposes no process control
  (deliberate — the remote machine serves live agent sessions).

## Layout

    com.daevid.knvtop/            the plasmoid (metadata.json at package root)
    bob-side/                     patched copies of the remote machine's
                                  nvstats-service backend (HTTP front-end,
                                  poller with strata metrics, strata control
                                  plane) + its deploy README
    bob-nvstats-tunnel.service    the SSH tunnel unit (widget machine)
    scripts/build-plasmoid.sh     builds knvtop-<version>.plasmoid (zip of
                                  com.daevid.knvtop/, metadata at zip root)
    screenshots/                  from upstream 1.4.0
    STORE_LISTING.md              store.kde.org submission copy

## Build / install

    scripts/build-plasmoid.sh
    kpackagetool6 --type Plasma/Applet --install knvtop-1.5.4.plasmoid

The remote machine needs the patched nvstats-service backend from
`bob-side/` (deploy commands in `bob-side/README.md`) and the tunnel unit
enabled on the widget's machine. Full setup notes live in the maintenance
repo's `KNV TOP-REMOTE-SETUP.md`.

## License

LGPL-2.1-or-later, as upstream.
