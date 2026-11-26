# Security

## Supported release

Security fixes target the latest public release. The first public macOS release is 1.6.62.

## Reporting a vulnerability

Use the repository's **Security → Advisories → Report a vulnerability** flow.
If the private reporting flow is unavailable, do not disclose the vulnerability
in a public issue.

Do not file public reports containing API keys, recordings, transcripts, machine addresses, or other private data.

## Local server safety

- The HTTP API is off on fresh installations and binds `127.0.0.1` only when turned on.
- Local network and Tailscale access are separate explicit switches, and each stays closed unless a usable named API key exists or a one-time pairing code is waiting.
- Do not bind directly to a public interface.
- `/health` is unauthenticated and reveals version, build, engine readiness, server name, ID, platform and whether a pairing code is waiting. It does not list server addresses.
- Except for `/health` and the code-protected `POST /pair` route, remote callers must present a named key (`Authorization: Bearer` or `X-Voice-Hub-Token`) with the route's scope (`stt` or `tts`). Wrong, revoked or expired keys get `401`; a missing scope gets `403`. Keys never reach settings, history, model management or the access log.
- Keys are stored only as salted HMAC-SHA256 fingerprints and compared in constant time; the secret is shown once at creation and never logged.
- Callers on the same Mac need no key unless **Require a key from this Mac too** is on. That option protects against other user accounts and casual scripts; it is not a boundary against software running as the same user.
- Requests carrying an `Origin` header (that is, from a web page) are refused on every route, so a website cannot use the visitor's browser to reach the local server.
- The local control channel uses a Unix socket (folder mode 0700, socket mode 0600, peer user check), never a network port, so it cannot be reached from another machine or a browser.
- Keys are secrets, never source code; do not commit them or paste them into issues.

## Dependency integrity

Model installers verify reviewed SHA-256 digests, and both Whisper build
helpers check out immutable commits. A mismatch is an intentional hard
failure; do not bypass it without reviewing the replacement upstream artifact.

## macOS permissions

The macOS app may request Microphone, Accessibility, and Automation permissions for dictation and safe insertion. Use a stable signing identity for repeat builds so macOS can associate grants with the same application identity. Review source builds before granting these permissions.

## Model and audio privacy

Recognition and synthesis run locally. In-flight dictation audio is persisted only so queued work survives application failure; it is removed after completion or explicit discard. Users should protect their account and disk accordingly.
