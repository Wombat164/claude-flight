---
title: Watch the watchdog
---

A watchdog that stops running is silent by nature: every alert it could send
comes from a run, and there are no runs. This project has had that failure. Its
lock leaked into the tmux server it had launched, every later run found the lock
taken, printed "another flight-doctor is running" and exited 0. systemd saw a
healthy unit for weeks.

Three things now stand against it.

## 1. The lock cannot leak, and a leaked one is retired

The launch closes the lock handle before it starts tmux. The run that holds the
lock writes its process id beside it. If the lock is taken while that process
is gone, nobody is working under it: the run retires that lock file, takes a
fresh one, logs `lock_leaked` and carries on. If another
`flight-doctor` really holds it for more than ten minutes
(`FLIGHT_LOCK_STALE_SECS`), that is logged as `lock_stale` and alerted.

## 2. Every completed run leaves a stamp

A run that gets past the lock writes the time to `last_pass` in the state
directory when it ends, whatever it found. A skipped run does not.

```bash
flight-doctor --selftest
```

fails when the stamp is older than ten minutes (`FLIGHT_PASS_STALE_SECS`).

## 3. A dead man's switch, outside the host

The two above still depend on something running on the host. To be told when
nothing does, let each completed run check in with a service that alerts when
the check-ins stop:

```bash
# ~/.config/flight-doctor.conf
FLIGHT_HEARTBEAT_URL="https://hc.example.org/ping/your-check-id"
```

Any service that takes a plain GET works (a self-hosted Healthchecks, for
one). Set its period to one minute and its grace time to about ten. The check-in
is sent at the end of every run that got past the lock, including runs that hold
for a person: it says the watchdog is working, not that the session is healthy.
Session problems reach you through the normal alerts.

The URL is a secret of the same kind as the alert topic: whoever has it can
keep your check green.

## Reading the signs

| You see | It means |
|---|---|
| `lock_leaked` in the log | a lock was held by something that is not a watchdog; it was retired. One occurrence after upgrading from 0.2.0 is expected. |
| `lock_stale` | a watchdog run has been going for over ten minutes. Look at it: `pgrep -af flight-doctor`. |
| "another flight-doctor is running" now and then | two runs overlapped (a manual one beside the timer's). Harmless. |
| `--selftest` fails on the last completed run | the timer is stopped, or every run is being skipped. `systemctl --user status flight-doctor.timer`. |
