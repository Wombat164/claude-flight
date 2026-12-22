# Changelog

All notable changes to this project are documented here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

The watchdog answered a prompt wrongly and then locked itself out, and said
nothing about either. Both are fixed, and both now have a test that can fail.

### Fixed

- Menus are answered by the highlighted option, never by position. `1` + Enter
  confirmed "No, exit" on a trust prompt drawn as an arrow list, and logged
  "accepted". The watchdog now reads the menu, moves to the wanted option,
  checks each move, presses Enter once, and logs success only after the prompt
  is gone. A menu it cannot read gets no key. See
  `wiki/content/explanation/menu-model.md`.
- Text that merely looks like a highlighted menu (printed by a command, above
  the real menu) can no longer take the place of the menu. Found by the fuzzer.
- The tmux server started by a relaunch inherited the single-instance lock and
  held it for as long as the session lived, so every later run skipped itself
  and exited 0. The launch closes the handle; a lock held while no other
  watchdog exists is retired (`lock_leaked`); a lock another watchdog holds for
  ten minutes is an error and an alert (`lock_stale`).
- A trust prompt that cannot be answered is held for a person. Before, the run
  went on and could restart the session sitting on it.
- Denylist: `git -C dir push`, `kubectl delete` of anything but a named pod,
  `terraform apply -destroy`, `rm -r` of any top-level path or data mount, and
  `find / -delete` were not on it. It reads a request row by row and with its
  rows joined, so a command wrapped over two rows is seen.
- Words on screen are no longer a prompt. Reading this project's own source in
  the session (the trust phrase, a gate-looking line, a denylisted command)
  stopped every run at a false hold with a false alert.
- The word "Waiting" in ordinary text restarted a healthy session. Only a
  status line that is just that word counts (`FLIGHT_WAITING_RE` for another
  wording).
- The lock names its owner, so a live watchdog keeps it under any name and a
  full disk cannot hand it to a second one.
- A full disk blinded the restart and relaunch breakers and the alert cooldown
  (a restart storm, an alert per run). A restart that cannot be recorded is not
  done; an alert whose cooldown cannot be recorded is not sent.
- "remote-control: re-established" was reported after a restart without
  looking. It now says so only with a connection (`rc_pending` otherwise).
- bash 3.2 (macOS) aborted on an empty array at the first alert, and the
  aborted run counted as completed.
- The lock for systems without `flock` is removed only by its owner.
- A CRLF checkout broke every script; `.gitattributes` pins LF.

### Added

- `bin/flight-doctor.fuzz.test.sh`: the menu rules against a simulated menu that
  misbehaves; prints its seed.
- A real-lock, real-tmux check that a launched server does not hold the lock.
- `last_pass` stamp and `FLIGHT_HEARTBEAT_URL` (a dead man's switch check-in) at
  the end of every run that got past the lock; `--selftest` fails on a stale stamp.
- `FLIGHT_WORKDIR` for the launcher. Claude Code never remembers trust for the
  home directory; `--selftest` warns when the session runs there.
- Releases now carry three bills of materials, CycloneDX 1.6 JSON: an SBOM, a
  CBOM (cryptography) and an AIBOM (runtime AI), listed in the release
  checksums. `tools/bom.py check` keeps the inventories complete in CI and in
  `ci/check-scaffolding.sh`; the release steps are in `docs/releasing.md`
  (the project ships no cryptography and calls no AI service itself, so the
  CBOM and AIBOM say so).

### Changed

- **Breaking: the watchdog no longer answers permission gates.** It sends them
  no key; a waiting gate is held, logged (`gate_hold`) and alerted, and one that
  matches the denylist is alerted with high priority (`mutation_hold`). Claude
  Code's auto mode and permission rules decide from the command itself; a tool
  that reads a screen cannot, and two independent reviews got requests approved
  that the screen did not fully show. **Before you upgrade**, set up those
  permission rules: a session that relied on the watchdog's approval will stop
  at its first gate.
- The project is now described as what is left for it to do: keep a headless
  Remote Control session reachable and tell you when it is not.
- The denylist (`FLIGHT_MUTATION_EXTRA`, `FLIGHT_DENYLIST_FILE`) now only decides
  how urgent the alert is. The hold message no longer suggests `send-keys`.
- CI: a newer push to a pull request cancels the older run, every job has a
  timeout, actions are pinned by commit hash and checkouts keep no
  credentials. Branch pushes run CI on `main`, `dev` and tags only (pull
  requests run on their own), and a merge group runs it too. Job names are
  unchanged.

## [0.2.0] - 2026-07-28

Cold start now survives. The watchdog could keep an existing session alive but
could never bootstrap one.

### Fixed

- Relaunch is detached from the caller's cgroup via `systemd-run --user --scope`
  when running under systemd. A `Type=oneshot` unit with the default
  `KillMode=control-group` reaped a tmux server born in its cgroup, so a cold
  relaunch died seconds later and the watchdog looped indefinitely while every
  run reported success ([#4](https://github.com/Wombat164/claude-flight/issues/4)).
- `KillMode=process` in the shipped unit, as a backstop for the plain-tmux
  fallback path.
- `FLIGHT_RESUME_FILE` is honoured by the watchdog, not just the launcher. The
  two were previously out of sync.
- The launcher's `PATH` hardening is folded back in, so a timer-driven relaunch
  cannot fail with `rc=127` when `claude` lives in `~/.local/bin`.

### Added

- Relaunches count toward the circuit breaker. At the cap the watchdog stops
  relaunching, logs `relaunch_flap` and escalates once with a long cooldown
  (`FLIGHT_ESCALATION_COOLDOWN_SECS`, default 6h) instead of dripping one
  notification per cooldown indefinitely. A relaunch that dies immediately logs
  `relaunch_died`.
- Host-reboot detection via `boot_id`, which resets both breaker budgets.
- Inner crash-loop detection: repeated launcher exit banners mean the wrapper is
  respawning a dying process, which neither relaunch nor kill+resume can fix.
  Auth-aware, so an expired credential is reported as "run `/login`".
  Corroborated against process age (`FLIGHT_CRASHLOOP_YOUNG_SECS`, default 90s),
  because the banner is ordinary pane text.
- Resume-pin self-heal from the `session.alive` hook sentinel when no pin exists.
  Never overwrites an operator-set pin, never writes under `--status`. The
  relaunch alert now states whether the conversation resumes or starts blank.
- Optional per-call cooldown argument on `alert()`.

### Docs

- The systemd cold-start gotcha and the new tunables are documented in the
  README and `flight-doctor.conf.example`.
- Docs site (Quartz) at <https://wombat164.github.io/claude-flight/>.

### Testing

- Unit 140 (was 123), integration 24 (was 13). New coverage: the
  `launch_detached` matrix, `maybe_repin`, per-call alert cooldowns, cold
  relaunch via scope, launch-died, the relaunch breaker, crash loop, and reboot
  detection.
- Tested against Claude Code 2.1.220.

## [0.1.0] - 2026-06-24

Initial public release.

### Added

- `flight-claude.sh`: tmux respawn wrapper for `claude --remote-control`, with a
  resume-pin so restarts continue the same conversation.
- `flight-doctor.sh`: the watchdog. Socket-truth Remote Control drop detection,
  outage-versus-idle discrimination, auth/credential/billing holds, wedged tool
  call recovery, stalled spinner recovery, routine permission-gate approval with
  a catastrophic denylist hold, and a restart circuit breaker.
- Structured event log with rotation, rate-limited heartbeat, read-only
  `--status`, and a `--selftest` drift canary.
- Optional ntfy alerting with generic bodies and a config-extensible denylist.
- Optional hook layer: lifecycle sentinels consumed sentinel-first with a
  pane-scrape fallback.
- Unit and integration suites; CI across ubuntu, debian, fedora, alpine and
  macOS.

[Unreleased]: https://github.com/Wombat164/claude-flight/compare/v0.2.0...HEAD
[0.2.0]: https://github.com/Wombat164/claude-flight/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/Wombat164/claude-flight/releases/tag/v0.1.0
