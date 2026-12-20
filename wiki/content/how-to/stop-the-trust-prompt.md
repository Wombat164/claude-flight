---
title: Stop the trust prompt coming back
---

Claude Code asks "do you trust this folder?" before it works in one. It
remembers the answer for a project folder. It does **not** remember it for your
home directory: there the question returns at every launch, and Claude Code has
no setting to change that
([Claude Code security](https://code.claude.com/docs/en/security#additional-safeguards)).

The launcher starts the session in the home directory by default, so a default
installation is asked at every relaunch. The watchdog answers the prompt (see
[How it answers a menu](../explanation/menu-model)), but a prompt that never
appears cannot be answered wrongly.

`flight-doctor --selftest` tells you which case you are in.

## Give the session its own folder

1. Make a folder and tell both scripts about it, in
   `~/.config/flight-doctor.conf`:

   ```bash
   mkdir -p ~/flight
   echo 'FLIGHT_WORKDIR="$HOME/flight"' >> ~/.config/flight-doctor.conf
   ```

2. Trust it once. Start Claude Code there by hand and answer the prompt:

   ```bash
   cd ~/flight && claude
   ```

   Claude Code records this in `~/.claude.json` as
   `projects["<folder>"].hasTrustDialogAccepted`
   ([Claude Code permissions](https://code.claude.com/docs/en/permissions#what-runs-before-you-trust-a-folder)).
   Inside a git repository the folder that counts is the repository root.

3. Clear the resume pin and restart the session. A pinned conversation resumes
   only from the folder it was started in, so the first launch in the new
   folder starts a new conversation:

   ```bash
   : > ~/.local/state/flight-resume
   tmux kill-session -t flight      # the watchdog relaunches it within a minute
   ```

4. Check:

   ```bash
   flight-doctor --selftest
   ```

## If you keep the home directory

It works. The prompt is answered at each launch by reading which option is
highlighted. When it cannot be read, the watchdog sends no key, alerts
("trust prompt needs you") and holds until you answer it:

```bash
tmux attach -t flight
```
