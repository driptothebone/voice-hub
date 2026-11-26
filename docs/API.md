# HTTP API

The Voice Hub macOS app exposes a small HTTP/1.1 API on port `8788` by default. The API is disabled on a fresh install; when enabled it listens on loopback by default. Turn it on in Settings → Local API → **Enable local API**, or with `voice-hub --yes network api on`.

The downloadable app includes the runtimes, not the models. Install the models for local speech, or configure [speech servers](CLI.md#servers) to process speech on another Voice Hub instance.

## Who can call it

Voice Hub has two doors:

- **The `voice-hub` command on this Mac** uses a private local control channel, not this HTTP API. It works with the API off and never needs a key. See [CLI.md](CLI.md).
- **This HTTP API** serves programs on this Mac and, when you allow it, your other devices. Other devices authenticate with **named API keys**.

| Caller | Key needed? |
|---|---|
| A program on this Mac (`127.0.0.1`) | No, unless **Require a key from this Mac too** is on. While it is off, a key the program sends is never checked (see [Requests from this Mac](#requests-from-this-mac)). |
| A device on your local network or Tailscale | A named key for protected routes, with the required scope. `/health` and `POST /pair` do not need a key. |
| A web page in a browser | Always refused (see [Browser requests](#browser-requests)). |

## Network access (macOS)

Settings → Local API offers independent **Local network (Wi-Fi/LAN)** and **Tailscale** switches (`voice-hub --yes network lan on`, `voice-hub --yes network tailscale on`). Both are off by default; `127.0.0.1` clients remain allowed whenever the API is enabled (the loopback-only listener is IPv4). Local network allows RFC1918 (`10/8`, `172.16/12`, `192.168/16`), IPv4 link-local (`169.254/16`), IPv6 ULA (`fc00::/7`) and IPv6 link-local (`fe80::/10`), except the Tailscale ranges. Tailscale allows `100.64.0.0/10` and `fd7a:115c:a1e0::/48`. IPv4-mapped IPv6 addresses follow the IPv4 rules. Addresses inside the subnet of a container or VM bridge on the server (`docker0`, `br-*`, `veth*`, `virbr*`, `cni*`, `podman*`, `lxcbr*`) are not the Local network: they are not listed by `voice-hub network status` and such peers are treated like any other unlisted source (a container reaches the API through host networking, as `127.0.0.1`). Other source addresses are dropped before any HTTP request is read, including `/health`; no proxy headers can override the source. Enabling either remote switch binds a wildcard listener, but does **not** permit other source ranges.

**A remote switch opens only while at least one usable key exists** (not revoked, not expired) **or a pairing code waits** ([Pairing](#pairing)); while only a code waits, every route except `/health` and `POST /pair` still needs a key. With neither a usable key nor a waiting code the listener stays on loopback, Settings shows "Closed: create a key first." under the switch, and `voice-hub network status` reports `"reason": "no_keys"`. Voice Hub rechecks this at connection and request-header admission. If the last usable key is revoked or expires and no pairing code is waiting, new remote connections close without an HTTP answer, and a request on an existing connection can get `403` if its headers have not yet been admitted. An already-admitted upload is not reauthorized when its body finishes; it can proceed if the connection stays open. The listener returns to loopback shortly after, so a remote client may see "connection refused" or an empty reply instead of an HTTP status. `/health` remains open to admitted sources.

Existing explicit `network` users migrate to both switches on; `loopback` users and fresh installs remain loopback-only. `VOICEHUB_SERVER_BIND` overrides the persisted switches for a source launch: `loopback` (neither), `network` (both, legacy-compatible), `lan`, or `tailscale`. `VOICEHUB_SERVER_ENABLED` and `VOICEHUB_SERVER_PORT` also override persisted API settings. `VOICEHUB_SERVER_TOKEN` adds a temporary key named `env-override` (both scopes) for that launch only: it is kept in memory, never saved, and listed by `voice-hub keys list` with `"ephemeral": true`. The HTTP API does not provide TLS: use a trusted network, and prefer Tailscale for anything sensitive.

Requests must carry a `Host` header with `localhost` or an allowed numeric address and the listener port; DNS names (including Tailscale MagicDNS names) and mismatched ports are refused with `403`. Call the Mac by its numeric address; `voice-hub network status` lists it.

## Named API keys

Each device or integration gets its own key, so you can see who called and revoke one without affecting the others.

**Create** a key in Settings → Local API → **Create key…** (a name, Speech to text and/or Text to speech, and an expiry of Never, 30 days, 90 days or 1 year), or on the command line:

```bash
voice-hub --yes keys create transcription-client --scope stt --expires 90d
```

- The secret is shown **once**, when the key is created. Copy it then; Voice Hub cannot show it again. Secrets look like `vhk_<key id>_<random>`: the prefix `vhk_`, the 8-character key id, and 32 random bytes in base64url.
- Voice Hub stores only a fingerprint: for each key a random salt and the HMAC-SHA256 of the secret, in `api-keys.json` in its Application Support folder (readable only by you). Presented keys are compared in constant time. The server does not persist the secret or put it in logs. An explicit CLI `--to-file` writes the one-time copy into a private file for the client.
- Names are 1 to 64 letters, digits, `.`, `_` or `-`, unique among keys that are not revoked.
- **Expiry** is optional. An expired key is refused with `401 expired_key`; create a new one.
- **Revoke** one key at once without touching the others (**Revoke** in Settings, or `voice-hub keys revoke <name> --yes`). Revoked keys stay in `voice-hub keys list` with their revocation time; Settings lists active keys only.
- **Rename** a key without changing its secret (`voice-hub keys rename <old> <new>`).
- `voice-hub keys list` shows each key's name, scopes, creation and expiry dates, when it was last used, and the kind of network it was last used from (`loopback`, `lan` or `tailscale`); Settings shows each active key's name, scopes, expiry and last use. Last-used times are saved at most once a minute.

### Scopes

A key carries one or both scopes. Give each device only what it needs.

| Route | Required scope |
|---|---|
| `GET /health` | none (open to admitted sources, even with **Require a key from this Mac too**) |
| `POST /pair` | none: the one-time pairing code is the check ([Pairing](#pairing)) |
| `POST /stt`, `POST /v1/audio/transcriptions` | `stt` |
| `POST /tts`, `POST /v1/audio/speech`, `GET /voices`, `GET /v1/audio/voices`, `GET /v1/audio/models` | `tts` |
| `GET /v1/models`, `GET /jobs`, `GET /jobs/{id}`, `GET /jobs/{id}/result`, `GET /server/info` | any valid key |

A key polling a job must also have the scope of that job's kind (`stt` or `tts`), and sees only jobs it created itself. Any other job answers `404 {"error":"unknown job","state":"unknown"}`, so a key cannot even learn that another job exists. These rules apply wherever keys are checked: on another device, or on this Mac with **Require a key from this Mac too** on. On this Mac with that option off, every request counts as a keyless local caller, so the jobs it creates have no owner and, while the option stays off, any program on this Mac may poll them.

No key, whatever its scopes, can reach settings, transcript history, model management, the dictation queue or the access log. Those exist only on the local control channel.

### Sending a key

Use either header:

```http
Authorization: Bearer <key>
```

```http
X-Voice-Hub-Token: <key>
```

Where a key is required (another device, or this Mac with **Require a key from this Mac too** on), a presented key is always checked. On this Mac with that option off, a key never refuses a request and never changes what it may do: the request is allowed as a keyless local caller whatever it sends (a placeholder such as `sk-local`, a wrong, revoked or expired key, or a key without the route's scope). If the key is an active key, the access log still records its name. This keeps same-Mac clients that always send a key, such as OpenAI-style tools configured with a placeholder key, working.

Authorization is decided from the request headers before Voice Hub begins a body-sized receive, so a wrong key cannot consume the body budget merely by declaring a large `Content-Length`.

### 401 and 403

| Status | `reason` | When |
|---:|---|---|
| 401 | `missing_key` | No key from another device (or from this Mac, with **Require a key from this Mac too** on). |
| 401 | `invalid_key` | The key is unknown or wrong. |
| 401 | `revoked_key` | The key was revoked. |
| 401 | `expired_key` | The key has expired. |
| 403 | `missing_scope` | The key is valid but lacks the route's scope. |

These answers come from requests by other devices, and from this Mac only while **Require a key from this Mac too** is on. On this Mac with that option off, a key never causes them.

`revoked_key` and `expired_key` are reported only when the presented secret matches that key; any other wrong secret is `invalid_key`.

```json
{"error": "unauthorized", "reason": "missing_key"}
```

```json
{"error": "forbidden", "reason": "missing_scope", "required_scope": "stt"}
```

The OpenAI-compatible `/v1/...` routes keep the OpenAI error shape, with the reason as `code`:

```json
{"error": {"message": "...", "type": "...", "code": "missing_key"}}
```

`403` without a `reason` means the request was refused before any key check: a browser request, an unsupported `Host`, or a remote request whose headers reached admission after the last usable key was revoked or expired, with no pairing code waiting.

A Local network or Tailscale client whose own switch is off, while the other switch is on (so the listener accepts the connection), gets an immediate answer, before any request byte or key is read:

```
HTTP/1.1 403 Forbidden
{"error":"network_closed","network":"lan","hint":"On the server run: voice-hub --yes network lan on"}
```

`network` is `lan` or `tailscale`; the body is the same on every route and whatever key was sent, so it never tells whether a key is valid. The access log records it as `refused_network`. A short burst beyond 16 such answers in 5 seconds is closed without an answer.

With both switches off the listener is on `127.0.0.1` only, so other devices get "Connection refused". A connection from any other source (public addresses, container bridges), or made while neither a usable key nor a pairing code exists, gets no HTTP answer at all: it is closed before any request is read (curl reports "Empty reply from server" or "Connection reset by peer"). The access log records it as `refused_network` or `no_remote_key`.

### Requests from this Mac

Programs on this Mac reach the API on `127.0.0.1` without a key. A program running as you can already read your files and drive your apps, so a key on the same Mac adds friction rather than real protection, and keyless local access keeps existing integrations working unchanged.

A program on this Mac may still send a key, and some always do (OpenAI-style clients often insist on one). While **Require a key from this Mac too** is off, that key is not checked: a placeholder, wrong, revoked or expired key, or one without the route's scope, never makes the request fail, and a valid key gives no extra access. The request counts as a keyless local caller (`local` in the access log, with the key's name when it is an active key), and its async jobs have no owner. So a test with curl on this Mac proves nothing about a key: test it from the device that will use it, or turn the option on first.

**Require a key from this Mac too** (Settings → Local API, or `voice-hub network require-key on`; off by default) makes loopback clients present a key as well; without one they get `401 missing_key`, and a key they send is checked exactly as from another device. It protects against other user accounts on the Mac and against casual scripts. It is **not** a hard wall against software running as you: such software can still use the `voice-hub` command, which needs no key.

### Moving from the access token

Earlier versions had one shared access token. On the first launch of this version, if a token was set, Voice Hub imports it once as a key named `legacy-shared-token` (both scopes, marked `"legacy": true`) and removes the old setting. Because that token was also required from this Mac, **Require a key from this Mac too** is turned on for those users, so every caller sees exactly the same behaviour as before. The same secret keeps working, with either header. When each caller has its own key, revoke `legacy-shared-token` and, if you like, turn **Require a key from this Mac too** off again. Without a token there is nothing to migrate.

## Access log

Settings → Local API → **Show access log** opens the local JSONL file in Application Support; `voice-hub network access-log` prints the newest entries. It retains at most 1,000 entries or 1 MB, rotating oldest first. Each entry contains timestamp, peer IP, network kind, method, sanitized route, response status, duration in milliseconds, the **name** of the key used (if any) and how the request was authorized:

| Result | Meaning |
|---|---|
| `open` | `/health` and `POST /pair`, which need no key. |
| `local` | A request from this Mac with **Require a key from this Mac too** off. If it sent a key that is an active key, the entry also names that key; the key decided nothing. |
| `key` | Allowed with a valid key. |
| `missing_key`, `invalid_key`, `expired_key`, `revoked_key`, `missing_scope` | Refused, as in [401 and 403](#401-and-403). |
| `no_remote_key` | Refused: no usable key or waiting pairing code. New remote connections close without an HTTP answer; an existing connection can get `403` at request-header admission. |
| `refused_network`, `refused_browser`, `refused_host` | Refused: source address not allowed (`403 network_closed` when it is a switched-off Local network or Tailscale client, otherwise closed without an HTTP answer), browser `Origin`, or unsupported `Host` (both `403`). |

A connection closed without an HTTP answer is still logged with `status` 403 and method `-`, so the log shows the attempt even though the client received no status. It never records a key secret, request/response bodies, headers, audio, or text. Unknown paths are written as `/other` and job identifiers are redacted. The `voice-hub` command does not use this listener, so its requests do not appear here.

## Browser requests

Any request that carries an `Origin` header is refused with `403` on every
route, including `/health`. Browsers attach `Origin` to cross-origin requests
and to every POST, so this stops a web page from driving the local server
through the user's browser (a `no-cors` POST to `127.0.0.1`, or DNS
rebinding). Native clients such as curl, Python `requests`, or Swift
`URLSession` do not send `Origin`. Browser-based callers are not supported.

## Resource limits

- request headers are limited to 64 KiB;
- `/stt` and `/v1/audio/transcriptions` bodies are limited to 512 MiB; `/tts` and `/v1/audio/speech` to 1 MiB; `/pair` to 1 KiB;
- endpoints without request bodies reject a nonempty body;
- at most 16 HTTP connections and 512 MiB of declared body data are admitted
  concurrently;
- request headers must complete within five seconds, and body uploads must make
  progress at least every five seconds, so stalled pre-authentication clients
  cannot retain all connection slots;
- on macOS, body uploads also have a fixed deadline of
  `min(3600, 60 + Content-Length / 65536)` seconds after header admission; chunks
  cannot extend it. The 60-second slack and 64 KiB/s budget let a 30-minute
  16 kHz mono PCM WAV upload take about 16 minutes over LAN/Tailscale, while
  even the largest admitted upload is capped at one hour. This bounds upload
  time only, not transcription; expiry returns `408` and releases admission;
- job admission retains at most 32 queued jobs, 16 queued jobs per engine, and
  512 MiB of queued input estimates; completed-job metadata/results are also
  bounded independently of their five-minute expiry.

Capacity rejection returns `503` before a job or its work closure is retained.

## Health

```http
GET /health
```

Example:

```json
{
  "status": "ok",
  "app": "Voice Hub",
  "version": "1.6.65",
  "build": "1.6.65",
  "whisper": true,
  "kokoro": true,
  "piper": false,
  "enabled": {"whisper": true, "kokoro": true, "piper": false},
  "name": "studio-mac",
  "id": "6f1c2b3a-5d4e-4f60-8a7b-9c0d1e2f3a4b",
  "platform": "macos",
  "pairing": false
}
```

`name` is the server's own name (`VOICEHUB_SERVER_NAME`, else the host name without its domain); a client adding the server uses it as the default name. `id` is the **server ID**: a random UUID made at the first start and kept in `server-id` in the data folder (mode 0600). It never changes, not on a rename, a new address or a restart. A client uses it only to see that an address leads to the server it paired with; since `/health` is open, it trusts the ID only once `GET /server/info` with its key says the same. `platform` is `macos` for this release. `pairing` is `true` while a pairing code waits for a device (`voice-hub pair`, [Pairing](#pairing)), so a client can ask for the code; it never says who the code is for. `/health` never lists addresses. Older servers report no `id` and no `platform` (and `404` for `/server/info`); a server whose `server-id` file can't be read reports no `id` and leaves the file as it is.

Engine booleans describe callable local engines, not resident processes. They require enabled settings plus installed model/runtime prerequisites; a fresh install without a Whisper model reports `whisper: false`. The `enabled` object exposes desired toggle settings separately. `status: ok` means the HTTP service is responding, not that all engines are ready. Prerequisite checks reject missing/non-regular/empty model files and wrong-sized Whisper models; they do not hash gigabytes per request or guarantee inference success. Use Settings → Models → Verify / Repair, or `voice-hub models verify <id>`, for full SHA-256 verification.

## Server info

```http
GET /server/info
Authorization: Bearer <key>
```

Who this server is and where it can be reached, for a paired device. Any active key will do, with either scope; without one the answer is `401` (`403 missing_scope` for a key with no scope), as for every route that needs a key. On this machine with **Require a key from this Mac too** off, the keyless local caller is let in as everywhere else, and `key` is then `null`.

```json
{"id": "6f1c2b3a-5d4e-4f60-8a7b-9c0d1e2f3a4b", "name": "studio-mac", "platform": "macos", "version": "1.6.65", "port": 8788,
 "addresses": [{"network": "lan", "address": "192.0.2.10", "open": true},
               {"network": "tailscale", "address": "100.64.0.5", "dns_name": "studio-mac.example.ts.net",
                "open": false, "reason": "switch_off"}],
 "models": {"stt": ["base", "large-v3"], "tts": {"kokoro": 54, "piper": 0}},
 "key": {"name": "macbook", "scopes": ["stt", "tts"], "expires_at": null}}
```

- `id`, `name`, `platform` and `version` are the same as in `/health` (`null` when unknown).
- `addresses` lists the same Local network and Tailscale addresses as `voice-hub network status`, never container or VM bridges such as `docker0`. Closed paths are listed too, with `"open": false` and the `reason` from `network status` (`switch_off`, `no_keys`, `api_off`, `failed`), so a client can say why a path does not answer. `reason` is present only when `open` is `false`.
- `dns_name` (Tailscale addresses only) is this machine's MagicDNS name, when the `tailscale` command is installed and `tailscale status --json` reports one (asked at most once a minute, given up after 2 seconds); otherwise it is absent. The server refuses DNS names in `Host`, so a client connects to the numeric address and uses the name only to find the server again.
- `models` lists what the server can do now: the Whisper models it has (`stt`) and how many Kokoro and Piper voices it can speak (`tts`). An engine that is switched off, or has no model or runtime, counts as none: `"stt": []` and `0`, never an absent field.
- `key` describes the calling key only (name, scopes, expiry), never its secret. The answer never contains a secret, a key id or a client address.

## Pairing

```http
POST /pair
Content-Type: application/json

{"code": "K7QM-2XFD"}
```

How a new device gets its key. On the server, `voice-hub --yes pair <client-name>` (it hands out a code, so it needs `--yes`: [CLI](CLI.md#commands-that-share-a-secret-or-grant-control)) shows a one-time code and a `voicehub://pair` link, valid for 5 minutes. The device sends the code here once and gets its own key back; nobody copies a key. No key is needed for this route.

- `200 {"key": "vhk_…", "key_name": "laptop", "scopes": ["stt", "tts"], "server_id": "6f1c…"}`: the device's key, made now: both scopes, never expires, named after the client given to `pair`. Shown once; the server keeps only its fingerprint. `server_id` matches `id` in `/health`, and is omitted if the server ID is unavailable.
- `403 {"error": "forbidden", "reason": "wrong_code", "tries_left": 4}`: the code is wrong. The fifth wrong code ends the window.
- `403 {"error": "forbidden", "reason": "pairing_closed", "hint": "On the server run: voice-hub --yes pair <name>"}`: no code is waiting. No window, a used code, an expired one and one ended by wrong codes all give these same bytes. With no code waiting the answer comes from the headers, before the body is read.
- `400 {"error": "bad request", "reason": "bad_body", …}`: the body is not `{"code": "<string>"}`; it does not count as a try. A body over 1 KiB is `413`.
- `500 {"error": "pairing_failed", "message": …, "hint": "On the server run: voice-hub --yes pair laptop"}`: the code was right (and is used up), but the key could not be saved, or the name was taken meanwhile.
- Older servers answer `404`.

The code is 8 characters of Crockford base 32; case, spaces and the dash don't matter, and a typed `O` reads as `0`, `I` or `L` as `1`. One code waits at a time. The code is kept in memory only, never on disk, and neither the code nor the key is written to the access log or diagnostics. While a code waits, the Local network and Tailscale switches that are on open even before any key exists ([Network access](#network-access-macos)). The API speaks plain HTTP: on the local network the code and the key it returns travel unencrypted, like every key in every request; Tailscale encrypts its own path.

## Voices

```http
GET /voices
```

Returns `engine` (`kokoro`), `default`, `count`, `voices` and `unavailable`. Voice entries contain `name`, `id`, `locale`, `group`, `gender`, `installed` and, when the catalog supplies one, `reason`. This route only lists Kokoro, regardless of query parameters or the enabled switch. To list callable Piper voices, use `GET /v1/audio/voices` and look for IDs prefixed with `piper:`. Voice resolution is strict: an explicitly requested unknown or unavailable voice returns `400`; it is never silently replaced with a different speaker. Requires the `tts` scope when called with a key.

## Speech to text

```http
POST /stt?model=large-v3&language=en
Content-Type: application/octet-stream

<audio bytes>
```

Input may be WAV, Ogg, MP3, or another FFmpeg-readable format. Voice Hub normalizes it to 16 kHz mono PCM before whisper.cpp. Requires the `stt` scope when called with a key.

Parameters:

| Name | Default | Meaning |
|---|---|---|
| `model` | the model selected in Settings (`large-v3` by default) | A Whisper model available for your selected speech location: `base`, `small`, `medium`, `large-v3` or `large-v3-turbo` (or an explicitly installed custom Whisper id). An unknown or missing model returns `400` (`{"error":"unknown model","model":…,"available":[…]}`, plus `"reason":"not_installed"` when it is a model Voice Hub can download); Voice Hub never substitutes another model. With **Speech servers** selected, recognized downloadable model IDs can be requested even if not installed on this Mac. |
| `language` | the dictation language in Settings (`auto` on fresh installs) | A canonical lower-case Whisper language code (for example `en`, `fr`, `de`, `haw`, `yue`); `auto` detects the spoken language. Unknown codes return `400` with `unsupported language code X`, before job admission. Names, region tags and uppercase codes are not accepted. Saved explicit languages are kept. Omit or leave empty to use Settings. The same validation applies to OpenAI transcription requests. |
| `async` | false | Submit and poll instead of holding the request open. |

Synchronous response:

```json
{"text":"transcribed text","id":"job-uuid"}
```

## Text to speech

```http
POST /tts
Content-Type: application/json
Accept: audio/wav

{"text":"Hello","engine":"kokoro","voice":"River"}
```

Send `text` in a JSON object or send plain UTF-8 text as the body. `engine`, `voice` and `format` can go in the query string (which takes precedence for nonempty values) or JSON. Submit asynchronously with `?async=1` or `"async": true` in JSON.

| Name | Default | Meaning |
|---|---|---|
| `text` | required | Text to synthesize, up to 32,000 characters and 128,000 UTF-8 bytes after trimming. |
| `engine` | `kokoro` | `kokoro` or `piper`; never automatically substituted. |
| `voice` | engine default | Strict Kokoro name/id, or Piper id `en_US-ljspeech-high`. Unknown or incomplete explicit voice: `400`. Kokoro without a voice uses the catalog default, not your Settings voice. |
| `format` | `wav` (Ogg/Opus if `Accept` requests it) | `wav`, `ogg` or `opus` (both Ogg/Opus), `aac`, `flac`, `pcm`, or `mp3` when supported by FFmpeg. |
| `async` | false | Submit and poll. |

Explicit unknown or retired engine-prefixed voice ids return **400 unknown voice**; they never fall back to another voice. Unsupported speech model ids return **400 model_not_found** on the OpenAI speech route.

Successful synchronous requests return audio bytes. Unknown engines and voices return `400`; disabled engines return `503`. Kokoro is a download, not part of the app: with local speech selected and no Kokoro download, `/tts` returns `503 {"error": "kokoro not installed", "reason": "not_installed", "hint": "Download Kokoro in Voice Hub → Settings → Models, or run: voice-hub models download kokoro"}` (checked before the on/off switch and the voice). Requires the `tts` scope when called with a key. The API always speaks at normal speed; the **Speed** setting applies only to the app's own read-aloud.

## Using Voice Hub from agents and other devices

### Same Mac: Hermes and other local agents

A local agent can use Voice Hub as its speech provider with two small command adapters and no key. Hermes, for example, runs a command for each voice note and spoken reply; the adapters only need these requests:

```bash
# Speech to text: raw audio in, JSON out
curl -sS -X POST http://127.0.0.1:8788/stt \
  -H "Content-Type: audio/ogg" -H "Accept: application/json" \
  --data-binary @voice-note.ogg
# → {"text":"…","id":"…"}

# Text to speech: JSON in, WAV out
curl -sS -X POST http://127.0.0.1:8788/tts \
  -H "Content-Type: application/json" -H "Accept: audio/wav" \
  -d '{"text":"All done.","voice":"River"}' -o reply.wav
```

`Content-Type` may be `audio/ogg`, `audio/wav`, `audio/mpeg` or `application/octet-stream`; Voice Hub decodes whatever FFmpeg can read. These requests keep working unchanged across updates. If you turn on **Require a key from this Mac too**, give the adapters a key as well.

### Another machine: a key with the right scope

Create a key for each machine with only the scope it needs, turn on the matching network switch, and send the key with every request. Example: a Raspberry Pi project that transcribes speech over Tailscale.

On the Mac:

```bash
voice-hub --yes keys create transcription-client --scope stt --to-file transcription-client.key
voice-hub --yes network api on
voice-hub --yes network tailscale on
voice-hub network status          # shows the Mac's Tailscale address
```

Transfer the key securely to `~/.config/voice-hub/transcription-client.key` on the client (mode 600). The example writes a private temporary header file, then removes it when curl exits. Never print the header file:

```bash
(
  set -e
  umask 077
  header=$(mktemp "${TMPDIR:-/tmp}/voicehub-header.XXXXXXXX")
  trap 'rm -f "$header"' EXIT
  { printf 'Authorization: Bearer '; cat "$HOME/.config/voice-hub/transcription-client.key"; } > "$header"
  curl -q -sS -X POST -H @"$header" \
    -H "Content-Type: audio/wav" -H "Accept: application/json" \
    --data-binary @question.wav "http://100.64.0.5:8788/stt?language=en"
)
```

Replace `100.64.0.5` with the Mac's Tailscale address. This key can transcribe but gets `403 missing_scope` from `/tts`, and it can never change settings or read history. Revoke it from the Mac at any time with `voice-hub keys revoke transcription-client --yes`.

For a remote agent, set the Mac's numeric address as the base URL and have the HTTP adapter read the key from a private file and set the bearer header without logging it or passing the key on the command line. Use `--scope stt,tts` if the agent needs both routes.

## OpenAI-compatible endpoints

The local server also accepts OpenAI audio requests (same key, scope and Origin rules as above):

- `GET /v1/models` returns an OpenAI `object: "list"` of callable STT/TTS ids: `whisper-1` plus the downloaded Voice Hub Whisper models (any of `base`, `small`, `medium`, `large-v3`, `large-v3-turbo`) while Whisper is callable, and the speech model ids. Speech model ids `tts-1`, `tts-1-hd`, `gpt-4o-mini-tts`, and `kokoro` use Kokoro; `piper` (or a `piper:<voice>` voice) uses Piper. Any other speech model id returns `400` with code `model_not_found`.
- `POST /v1/audio/transcriptions` accepts `multipart/form-data` with required `file` and `model` and optional `language`, `response_format`. A Whisper model name in Voice Hub's own (whisper.cpp) naming, such as `large-v3`, `large-v3-turbo` or `medium`, is strict: it selects that model, and if that model is not downloaded the request fails with `400` (unknown model); Voice Hub never substitutes another model for it. Model names that are not Voice Hub's own, such as `whisper-1` or `gpt-4o-transcribe`, use the Whisper model selected in Settings. Formats: `json` (default, `{"text":"..."}`), `text`, and `verbose_json` (currently the same JSON as `json`; duration is not available without an extra media probe). `srt` and `vtt` return 400. The synchronous request uses the normal Whisper job queue and normalization path.
- `POST /v1/audio/speech` accepts JSON `{"model":"tts-1","input":"Hello","voice":"af_heart","response_format":"mp3","speed":1}`. Output formats: `mp3` (`audio/mpeg`, the default), `wav`, `opus`/`ogg` (Ogg/Opus, `audio/ogg`), `aac`, `flac`, `pcm` (raw signed 16-bit little-endian). MP3 requires an ffmpeg with `libmp3lame`; if absent it returns 400 before synthesis. The release includes an LGPL FFmpeg build with LAME; a source build uses the FFmpeg you supply. `speed` is validated (0.25–4) but ignored by these engines. An encode failure returns an error, never mislabeled WAV.
- `GET /v1/audio/voices` returns `{"voices":[{"id":"af_heart","name":"Heart (Kokoro)"},...]}` for callable Kokoro and Piper voices. Piper IDs use the `piper:` prefix. IDs work directly in `/v1/audio/speech`. `GET /v1/audio/models` returns `{"models":[{"id":"tts-1"},...]}` for available TTS models. Both endpoints follow the same key and Origin policy as other `/v1` routes.

All nine OpenAI voice names (`alloy`, `echo`, `fable`, `onyx`, `nova`, `shimmer`, `ash`, `coral`, `sage`) remain compatibility aliases to the configured Kokoro default (the selected local TTS voice if it is Kokoro; otherwise the catalog default). A native Voice Hub voice name/id is passed through strict resolution. Disabled engines, and a Kokoro that is not downloaded yet (`kokoro not installed`), return 503. OpenAI endpoints return errors shaped as `{"error":{"message":"...","type":"...","code":"..."}}`.

**Open WebUI:** Configure it as a server-side OpenAI audio client with base URL `http://127.0.0.1:8788/v1` when it runs on the same Mac (otherwise substitute the Mac’s numeric address), STT model `whisper-1`, and TTS model `tts-1`. If the API requires a key, configure one with both scopes. The model and voice discovery routes also require authorization in that case, so the pickers depend on whether the client sends the key for discovery. Direct browser requests are not supported.

## Asynchronous jobs

Add `?async=1` to `/stt` or `/tts`. `/tts` also accepts `"async": true` in a JSON body. The OpenAI-compatible POST routes are synchronous.

Submission response (`202`):

```json
{
  "id": "job-uuid",
  "state": "queued",
  "kind": "tts",
  "engine": "kokoro"
}
```

Poll:

```http
GET /jobs/job-uuid
```

All job status responses include `id`, `kind`, `engine` and `state`. States are `queued`, `running`, `done` and `failed`. Queued jobs can include a zero-based `queue_position`; failed jobs include `error`.

Completed STT job:

```json
{
  "id": "job-uuid",
  "kind": "stt",
  "engine": "whisper",
  "state": "done",
  "text": "transcribed text",
  "elapsed_ms": 1234
}
```

A completed TTS job includes `elapsed_ms`, `bytes`, `format` and `result_url`. The `format` field is `ogg` for Ogg/Opus and `wav` otherwise, so use the result’s HTTP `Content-Type` to identify other encodings. Fetch the result with:

```http
GET /jobs/job-uuid/result
```

For STT, the result route returns `{"text":"..."}`. Queued or running results return `425 Too Early`. Failed results return `500`. Unknown or expired IDs return `404`. Where keys are checked (another device, or this Mac with **Require a key from this Mac too** on), polling works only for jobs that same key created and only with the job's scope; other jobs also return `404`. Jobs created from this Mac with that option off, and jobs created by the `voice-hub` command, have no owner: while the option is off, any program on this Mac may poll them, whatever key it sends, but a caller whose key is checked (another device) never sees them.

## Queue behavior

| Engine | Default concurrency | Reason |
|---|---:|---|
| Whisper | 1 | `large-v3` is memory-intensive; serialize recognition. |
| Kokoro | 2 | Independent local subprocesses. |
| Piper | 2 | Independent local subprocesses. |

Completed results expire after five minutes and can be evicted earlier under the retention limits. `GET /jobs` returns aggregate `pending`, `running` (counts by engine), `tracked` and `caps` (concurrency limits by engine), not a list of job IDs. Use asynchronous submission for long recordings or long TTS text, but it does not remove the engine's execution limits: the macOS STT path has a 10-minute transcription deadline and a five-minute per-Whisper-process limit. Normalized audio is limited to one hour; the 512 MiB upload limit is separate. These are resource bounds, not a guaranteed 30-minute end-to-end voice-note contract or a promise that every recording below one hour will finish.

Keep the original audio until you have retrieved and checked the complete transcript. HTTP uploads are temporary server inputs, not a durable recording archive, and a timeout/failure is not proof that an input can be recovered from the server. A client or messaging platform may reject a file before it reaches Voice Hub. Split a long recording into shorter files if it fails; do not treat a missing tail as success.

## Status codes

| Code | Meaning |
|---:|---|
| 200 | Completed request or successful poll. |
| 202 | Asynchronous job accepted. |
| 400 | Invalid input, engine, model, or voice. |
| 401 | Key missing, wrong, revoked or expired (`reason` says which). Only from another device, or from this Mac with **Require a key from this Mac too** on. |
| 403 | Valid key without the route's scope (`reason: missing_scope`), with the same condition as `401`; or, without a `reason`, a browser request, an unsupported `Host`, or a remote request whose headers reached admission after the last usable key was revoked or expired, with no pairing code waiting. An upload admitted earlier is not reauthorized after the body arrives. A switched-off network can get `403 network_closed` if the other network has opened the listener. With neither a usable key nor an open pairing window, remote connections get no HTTP answer. |
| 404 | Unknown endpoint, or a job that is unknown, expired or not visible to this key. |
| 408 | The request body did not arrive before the upload deadline. |
| 413 | Body or speech text exceeds its size limit. |
| 425 | Job result is not ready. |
| 500 | Model or conversion failure. |
| 503 | Engine unavailable, connection/body budget exhausted, or job queue full. |

## Example client flow

```bash
job=$(curl -sS -X POST --data-binary @recording.wav \
  'http://127.0.0.1:8788/stt?async=1&model=large-v3&language=en')

# Read the id with your JSON tool, then poll:
curl -sS "http://127.0.0.1:8788/jobs/<id>"
curl -sS "http://127.0.0.1:8788/jobs/<id>/result"
```

From another machine, use the Mac’s numeric address and add `-H @"$header"` to each curl command inside the temporary-header block in [Another machine: a key with the right scope](#another-machine-a-key-with-the-right-scope).
