# store.kde.org submission — draft copy

Everything else in this file (this line included) is a note to whoever's
filling out the form — do not paste it. Only the text inside the fenced
block under "Full description" is meant to go in the Description field.

The store's Description field does **not** render Markdown — plain text on
purpose: no headers, no bold, no markdown of any kind.

## Title

knvtop-remote

## Tagline / short description (one line)

nvtop-style GPU and remote model-server monitor for the KDE Plasma 6 panel

## Category

Plasma 6 / Widgets

## Tags

gpu, nvtop, monitor, system-monitor, llm, remote, ssh, strata,
process-monitor, plasmoid, nvidia, amdgpu

## Full description

Copy everything between the two `---` lines, nothing else:

---
knvtop-remote is the remote-monitor variant of knvtop: a KDE Plasma 6
panel widget that shows ANOTHER machine's GPU telemetry over an SSH
tunnel — the nvtop-style multi-line graph (utilization, memory,
temperature, power, plus CPU%) plus the ring gauges and VRAM/RAM readout —
and adds a control strip for the model server running on that machine.

The control strip shows the server's status, starts and stops it with a
two-click confirm, switches between configured model stacks with a
picker, lists the newest versions published on the server's update feed,
and opens an agent session (Claude Code / Hermes) in a terminal window
for whichever model is loaded.

The model-server card carries the same run figures as the server's own
web Monitor: decode and prefill run averages, prompt-cache reuse, request
and output-token totals, and the run start time — with the state word,
or the live phase string while generating, colour-coded like the
Monitor's badges.

A power strip adds Wake-on-LAN and Shut down buttons for the remote
machine.

Process kill/restart is deliberately absent: the remote machine serves
live sessions, and a stray remote kill would take them down.

Uses the same nvstats-service HTTP API as upstream knvtop on the remote
machine (read-only telemetry plus the model-server control endpoints);
the widget itself needs nothing installed beyond Plasma 6.
---

## Screenshots

- popup-expanded.png — the expanded popup (ring gauges, graph, strata
  card with the control strip)
- tooltip.png — hover tooltip
- config-page.png — config page

## Source repository

https://github.com/jet2230/knvtop-remote
