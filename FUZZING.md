# Fuzzing

This project is a shell script that reads a terminal screen and presses keys. It
parses no file format and takes no network input, so a coverage-guided fuzzer
(ClusterFuzzLite, OSS-Fuzz) has nothing to instrument here. What can go wrong is
narrower and worse: a key pressed on the wrong screen.

That part is fuzzed.

## What is fuzzed

`bin/flight-doctor.fuzz.test.sh` runs the menu model (how the watchdog answers
the trust prompt and a routine permission gate) against a simulated terminal
that misbehaves on purpose:

- layouts: numbered or not, boxed or not, either selector mark, the wanted
  option anywhere, up to a dozen options
- keys that are ignored, that jump two lines, that wrap around
- a highlight that disappears, or two of them
- a menu that is reordered or replaced after the first key
- a dangerous command that appears on screen between two keys
- menu-looking text inside the command being asked about
- a request whose top has scrolled off the screen
- a dangerous command wrapped over two rows, at a word or inside one
- screens of garbage, including regex and shell metacharacters

It checks properties, not examples: only Down, Up and Enter are ever sent; at
most one Enter; that Enter lands on the wanted option as the simulator knows it,
never while a dangerous command is on screen or the top of the request is not; success is reported only after
it; and a well-behaved menu is answered. The rules are in
[the menu model](wiki/content/explanation/menu-model.md).

## Running it

```sh
bin/flight-doctor.fuzz.test.sh                       # 600 cases, a new seed
FUZZ_N=5000 bin/flight-doctor.fuzz.test.sh           # more
FUZZ_SEED=12345 bin/flight-doctor.fuzz.test.sh       # reproduce a failure
```

CI runs it on every push. A failure prints the seed and the case.

## What it found

Text printed by a command that looks like a highlighted menu, above a real menu
whose highlight is on another answer, took the Enter meant for the menu. Fixed
before release by requiring the menu to be the last thing on screen.

## What is not fuzzed

The denylist of catastrophic commands. It is a list of patterns, and a list is
never complete; see [SECURITY.md](SECURITY.md). The simulated terminal is also
not Claude Code: `bin/flight-doctor.live-claude.test.sh` is the check against
the real thing.
