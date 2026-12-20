---
title: How it answers a menu
---

The watchdog answers two menus by itself: the "trust this folder" prompt and a
routine permission gate. Both are drawn by a terminal interface that is free to
change, and has. This page is the model the watchdog follows so that a changed
layout costs a missed answer and never a wrong one.

## What went wrong before

Up to 0.2.0 a menu was answered by position: the key `1`, then Enter. That held
while "Yes" was the first option of a numbered list. When the trust prompt
became an arrow list that opens on "No, exit", `1` did nothing and Enter
confirmed "No, exit". The session exited, the launcher started it again, and the
log said "accepted trust-folder prompt" each time.

The log line was written before the key was sent. Nothing read the screen
afterwards.

## The rules

| | Rule |
|---|---|
| M1 | One capture decides. The highlight, the wanted option and the denylist are read from the same capture, the last one before a key. |
| M2 | The menu is the unbroken block of lines around the wanted option. It is the last thing on screen, at least two lines long, with exactly one highlighted line and the wanted option exactly once. Anything else is unreadable. |
| M3 | The only keys are Down, Up and one Enter. Never a digit, never text. |
| M4 | Every move is checked: the highlight must come exactly one line closer. A key that did something else ends the attempt, without an Enter. |
| M5 | Enter is sent only while the highlight is on the wanted option. |
| M6 | Success is logged only after it is seen. For the trust prompt that means the prompt is gone. |
| M7 | A permission gate is confirmed only when its whole request is on screen: the rule line that opens the dialog is visible above the menu, nothing in it is folded away, and the denylist clears it read as one command, also when the command is wrapped over two rows. |

An unreadable menu gets no key at all. The run logs why and, for the trust
prompt, alerts and holds: nothing further down may restart a session that is
sitting on a prompt.

## The states

```
            capture
               |
        +------v-------+   not readable (M2)      +----------------+
        |     READ     |------------------------->| HELD, no key   |
        +------+-------+                          | *_unread       |
               | readable                         +----------------+
        +------v-------+   denylist hit (gates)   +----------------+
        |    CHECK     |------------------------->| HELD, no Enter |
        +------+-------+                          | gate_changed   |
               |                                  +----------------+
     highlight | on the wanted option?
        no     |      yes
   +-----------+-----------+
   |                       |
+--v-----------+     +-----v--------+   prompt still there   +-------------+
| MOVE one line|     |    ENTER     |----------------------->| *_stuck     |
| Down or Up   |     +-----+--------+                        +-------------+
+--+-----------+           | prompt gone
   | capture again         v
   | one line closer?   ANSWERED (logged now)
   |   yes: back to READ
   |   no:  HELD, no Enter (*_drift)
```

At most four moves (`FLIGHT_MENU_MAX_MOVES`), then it stops.

## Why "the last thing on screen"

A permission gate shows the command it asks about. That command is text the
session produced, and it can contain anything, including lines that look like a
highlighted menu. If the watchdog took such lines for the menu, its Enter would
land on the real menu below, on whatever is highlighted there.

The fuzzer found exactly this. So the menu the watchdog reads must be the last
block on screen, with at most two more lines below it (a key hint) and none of
them looking like an option. Text above the real menu can no longer stand in
for it.

## How it is tested

`bin/flight-doctor.fuzz.test.sh` runs the model against a simulated menu that
misbehaves on purpose: other layouts, a boxed frame, keys that are ignored or
jump two lines, a highlight that disappears, a menu that is replaced after the
first key, a dangerous command that appears between two keys, and screens of
garbage. It does not ask that every menu gets answered. It checks what must
never happen:

- a key other than Down, Up or Enter
- more than one Enter, or more than the allowed moves
- an Enter on any option but the wanted one, as the simulator knows it
- an Enter while a denylisted command is on screen
- success reported without that Enter, or while the trust prompt stayed

and that a well-behaved menu within reach is answered, so the rest is not
satisfied by doing nothing. A failure prints its seed.

## What it cannot see, it does not approve

An independent review broke an earlier form of this in two ways. A long request
pushed its dangerous first line off the top of the screen, and the visible rest
was approved. And a command that the interface wrapped over two rows matched no
pattern, because each row was checked alone.

Hence M7. A gate whose opening rule line is not on screen is not answered: it is
held and you are told (`gate_hold`). The denylist reads the request row by row,
with the rows joined, and with each pair of rows glued together.

This is still reading a screen, and a second review showed how far that goes.
A heredoc with a line of dashes passes for the top of the dialog. A question
Claude asks you with "1. Yes / 2. No" is drawn like a permission prompt and
would be answered "Yes". M7 guards against accident, not against a screen
that means something else than it shows. The open holes are listed in
[SECURITY.md](https://github.com/Wombat164/claude-flight/blob/main/SECURITY.md). If you do not need the watchdog to answer gates, turn that off
(`FLIGHT_APPROVE=off`) and let Claude Code's own auto mode and permission rules
decide; they see the command itself.

## What the model does not cover

- **The moment between the capture and the key.** A screen that changes in
  those milliseconds is answered as it was. Only a decision made inside Claude
  Code (a permission hook that sees the command as data) closes that gap. That
  is planned, not built.
- **A highlight shown by colour alone.** The watchdog reads plain text and finds
  the highlight by its selector mark. A menu without one is unreadable, which
  means held, not guessed.
- **The denylist itself.** This model decides where an Enter may go. Whether a
  command should be approved at all is the denylist's job, and that is the weak
  part: see the [Safety model](safety-model).
