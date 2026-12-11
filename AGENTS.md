# Instructions for agents

For how work is tracked (issues, labels, pull requests, releases), see [CONTRIBUTING.md](CONTRIBUTING.md).

## In every session

The person you work with often reads on a phone, between other things, with no context. They need to see at a glance where the work stands.

- Lead with the answer in plain words, then what it means for them. Leave out file paths, test names and history unless they ask.
- Check a doubt before you raise it. For example, if CI runs the full test suite, green CI on the pushed head already proves the suite passed.
- End every reply with exactly one status line, as the very last line:
  - `✅ PR #N ready to review`: committed, pushed, not a draft, and CI is green on the pushed head. Wait for CI before writing it.
  - `✅ Nothing left here: <why, in a few words>`: merged, closed or handed off; the session can be closed.
  - `⏳ Not done: <what is left, in a few words>`
  - `❓ Waiting on you: <the one question>`

