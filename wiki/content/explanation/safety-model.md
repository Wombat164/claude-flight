---
title: Safety model
---

> [!warning]
> The watchdog does **not** decide what the agent may run. Claude Code's
> permission rules do, and behind them the real boundary is the OS privilege of
> the user the session runs as. Read
> [SECURITY.md](https://github.com/Wombat164/claude-flight/blob/main/SECURITY.md)
> in full before running this unattended.

## What the envelope is

An AI coding agent is a *copilot* when every action needs a hand on the yoke. It
edges toward *pilot* the way aviation autopilots earned trust: not by being
smarter, but by **envelope protection** -- hard limits it cannot cross, and a
human it pages when something nears the edge.

In an unattended session that envelope has two parts. **Claude Code** holds the
limits on what may run: permission rules and auto mode, decided from the command
itself. **`flight-doctor`** does the paging: it notices when the session waits for
you, has become unreachable, or should not be restarted.

## Why the denylist only sets the volume

The catastrophic check is a regex denylist (`MUTATION_RE`, plus
`FLIGHT_MUTATION_EXTRA` and `FLIGHT_DENYLIST_FILE`). It decides whether the alert
about a waiting gate is a normal or an urgent one, and nothing else.

Up to 0.2.0 it decided what got approved, and it was bypassed more than once: by
a command wrapped over two lines, by a gate that hid part of the request, by a
line that had scrolled off. Each time the *text the detector saw* differed from
the *command that would run*. That gap cannot be closed from outside, so the
approval was removed. The gap is still there for the alert: a normal alert does
not mean a harmless request.

## Menus are read, not assumed

A menu is answered by the option that is highlighted, never by its position,
and only when the menu can be read without doubt. An earlier version pressed
`1` and Enter; when the trust prompt changed its layout that confirmed "No"
while the log said "accepted". The rules, and the fuzzer that holds them, are
in [How it answers a menu](menu-model).

## Two-signal gating

Where a detector can be fooled by pane text alone, it is corroborated against
something structural:

- an auth-looking pane is confirmed with `claude auth status`
- a waiting gate needs its menu and a second sign: a "No" option, its wording,
  or the notification hook
- a crash loop is corroborated against process age, because the exit banner it
  looks for is ordinary text that appears whenever someone reads the launcher
  source on screen

That last one was a real false-positive found in review: this project gets
developed inside a flight session, so viewing its own launcher would have fired
an urgent alert. Pane text is evidence, not proof.

## What it will not do

It never answers a permission gate: it reports and alerts instead. It
never restarts into a wall it knows about: an outage or an expired credential
produces a hold. It never writes state under `--status`.

## Deploying it responsibly

- Run it as a user with the least privilege that still lets the work happen. The
  privilege of that user is your actual blast radius.
- Set up Claude Code's permission rules before going unattended, and add your own
  destructive commands to the denylist so those gates alert urgently.
- Treat the ntfy topic as a bearer credential: anyone who learns it reads your
  alerts and can post convincing fakes.
- Point `FLIGHT_ALERT_CLICK` at an auth-gated out-of-band terminal, never the
  session URL -- alerts often fire precisely when Remote Control is down, and
  the session URL is itself a credential.
- Do not point this at a host, account, or data you cannot afford to lose.
