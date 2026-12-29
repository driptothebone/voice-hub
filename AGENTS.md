# Instructions for agents

For how work is tracked (issues, labels, pull requests, releases), see [CONTRIBUTING.md](CONTRIBUTING.md).

## In every session

The person you work with often reads on a phone, between other things, with no context. They need to see at a glance where the work stands.

- A session works on one GitHub issue. Read the issue, its comments and any linked PR or review first, then do the research you need before proposing anything.
- Lead with the answer in plain words: what is wrong, what you found, and the fix you recommend, or the one choice you need from them. Leave out file paths, test names and history unless they ask.
- In an interactive session, make no edits until the person says go.
- Check a doubt before you raise it. For example, if CI runs the full test suite, green CI on the pushed head already proves the suite passed.
- Genuinely separate work you find becomes its own issue, not part of this PR.
- End every reply with exactly one status line, as the very last line:
  - `✅ PR #N ready to review`: pushed and marked ready for review on GitHub. CI and review run after that; you don't wait for them.
  - `✅ Nothing left here: <why, in a few words>`: merged, closed or handed off; the session can be closed.
  - `⏳ Not done: <what is left, in a few words>`
  - `❓ Waiting on you: <the one question>`

## Heavy work on the owner's computers

Only for computers that have the command `machines`. Skip this anywhere else.

- **Heavy build on the Mac mini** (Xcode, Swift, signing): put `mac-run --disk N --` in front. N is how many GB it needs while building. Builds run one after the other. When it refuses because the disk is too full, remove your project's own old build output, nothing else. In this project that means only the approved cleanup in [docs/BUILD-STORAGE.md](docs/BUILD-STORAGE.md).
- **Heavy command on a Linux computer** (keeps several cores busy for more than half a minute: builds, full test runs, renders): it has a queue too. `machines setup` prints the command and its rules; they are not repeated here because this repository is public. Add `--project <name>` when starting it over SSH outside a T3 thread.
- Run heavy commands in the background or with a long timeout. When the Linux queue says there is no room soon, tell the owner in this thread what takes the room and ask what to do, then carry on with work that needs no heavy command.
- If nobody answers, leave the job in the queue. Never go around the queue, stop someone else's job, or change the priority (`machines priority` is read-only for agents; only the owner changes it).
- **Need a simulator, phone, engine, model or other big tool?** Run `machines <name>` before you install one. It says which computer has it and how busy that is. "Unknown" or "not on the list" means ask the owner.
- Heavy commands here: `mac-run --disk 8 -- python3 scripts/bounded_build.py run` (the managed build; its approval rules still apply) and, in `VoiceHub/`, `mac-run --disk 10 -- swift test`
