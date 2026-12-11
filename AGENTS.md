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

