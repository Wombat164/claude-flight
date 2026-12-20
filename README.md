<p align="center">
  <img src="assets/logo.svg" width="92" alt="claude-flight logo">
</p>

<h1 align="center">claude-flight</h1>

<p align="center">
  Keep a headless, remote-controlled <b>Claude Code</b> session reachable,
  and be told when it is not.
</p>

<p align="center">
  <a href="https://github.com/Wombat164/claude-flight/actions/workflows/ci.yml"><img src="https://github.com/Wombat164/claude-flight/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="https://github.com/Wombat164/claude-flight/releases/latest"><img src="https://img.shields.io/github/v/release/Wombat164/claude-flight?color=00E5A0" alt="Latest release"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/Wombat164/claude-flight?color=00E5A0" alt="License: MIT"></a>
  <img src="https://img.shields.io/badge/tested-Claude%20Code%202.1.220-7C8899" alt="tested against Claude Code 2.1.220">
  <img src="https://img.shields.io/badge/read-SECURITY.md-FFB000" alt="read SECURITY.md">
</p>

<p align="center">
  <a href="#quickstart">Quickstart</a> &middot;
  <a href="#how-it-works">How it works</a> &middot;
  <a href="#install">Install</a> &middot;
  <a href="#configuration">Configuration</a> &middot;
  <a href="https://wombat164.github.io/claude-flight/">Docs site</a> &middot;
  <a href="SECURITY.md">Security</a> &middot;
  <a href="CONTRIBUTING.md">Contributing</a>
</p>

> [!NOTE]
> **What this is for, since 0.3.0.** Claude Code now reconnects Remote Control
> by itself, resumes conversations, and decides routine permissions in its own
> auto mode. This project used to do those from the outside. What is left is
> the part a headless box still needs: start the session, notice when it has
> become unreachable, restart it when that helps, and tell you when it does not.
> Answering permission prompts by reading the screen is **off by default** and
> will be removed; see [SECURITY.md](SECURITY.md) before you turn it on.

**FLIGHT** (*Failsafe Liveness & Idle Guardian for Headless Terminals*) is a
persistent, remote-controllable **Claude Code** session you leave running on an
always-on box and reach from your phone or laptop while travelling.
**`flight-doctor`** is its self-healing watchdog.

You run `claude --remote-control` inside `tmux` on a server. Remote Control is
then the only way in, so when it is the thing that broke, you learn it by
absence. Claude Code ends the connection after about half an hour without
reaching its server, and starts with Remote Control off when the login has
expired; on a headless box nobody is there to type `/remote-control` or
`/login`. `flight-doctor` is a Bash script (run every minute by a systemd
timer) that sees those states from the host, restarts the session when a
restart helps, refuses when it would not, and alerts your phone by another
route.

> Not affiliated with Anthropic. "Claude Code" is Anthropic's product; this is a
> third-party operational wrapper around its CLI.

This is as much a documented **operational pattern** as a tool: the value is the
detection model and the policy, and the script is a reference implementation you
fork and adapt.

### What Claude Code does itself, and what is left

| Need | Today |
|---|---|
| Reconnect after sleep or a network drop | Claude Code |
| Continue the same conversation | Claude Code (`--resume`); the launcher pins the id |
| Routine permission decisions | Claude Code: auto mode and permission rules, from the command itself |
| Start after a reboot or a crash | this project (a launcher and a timer) |
| Notice a dead channel or an expired login on a box nobody watches | this project |
| Tell you, by a route that is not the broken channel | this project |
| Decline to restart into an outage or a login wall; stop a restart loop | this project |

If you sit at the machine, you do not need this.

---

## Quickstart

It's a dependency-light Bash script run every ~60s. Install by picking a
[deployment profile](#deployment-profiles), then following the
[install steps](#install). Once running,
`flight-doctor --selftest` reports health + TUI/upgrade drift:

```text
flight-doctor --selftest [flight-host-user] (tested against Claude Code 2.1.220):
  [OK  ] tmux session 'flight' present
  [OK  ] claude pid 12890 (comm-filtered)
  [OK  ] resume-pin present
  [OK  ] Claude Code 2.1.220 == tested
  [OK  ] detector regexes match known fixtures
  [OK  ] claude auth status: logged in
  [OK  ] hook layer active (session.alive present)
  [OK  ] state dir 28KB
RESULT: HEALTHY
```

When something breaks, the event log shows exactly what it did (sanitized):

```text
2026-01-02T07:41:03Z WARN  rc_drop      0 outbound :443 conns while idle; RC websocket dropped
2026-01-02T07:41:23Z WARN  kill_resume  restarting (reason=rc_drop, oldpid=12345)
2026-01-02T07:41:43Z INFO  kill_resume  restart complete (newpid=12890)
```

## Why

`claude --remote-control <name>` prints a `claude.ai/code/session_...` URL you
can open anywhere. Wrapped in `tmux` + a respawn loop, it survives detach,
laptop sleep, and crashes. But a bare session still has failure modes a human
has to notice and fix. `flight-doctor` is the missing watchdog:

- It tells a **silent idle RC drop** (process alive, websocket dead) apart from
  a real **API outage**, and only restarts in the first case.
- It reports a permission gate that **looks catastrophic** and leaves every gate
  to you (answering routine ones from the screen is opt-in and going away).
- It detects **auth/billing failures** and escalates them instead of pointlessly
  restarting into the same wall.
- It has a **circuit breaker** so a flapping channel cannot become a restart loop.
- All recovery is **lossless**: a pinned session UUID means every restart
  resumes the *same* conversation.

## Prior art: why not just systemd, monit, or a liveness probe?

Use those for what they are good at; flight-doctor sits a layer above them.

| Tool | What it restarts | What it cannot do |
|---|---|---|
| systemd `Restart=`, supervisord, monit | a **dead process** | sees nothing wrong with a *live* process whose application-layer channel died |
| Kubernetes liveness/readiness probes | a container failing a health check | no notion of an interactive permission prompt or a provider outage |
| Claude Code's built-in reconnect | network blips while the machine sleeps | a silent idle websocket drop, a wedged TUI, or a stuck gate |

flight-doctor's narrow, genuinely-different surface:
- it heals a **live process whose Remote Control websocket silently died**
  (detected by socket count, not by the process being gone). A generic
  supervisor sees a healthy process and does nothing.
- it **declines to restart** when a restart cannot help (API outage, expired
  credential) instead of thrashing. This is the inverse of "always restart".
- it **answers a semantic UI prompt** (the permission gate), approving routine
  and holding catastrophic.

If all you need is "restart the process when it dies," use systemd. In fact
flight-doctor runs *under* a systemd timer. It is the supervisor for the failures
a supervisor cannot see.

### Related projects

Other tools overlap on pieces of this; none combine them. claude-flight is the
union of *keep the session alive* + *denylist-gated auto-approve* + *detect a
dropped channel* and *alert*, a combination none of these ship.

- **[gpayne9/claude-always-on](https://github.com/gpayne9/claude-always-on)**:
  closest: self-healing remote-control sessions via a tmux restart loop + health
  monitor + backoff. No semantic auto-approve, no catastrophic denylist, no
  websocket-drop detection (macOS-focused).
- **[claude-yolo](https://github.com/claude-yolo/claude-yolo)**: the same
  `capture-pane` + `send-keys` auto-approve mechanism, but **no denylist**: it
  approves every prompt, destructive ones included. The unsafe baseline this
  improves on.
- **[mixpeek/amux](https://github.com/mixpeek/amux)**: fleet multiplexer that
  restarts sessions and unblocks stuck prompts by type; an orchestration tool, no
  safety denylist.
- **[flavio87/tap-to-tmux](https://github.com/flavio87/tap-to-tmux)**: ntfy
  alerts when an agent needs attention, with per-project dedup and deep links; it
  *pages*, it doesn't *act*.
- **[a5c-ai/babysitter](https://github.com/a5c-ai/babysitter)**: enforced human
  gates + `harness:doctor`/`harness:resume` + an event journal; a build-time
  orchestrator, not a session watchdog (naming lineage for "doctor").
- **[Anthropic Auto Mode](https://www.anthropic.com/engineering/claude-code-auto-mode)**
  is the official safety analogue,: a model classifier + circuit breaker + hard
  denylist. claude-flight is the deterministic, terminal-level version that works
  on the Remote Control TUI where the classifier is not in the loop.

Why it exists: Claude Code's Remote Control silently drops and does not self-heal,
and the trust prompt blocks unattended start (Claude Code issues
[#31853](https://github.com/anthropics/claude-code/issues/31853),
[#34255](https://github.com/anthropics/claude-code/issues/34255),
[#28914](https://github.com/anthropics/claude-code/issues/28914),
[#53606](https://github.com/anthropics/claude-code/issues/53606)). claude-flight
is the watchdog the official feature lacks.

## How it works

### Detection signals (no screen-scraping for the important stuff)

| Condition | Signal used | Why it is reliable |
|---|---|---|
| RC channel alive? | count of ESTABLISHED `:443` sockets owned by the claude pid (`ss`) | a healthy RC holds a persistent websocket; idle-drop takes it to 0. The on-screen `/rc active` footer is hidden during generation, so socket truth beats grepping the pane |
| API reachable? | one `curl` to the API (any HTTP status = up; only a timeout/000 = down) | distinguishes an idle drop (restart helps) from an outage (restart thrashes) |
| Which process to act on | `pgrep -f "claude --remote-control <name>"` filtered by `comm=claude` | a bare cmdline match can hit an editor/grep/this script; the comm filter prevents killing the wrong pid |
| Wedged / stalled | no child process + flat CPU + frozen pane frame over a short interval | only acts when genuinely stuck, not merely slow |
| Catastrophic command at a gate | the denylist over the gate's own request, read row by row and with its rows joined | a command wrapped over two rows matches no single row |

### Recovery state machine (in order, first match wins)

1. **Host rebooted** (`boot_id` changed) -> note it and reset the breaker budgets,
   so a reboot does not inherit a stale one.
2. **Session missing** -> relaunch, detached into its own scope. Counted toward
   the breaker; at the cap it stops relaunching and escalates once.
3. **Trust prompt** -> answered by reading which option is highlighted, or held.
4. **Routine permission gate** -> left to you (answered only with `FLIGHT_APPROVE=pane`).
5. **Catastrophic gate** (denylist) -> HOLD, alert, never auto-approve.
6. **Auth / credential / billing failure** -> HOLD, alert. A restart cannot fix
   an expired credential.
7. **Inner crash loop** (the launcher respawning a dying process) -> HOLD, alert,
   naming `/login` when an expired credential is the cause. Neither relaunch nor
   kill+resume can fix this, because the wrapper is already respawning.
8. **Wedged tool call** -> kill + resume, losslessly.
9. **Stalled spinner** -> send Escape; if that fails, kill + resume.
10. **RC websocket dropped while idle** -> kill + resume, guarded by the outage
    probe and the flap breaker.

Steps 1, 5, 6 and 7 are *refusals to act*, and that is the point. Half of what
this does is decline to restart into a wall.

Every kill+resume and every relaunch is gated by:
- the **outage probe**. If the API is unreachable it refuses and alerts rather
  than thrashing.
- the **flap circuit breaker**. After `FLAP_MAX` events within `FLAP_WINDOW` it
  stops and escalates once, on a long cooldown, instead of notifying forever.

### Safety model

By default the watchdog answers **no** permission gate. It reports one that
matches the catastrophic denylist, so you know a dangerous request is waiting.
With `FLIGHT_APPROVE=pane` it also answers routine gates by reading the screen
([how](wiki/content/explanation/menu-model.md)); that mode approved requests it
could not fully see until an independent review, and it is kept only for
setups that cannot use Claude Code's own permission rules. The denylist (`MUTATION_RE`) covers
system-root `rm -rf`, load-bearing home dirs (`.ssh`, repos, config), cluster
teardown (k3s/cilium/helm/`kubectl delete namespace|node|pv|pvc`), host power,
disk/filesystem ops, network-lockout (`ufw`/`iptables`/`nft`), cloud-infra
destruction (`hcloud`/`aws`/`gcloud`/...), mass prune, recursive perms from
root, data-loss git (`reset --hard`, `clean -f`, `push`), pipe-to-shell remote
execution, IaC `destroy`, and package purges. Tune it to your environment without
editing the script: add ERE patterns to `~/.config/flight-denylist` (one per
line), or set `FLIGHT_MUTATION_EXTRA`. Both are OR'd into the built-in list. It is a
denylist, so review the gaps before trusting it unattended.

## Logging and lifecycle

- A structured event log (default `~/.local/state/flight/flight-doctor.log`),
  one line per noteworthy event: `TIMESTAMP LEVEL EVENT detail`.
- Healthy runs do **not** spam it: a heartbeat is written at most once per
  `FLIGHT_HEARTBEAT_SECS`.
- **Rotation/retention** is built in: past `FLIGHT_LOG_MAX_BYTES` the log is
  trimmed to the last `FLIGHT_LOG_KEEP_LINES` lines. (journald already keeps the
  raw per-run stdout; this file is the durable, bounded event trail.)
- `flight-doctor --status` is **read-only**: it reports state and writes nothing.

Example excerpt (sanitized):

```
2026-01-02T07:41:03Z WARN  rc_drop        0 outbound :443 conns while idle; RC websocket dropped
2026-01-02T07:41:23Z WARN  kill_resume    restarting (reason=rc_drop, oldpid=12345)
2026-01-02T07:41:43Z INFO  kill_resume    restart complete (newpid=12890)
2026-01-02T08:41:43Z INFO  heartbeat      rc=active pid=12890
```

## Alerting (optional)

Critical events can post to an [ntfy](https://ntfy.sh) topic for a phone push:
`relaunch`, `mutation_hold`, `auth_hold`, `outage_hold`, `crashloop`, `reboot`,
and the two breaker escalations `flap` and `relaunch_flap`.

Alerts are **off by default**. Set `FLIGHT_NTFY_URL` to enable them. They are
rate-limited per event key, and breaker escalations use a much longer cooldown
(`FLIGHT_ESCALATION_COOLDOWN_SECS`, default 6h) because once a breaker holds,
every subsequent run hits it. A 30-minute cooldown there would still mean about
48 notifications a day, for days.

Bodies are deliberately **generic**, carrying no session URL, tokens, or pane
contents, because an ntfy topic is a shared bearer capability.

## Deployment profiles

Pick the row that matches where you're running this. **Egress restriction and
keeping the Remote Control URL secret apply to every row.** They cost nothing
and contain a hijacked or prompt-injected agent regardless of privilege.

| Profile | You're running on... | Run as | Credentials | Auto-approve |
|---|---|---|---|---|
| **Personal dev box** | a single-user host you own and administer | yourself / a privileged user, since it *is* your remote dev box | your normal ones (you accept the reach) | tune `MUTATION_RE` to your stack, or hand-run `flight-doctor` |
| **Shared / sensitive host** | a multi-user box, or one holding prod secrets, others' data, or a pivot to other systems | a **dedicated unprivileged user** (no blanket sudo, no `docker`/`wheel` group) | **scoped**: K8s `Role` not cluster-admin, project-scoped cloud token, read-only secret tokens | denylist + hold more than default; alert on holds; review the event log |
| **Throwaway sandbox** | a disposable VM you rebuild freely, nothing valuable on it | whatever is convenient | none / minimal | full auto is fine |

Reasoning and the full threat model are in [SECURITY.md](SECURITY.md).

## Install

```sh
# 1. Scripts
install -m755 bin/flight-doctor.sh   ~/.local/bin/flight-doctor
install -m755 bin/flight-claude.sh   ~/.local/bin/flight-claude.sh

# 2. Config (optional; needed for alerts / non-default paths)
mkdir -p ~/.config
cp flight-doctor.conf.example ~/.config/flight-doctor.conf
chmod 600 ~/.config/flight-doctor.conf   # then edit

# 3. Start the persistent session under tmux
tmux new-session -d -s flight ~/.local/bin/flight-claude.sh

# 4. Run the watchdog every ~60s as a user service
mkdir -p ~/.config/systemd/user
cp systemd/flight-doctor.{service,timer} ~/.config/systemd/user/
systemctl --user enable --now flight-doctor.timer
loginctl enable-linger "$USER"   # survive logout / reboot
```

`flight-claude.sh` reads an optional resume-pin file
(`~/.local/state/flight-resume`) containing a session UUID, so every respawn
continues the same conversation. Remove the file for a fresh session.

## Configuration

All site-specific values come from environment variables or the config file;
the script's own defaults are generic so it is publishable as-is. See
[`flight-doctor.conf.example`](flight-doctor.conf.example) for the full list.
Key ones: `FLIGHT_SESSION`, `FLIGHT_RC_LABEL`/`FLIGHT_HOST`, `FLIGHT_LAUNCHER`,
`FLIGHT_NTFY_URL`, `FLIGHT_STALL_SECS`, `FLIGHT_FLAP_MAX`/`_WINDOW`,
`FLIGHT_LOG_MAX_BYTES`/`_KEEP_LINES`, `FLIGHT_SCOPE_LAUNCH`,
`FLIGHT_ESCALATION_COOLDOWN_SECS`, `FLIGHT_CRASHLOOP_YOUNG_SECS`,
`FLIGHT_RESUME_FILE`.

**Running under systemd: the launch must be detached.** A `Type=oneshot` service
with systemd's default `KillMode=control-group` reaps whatever is left in its
cgroup when the run finishes. If the watchdog starts a *new* tmux server (there
was none, e.g. after a reboot), that server is born inside the service cgroup and
dies seconds later, so the next run finds the session missing and launches
again, forever, while every run reports success. The symptom is a relaunch loop
after a reboot plus a trail of orphan transcripts.

The watchdog therefore relaunches through `systemd-run --user --scope` whenever
it detects it is running under systemd (`INVOCATION_ID`), which puts the tmux
server in its own scope. `FLIGHT_SCOPE_LAUNCH=auto|1|0` forces the choice; the
shipped unit also sets `KillMode=process` as a backstop for the fallback path.
Adding a session to an *existing* server was never affected, which is why this
only ever bites from cold.

**Naming.** The **tmux session name** (`FLIGHT_SESSION`, default `flight`) is
deliberately *separate* from the **remote-control name** shown in the Claude Code
web/desktop session list (`FLIGHT_RC_LABEL`, default
`<session>-<host>-<user>`, e.g. `flight-web01-deploy`). The tmux name stays short
for `tmux attach`; the RC name carries host+user so deployments on different boxes
are distinguishable in the UI. Both the launcher and the watchdog derive them
identically, so a single config override keeps them in sync.

## Hooks: structured signals (optional)

Pane scraping is the fallback, not the foundation. The sturdier path, immune to
UI restyling and to pane-content injection, is Claude Code's own lifecycle hooks.
[`hooks/flight-notify.sh`](hooks/flight-notify.sh) is a receiver Claude Code
invokes on each event; it writes atomic **sentinel files** into the state dir
(`gate.pending` on a permission prompt, `apifail` on an API/auth failure,
`session.alive`, a `progress` heartbeat on Stop/UserPromptSubmit):

```sh
install -m755 hooks/flight-notify.sh ~/.local/bin/flight-notify.sh
cp hooks/flight-hooks.json.example ~/.config/flight-hooks.json   # point commands at the abs path
export FLIGHT_SETTINGS=~/.config/flight-hooks.json               # the launcher passes --settings
```

Verified firing under `claude --remote-control` (Claude Code 2.1.187):
SessionStart, UserPromptSubmit, Stop, StopFailure, Notification. Caveats found
empirically: hooks do not fire until the workspace-trust prompt is accepted;
`StopFailure` carries `error` + `last_assistant_message` (**not** `error_type`);
`Notification` carries `notification_type` (`permission_prompt` vs `idle_prompt`);
and if the session runs in **Auto Mode**, Claude's own classifier handles benign
gates, so no `permission_prompt` fires (flight-doctor's gate handling applies in
default/accept-edits mode).

flight-doctor reads these **sentinel-first**, falling back to scraping the pane.
A fresh `StopFailure` sentinel forces an outage-hold deterministically;
`gate.pending` corroborates a permission gate; `session.alive` is what a missing
resume-pin is healed from. Sentinels are checked for freshness, so a hook that
stopped firing cannot silently pin a stale state.

The hook layer is optional and additive. Everything still works without it, just
with pane text as the only evidence.

## Testing

```sh
bin/flight-doctor.test.sh              # unit: helpers, regexes, sentinels (140 assertions)
bin/flight-doctor.integration.test.sh  # whole if-ladder vs canned pane fixtures (24)
bin/flight-doctor.live.test.sh         # live smoke test vs REAL tmux, fake pane
FLIGHT_LIVE_CLAUDE=1 \
  bin/flight-doctor.live-claude.test.sh  # opt-in: real handicapped claude, local only
```

**Unit.** Sources the script in library mode (`FLIGHT_DOCTOR_LIB=1`) so only the
pure helpers load, then exercises them with mocked `ss`, `curl`, `kill`, `tmux`
and `date`. No real session is touched, no network call is made, no process is
killed. Covers socket parsing, the reachability probe, the auth and catastrophic
regexes (positive *and* false-positive cases), the comm-filtered pid resolver,
the outage-guarded restart, both circuit breakers, the scope-launch matrix,
resume-pin self-heal, logging and the read-only `--status` guard, rotation, the
heartbeat rate limiter, and alert rate-limiting, opt-outs and generic-body
guarantees.

**Integration.** Drives the entire decision if-ladder against stub
`tmux`/`pgrep`/`ss`/`curl`/`claude` and recorded pane fixtures, asserting the
*decision*: approve routine gate, hold mutation gate, hold auth, restart on RC
drop, refuse restart on outage, relaunch from cold via a scope, trip the
relaunch breaker, detect a crash loop, detect a reboot. This is the coverage the
unit suite cannot reach.

**Live.** Mocked tmux cannot model real target semantics. Mocks once hid a bug
where the exact-match form `-t "=NAME"` returns an *empty* pane for
`capture-pane`, silently blinding the watchdog. So two tests exercise the real
thing: a CI-safe one drives a real tmux session with a fake pane and no claude,
and an opt-in `live-claude` one spins a real but handicapped
`claude --remote-control` in a throwaway dir (unique RC name, killed
immediately) and asserts the watchdog detects and accepts its **real** trust
prompt. That one needs credentials, so it is local-only and never runs in CI.
Both stub-tmux suites now model the `=NAME` rejection, so the regression cannot
quietly return.

## Security considerations

- This watchdog can drive a privileged session and auto-approves non-denylisted
  commands. **Review `MUTATION_RE` against your environment** before running it
  unattended; a denylist is never complete.
- The catastrophic match runs against a wrap-joined capture to resist
  line-break evasion, but gate decisions ultimately read pane text, which can
  contain arbitrary content. Treat auto-approval as a convenience, not a
  security boundary.
- ntfy topics are shared bearer capabilities (read + inject). Use an
  authenticated or self-hosted instance for anything sensitive; keep alert
  bodies generic (this tool does).
- The session's Remote Control URL is itself reach-to-control. Protect it like
  a credential, and never paste it into shared logs.

See [SECURITY.md](SECURITY.md) for the full threat model, the denylist's known
limits, and the preconditions you are accepting by running this unattended.

## Compatibility

**Tested against Claude Code `2.1.220`.** The Claude Code *CLI version* is the
compatibility factor that matters: detection keys off the CLI's behavior and its
(undocumented) TUI strings, so a future release can change them. Run a version at
or above the tested one, and re-validate after upgrades. `flight-doctor --selftest`
is a read-only drift canary that flags exactly this (version change, a detector
regex that stopped matching its fixture, hooks that stopped firing, lost auth).

**Model-agnostic.** The watchdog operates at the session / CLI layer, *below* the
model. It never inspects or depends on which Claude model the session runs, so the
model you pick (Opus / Sonnet / Haiku) does not affect it.

Remote Control is a recent Claude Code feature; if `claude --remote-control` is not
available, upgrade. (The structured-signal roadmap in [SECURITY.md](SECURITY.md)
uses newer sub-commands such as `claude auth status --json`.)

## Requirements & platform support

**Runtime dependencies** (the watchdog):
- **bash >= 4.4** (arrays + `set -u`-safe empty-array expansion)
- **tmux**, and the **`claude` CLI** with `--remote-control` support
- **GNU coreutils** (`stat -c`, `date`, `du`, `timeout`) + **grep / sed / awk**
- **iproute2** (`ss`) on Linux / **lsof** on macOS, for socket-truth RC-drop detection
- **util-linux** (`flock`) on Linux / a mkdir-lock fallback on macOS, for the single-instance guard
- **procps** (`pgrep` / `ps`)
- optional: **curl** (reachability probe + ntfy alerts), **jq** (hook receiver),
  **systemd** (any ~60s scheduler works, cron and launchd included)

**Platform support:**

| Platform | Status |
|---|---|
| Linux, glibc + GNU coreutils (Debian / Ubuntu / Fedora / Arch) | ✅ supported, CI-tested |
| Linux, musl / busybox (Alpine) | ✅ supported. `apk add bash coreutils iproute2 util-linux procps`; CI-tested |
| macOS | ⚠️ best-effort. The `ss`->`lsof`, `flock`->mkdir-lock and BSD-`stat` shims are validated on **real Apple silicon** (shim primitives on a physical M-series Mac + the full `macos.test.sh` and suites on a macOS CI runner); needs bash 4.4 + GNU coreutils (Homebrew). The one remaining gap is an end-to-end run with a real `claude` session |
| Windows | ❌ not native. Run it inside **WSL** (= Linux). It is a server-side tmux watchdog, not a desktop app |

This is a **Linux-first** tool. It lives on an always-on host next to tmux.

Read the status column as being about the *runtime*. A green CI job for a
platform only means the **test suites** pass there, with tmux, `ss` and `flock`
mocked.

## Documentation

- **[Docs site](https://wombat164.github.io/claude-flight/)**: tutorials,
  how-to guides, full configuration reference, and the reasoning behind the
  design.
- **[SECURITY.md](SECURITY.md)**: threat model and the preconditions you accept
  by running this unattended.
- **[CHANGELOG.md](CHANGELOG.md)**: what changed, per release.
- **[assets/BRAND.md](assets/BRAND.md)**: the visual identity, if you are
  touching the artwork.

When the docs and the script disagree, the script wins. Please open an issue.

## License

MIT. See [LICENSE](LICENSE).
