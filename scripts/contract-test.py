#!/usr/bin/env python3
"""Live contract test for Voice Hub's public `:8788` server.

The Swift `ContractTests` lock the wire strings (job states, engine tokens, voice
resolution) as pure logic. This proves the things logic can't: that a real remote
caller gets the documented shapes and status codes back over HTTP, that the
async submit→poll→result path is timeout-proof, that long input is transcribed
and synthesized WITHOUT truncation (Voice Hub owns chunking — the unlimited-length
contract), and that near-simultaneous callers never lose a result.

    python3 scripts/contract-test.py                 # full contract sweep (this Mac, no key)
    python3 scripts/contract-test.py --host 100.64.0.10 --api-key vhk_...  # a remote install
    python3 scripts/contract-test.py --require-key --api-key vhk_...   # "Require a key from this Mac too" is on
    python3 scripts/contract-test.py --quick         # skip the slow STT round-trip

Requires Voice Hub's Local API Server ON (Settings → Local API Server) with Whisper +
Kokoro enabled. Other devices need a named API key with both the stt and tts
scopes (`voice-hub --yes keys create contract-test`); `--token` is accepted as an old
name for `--api-key`. On this Mac without `--require-key`, Voice Hub does not
check keys at all (a sent key only names the caller in the access log), so the
key clauses expect 200 there and 401 everywhere a key is required. Exit code
0 = every contract clause held; 1 = a clause failed; 2 = server unreachable.
For network checks, run from another machine rather than hairpinning through
the host's own VPN address. Mirrors scripts/verify-voices.py.
"""

import argparse
import json
import struct
import sys
import time
import urllib.error
import urllib.request
import uuid

# A long, varied passage — comfortably past the ~90 s single-pass STT
# degeneration point once spoken, and long enough that a TTS truncation would be
# obvious in the audio duration. Repeated distinct sentences so a dropped chunk
# is detectable, not just a shorter tail.
LONG_TEXT = " ".join(
    f"This is sentence number {i}, and it exists to make the passage long "
    f"enough that any silent truncation of the input would be plainly visible."
    for i in range(1, 61)
)
SHORT_TEXT = "The quick brown fox jumps over the lazy dog."
TIMEOUT = 240

passed = failed = 0
API_KEY = ""   # set from --api-key; attached to model calls, never to /health
# Well-formed but never issued: refused wherever a key is required.
UNKNOWN_KEY = "vhk_00000000_" + "A" * 43


def check(ok, label, detail=""):
    global passed, failed
    if ok:
        passed += 1
        print(f"  \033[32mPASS\033[0m {label}")
    else:
        failed += 1
        print(f"  \033[31mFAIL\033[0m {label}" + (f" — {detail}" if detail else ""))
    return ok


def is_loopback(host):
    """This Mac: Voice Hub lets keyless callers in here unless a key is required."""
    host = host.strip("[]").lower()
    return host in ("localhost", "::1") or host.startswith("127.")


def key_is_required(host, require_key):
    """Whether Voice Hub checks keys for this run: another device always, this
    Mac only when "Require a key from this Mac too" is on (--require-key)."""
    return require_key or not is_loopback(host)


def unknown_key_expectation(key_required):
    """(status, reason, label) expected for a key that was never issued.

    Where a key is required it is refused with 401 invalid_key. On this Mac with
    the option off a presented key never refuses a request: it only names the
    caller, so the request gets the keyless same-Mac answer, 200.
    """
    if key_required:
        return 401, "invalid_key", "unknown key → 401 invalid_key"
    return 200, None, "this Mac, unknown key → 200 (a key never refuses a same-Mac request)"


def key_clause_label(key_required):
    """Label for the request made with --api-key. On this Mac without
    --require-key the key is not checked, so a 200 says nothing about it."""
    if key_required:
        return "protected endpoint with the key → 200"
    return ("protected endpoint with the key → 200 (this Mac does not check keys "
            "without --require-key; test the key from its device)")


def unknown_key_clause_holds(key_required, status, body):
    expected_status, expected_reason, _ = unknown_key_expectation(key_required)
    if status != expected_status:
        return False
    return expected_reason is None or error_reason(body) == expected_reason


def error_reason(body):
    """The `reason` of a 401/403 body (`code` on OpenAI routes), or None."""
    try:
        payload = json.loads(body)
    except Exception:
        return None
    if isinstance(payload.get("error"), dict):
        return payload["error"].get("code")
    return payload.get("reason")


def is_uuid(value):
    """A server ID: a UUID string (issue #80)."""
    try:
        return isinstance(value, str) and str(uuid.UUID(value)) == value
    except ValueError:
        return False


def server_info_problems(info, health, key_required, api_key=""):
    """Contract problems in a `GET /server/info` answer (issue #80), [] if none.

    `health` is the `/health` answer of the same server; `key_required` says
    whether the caller's key was checked (then `key` must describe it).
    """
    problems = []
    if not isinstance(info, dict):
        return ["not a JSON object"]
    expected = {"id", "name", "platform", "version", "port", "addresses", "models", "key"}
    if set(info) != expected:
        problems.append(f"fields {sorted(info)} != {sorted(expected)}")
    if info.get("id") != health.get("id"):
        problems.append("id differs from /health")
    if info.get("platform") != health.get("platform"):
        problems.append("platform differs from /health")
    if not isinstance(info.get("port"), int):
        problems.append("port is not a number")
    addresses = info.get("addresses")
    if not isinstance(addresses, list):
        problems.append("addresses is not a list")
        addresses = []
    for entry in addresses:
        if not isinstance(entry, dict) or entry.get("network") not in ("lan", "tailscale") \
                or not isinstance(entry.get("address"), str) or not isinstance(entry.get("open"), bool):
            problems.append(f"bad address entry {entry!r}")
            continue
        if entry["open"] == ("reason" in entry):
            problems.append(f"reason must be there exactly when open is false: {entry!r}")
        if "dns_name" in entry and entry["network"] != "tailscale":
            problems.append(f"dns_name on a non-Tailscale address: {entry!r}")
    models = info.get("models")
    tts = models.get("tts") if isinstance(models, dict) else None
    if not (isinstance(models, dict) and isinstance(models.get("stt"), list)
            and isinstance(tts, dict) and isinstance(tts.get("kokoro"), int) and isinstance(tts.get("piper"), int)):
        problems.append(f"models must be {{stt: [...], tts: {{kokoro: n, piper: n}}}}, got {models!r}")
    key = info.get("key")
    if key_required:
        if not (isinstance(key, dict) and isinstance(key.get("name"), str) and isinstance(key.get("scopes"), list)
                and "expires_at" in key):
            problems.append(f"key must describe the calling key, got {key!r}")
    elif key is not None:
        problems.append("a keyless caller on this machine must get key: null")
    text = json.dumps(info)
    if api_key and api_key in text:
        problems.append("the answer contains the key's secret")
    return problems


def request(url, payload=None, headers=None, raw=None, method=None, auth=True):
    """Return (status, body_bytes, content_type). Never raises on HTTP errors.

    payload → JSON body; raw → bytes body (for /stt audio upload).
    auth=False never attaches the API key.
    """
    if raw is not None:
        data = raw
    elif payload is not None:
        data = json.dumps(payload).encode()
    else:
        data = None
    hdrs = dict(headers or {})
    # Attach the key to everything EXCEPT /health (which is intentionally open).
    if auth and API_KEY and "/health" not in url:
        hdrs.setdefault("Authorization", f"Bearer {API_KEY}")
    req = urllib.request.Request(url, data=data, headers=hdrs, method=method)
    if payload is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=TIMEOUT) as r:
            return r.status, r.read(), r.headers.get("Content-Type", "")
    except urllib.error.HTTPError as e:
        return e.code, e.read(), e.headers.get("Content-Type", "")
    except Exception as e:  # connection refused, timeout, …
        return 0, str(e).encode(), ""


def wav_duration(data):
    """Seconds of audio in a RIFF/WAVE buffer, or None if it isn't valid WAV."""
    if len(data) < 44 or data[:4] != b"RIFF" or data[8:12] != b"WAVE":
        return None
    pos = 12
    rate = bits = channels = None
    while pos + 8 <= len(data):
        cid, size = struct.unpack("<4sI", data[pos:pos + 8])
        body = pos + 8
        if cid == b"fmt " and body + 16 <= len(data):
            channels, rate = struct.unpack("<HI", data[body + 2:body + 8])
            bits = struct.unpack("<H", data[body + 14:body + 16])[0]
        elif cid == b"data":
            if not (rate and bits and channels):
                return None
            return size / (rate * channels * (bits // 8))
        pos = body + size + (size & 1)
    return None


def poll_until_done(base, job_id, deadline=TIMEOUT):
    """Poll GET /jobs/{id} until state is done/failed. Returns the final status dict."""
    start = time.time()
    last = {}
    while time.time() - start < deadline:
        status, body, _ = request(f"{base}/jobs/{job_id}")
        if status != 200:
            return {"state": "unreachable", "http": status}
        last = json.loads(body)
        if last.get("state") in ("done", "failed"):
            return last
        time.sleep(0.4)
    return last or {"state": "timeout"}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=8788)
    ap.add_argument("--quick", action="store_true",
                    help="skip the slow long-audio STT round-trip")
    ap.add_argument("--api-key", "--token", dest="api_key", default="",
                    help="named API key (stt + tts scopes); needed for other hosts "
                         "and with --require-key. --token is the old name.")
    ap.add_argument("--require-key", action="store_true",
                    help="\"Require a key from this Mac too\" is on: expect 401 without a key on loopback")
    args = ap.parse_args()
    base = f"http://{args.host}:{args.port}"
    global API_KEY
    API_KEY = args.api_key.strip()

    print(f"\nVoice Hub contract test → {base}\n")

    # ── /health — provider/model metadata ───────────────────────────────────
    print("GET /health (metadata)")
    status, body, _ = request(f"{base}/health")
    if status != 200:
        print(f"  server not reachable at {base} ({body.decode(errors='replace')[:200]})")
        print("  turn on Settings → Local API Server (or: voice-hub --yes network api on), then re-run.")
        return 2
    health = json.loads(body)
    check(health.get("status") == "ok", "status ok")
    check(bool(health.get("version")) and bool(health.get("build")),
          f"reports version {health.get('version')} / build {health.get('build')}")
    for eng in ("whisper", "kokoro"):
        check(isinstance(health.get(eng), bool),
              f"advertises {eng} callable state ({health.get(eng)})")
    kokoro_on = bool(health.get("kokoro"))
    whisper_on = bool(health.get("whisper"))

    # ── auth contract: named API keys ───────────────────────────────────────
    print("\nAuth contract (API keys)")
    key_required = key_is_required(args.host, args.require_key)
    # /health must answer WITHOUT a key (discovery stays open).
    st, _, _ = request(f"{base}/health", auth=False)
    check(st == 200, "/health is reachable without a key")
    # Without a key: 401 from other hosts (or with --require-key), else 200 —
    # same-Mac callers such as Hermes send no key.
    st, body, _ = request(f"{base}/voices", auth=False)
    if key_required:
        check(st == 401 and error_reason(body) == "missing_key",
              "protected endpoint without a key → 401 missing_key", f"got {st} {body[:120]!r}")
    else:
        check(st == 200, "this Mac without a key → 200 (keyless same-Mac default)", f"got {st}")
    # A key that was never issued: 401 invalid_key where a key is required
    # (another device, or --require-key). On this Mac with the option off a key
    # only names the caller and never refuses the request, so same-Mac clients
    # that always send a placeholder key keep working: 200.
    st, body, _ = request(f"{base}/voices", headers={"Authorization": f"Bearer {UNKNOWN_KEY}"}, auth=False)
    check(unknown_key_clause_holds(key_required, st, body),
          unknown_key_expectation(key_required)[2], f"got {st} {body[:120]!r}")

    # ── server identity (issue #80) ─────────────────────────────────────────
    print("\nServer identity (/health id, GET /server/info)")
    if "id" not in health:
        # An older server: no id, so a client never asks /server/info there.
        print("  older server: /health has no id; /server/info checks skipped")
    else:
        check(is_uuid(health.get("id")), "/health id is a server ID (UUID)", f"got {health.get('id')!r}")
        check(health.get("platform") in ("linux", "macos"), "/health platform is linux or macos",
              f"got {health.get('platform')!r}")
        check("addresses" not in health, "/health lists no addresses")
        st, body, _ = request(f"{base}/server/info", auth=False)
        if key_required:
            check(st == 401 and error_reason(body) == "missing_key",
                  "/server/info without a key → 401 missing_key", f"got {st} {body[:120]!r}")
        else:
            check(st == 200, "this Mac without a key → /server/info 200 (keyless same-Mac default)", f"got {st}")
        if API_KEY or not key_required:
            st, body, _ = request(f"{base}/server/info")
            ok = check(st == 200, "/server/info with the key → 200" if API_KEY else "/server/info → 200",
                       f"got {st} {body[:120]!r}")
            if ok:
                try:
                    info = json.loads(body)
                except ValueError:
                    info = None
                # On this Mac without --require-key the caller is keyless (key: null).
                problems = server_info_problems(info, health, key_required, API_KEY)
                check(not problems, "/server/info shape: id as /health, addresses with reasons, models, calling key",
                      "; ".join(problems))
    # ── POST /pair (#96): with no code waiting, a fixed refusal ─────────────
    if "pairing" in health:
        print("\nPairing (POST /pair, #96)")
        check(isinstance(health.get("pairing"), bool), "/health pairing is a boolean", f"got {health.get('pairing')!r}")
        if health.get("pairing") is False:
            st, body, _ = request(f"{base}/pair", payload={"code": "0000-0000"}, auth=False)
            check(st == 403 and error_reason(body) == "pairing_closed",
                  "/pair with no code waiting → 403 pairing_closed", f"got {st} {body[:120]!r}")
            st2, body2, _ = request(f"{base}/pair", payload={"code": "1111-1111"}, auth=False)
            check(st2 == 403 and body2 == body, "/pair refusals are the same bytes whatever the code")
            check(API_KEY == "" or API_KEY.encode() not in body, "/pair never echoes a key")
        else:
            print("  a pairing code is waiting on this server: /pair checks skipped (a wrong code would use a try)")
    else:
        print("\n  older server: /health has no pairing; /pair checks skipped")
    if API_KEY:
        st, body, _ = request(f"{base}/voices")
        check(st == 200, key_clause_label(key_required),
              f"got {st} {error_reason(body) or ''} (the key needs the tts scope)")
    elif key_required:
        print("  this host needs a key for the model calls: pass --api-key (stt + tts scopes)")
        print(f"\n{'─'*52}\n  {passed} passed, {failed} failed\n")
        return 0 if failed == 0 else 1

    # ── /tts sync (wav) ─────────────────────────────────────────────────────
    print("\nPOST /tts — synchronous")
    if not kokoro_on:
        check(False, "kokoro must be ON for the TTS contract (Settings → Models)")
    else:
        status, body, ctype = request(f"{base}/tts", {"text": SHORT_TEXT})
        check(status == 200 and "audio/wav" in ctype and wav_duration(body),
              "wav synthesis returns audio/wav bytes", f"got {status} {ctype} {len(body)}B")

        # ── ogg negotiation ─────────────────────────────────────────────────
        status, body, ctype = request(f"{base}/tts", {"text": SHORT_TEXT, "format": "ogg"})
        check(status == 200 and "ogg" in ctype, "format=ogg returns audio/ogg",
              f"got {status} {ctype}")

    # ── /tts errors ─────────────────────────────────────────────────────────
    print("\nPOST /tts — error contract")
    status, body, _ = request(f"{base}/tts", {"text": ""})
    check(status == 400, "empty text → 400", f"got {status}")
    status, body, ctype = request(f"{base}/tts", {"text": SHORT_TEXT, "voice": "Nonexistent"})
    ok = status == 400 and "audio" not in ctype
    check(ok, "unknown voice → 400, no audio", f"got {status} {ctype}")
    if ok:
        err = json.loads(body)
        check(err.get("error") == "unknown voice" and "available" in err,
              "unknown-voice body names the error + lists available")

    # ── /tts async submit → poll → result (timeout-proof path) ──────────────
    print("\nPOST /tts?async=1 — submit / poll / result")
    if kokoro_on:
        status, body, _ = request(f"{base}/tts?async=1", {"text": SHORT_TEXT})
        ok = status == 202
        check(ok, "async submit returns 202", f"got {status}")
        if ok:
            sub = json.loads(body)
            # A job handed a free worker slot immediately is already "running" at
            # 202-time — both are valid submit states; only terminal states aren't.
            check(sub.get("state") in ("queued", "running") and sub.get("kind") == "tts"
                  and sub.get("engine") == "kokoro" and bool(sub.get("id")),
                  "202 body has id + state=queued|running + kind=tts + engine=kokoro",
                  f"got {sub}")
            job_id = sub.get("id")

            # /result before done must be 425, not garbage
            st, _, _ = request(f"{base}/jobs/{job_id}/result")
            check(st in (425, 200), "early /result is 425 (or already 200)", f"got {st}")

            final = poll_until_done(base, job_id)
            check(final.get("state") == "done", "job reaches state=done",
                  f"ended {final.get('state')}")
            check(final.get("result_url") == f"/jobs/{job_id}/result",
                  "done status advertises result_url")
            st, rbody, rctype = request(f"{base}/jobs/{job_id}/result")
            check(st == 200 and "audio" in rctype and len(rbody) > 0,
                  "GET /jobs/{id}/result returns the audio bytes", f"got {st} {rctype}")

    # ── job lifecycle errors ────────────────────────────────────────────────
    print("\nGET /jobs/{id} — lifecycle errors")
    st, _, _ = request(f"{base}/jobs/does-not-exist")
    check(st == 404, "unknown job id → 404", f"got {st}")
    st, _, _ = request(f"{base}/jobs/does-not-exist/result")
    check(st == 404, "unknown job result → 404", f"got {st}")

    # ── concurrency: near-simultaneous callers never lose a result ───────────
    print("\nConcurrency — simultaneous async callers")
    if kokoro_on:
        ids = []
        for i in range(3):
            st, b, _ = request(f"{base}/tts?async=1",
                               {"text": f"Concurrent reply number {i}."})
            if st == 202:
                ids.append(json.loads(b)["id"])
        check(len(ids) == 3, "all 3 concurrent submissions accepted", f"got {len(ids)}")
        done = 0
        for jid in ids:
            if poll_until_done(base, jid).get("state") == "done":
                st, rb, _ = request(f"{base}/jobs/{jid}/result")
                if st == 200 and len(rb) > 0:
                    done += 1
        check(done == len(ids), f"all {len(ids)} results retrievable — nothing lost",
              f"only {done} came back")

    # ── unlimited-length contract: long input is NOT truncated ──────────────
    print("\nUnlimited-length contract (Voice Hub owns chunking)")
    if kokoro_on:
        # A short and a ~7000-char passage: the long one must yield audio that is
        # clearly, proportionally longer — a truncated engine would cap it.
        _, sbody, _ = request(f"{base}/tts", {"text": SHORT_TEXT})
        _, lbody, _ = request(f"{base}/tts", {"text": LONG_TEXT})
        sdur, ldur = wav_duration(sbody), wav_duration(lbody)
        if sdur and ldur:
            ratio = ldur / sdur
            check(ratio > 8,
                  f"long text ({len(LONG_TEXT)} chars) yields {ldur:.0f}s vs {sdur:.1f}s "
                  f"(×{ratio:.0f}) — not truncated", f"ratio only ×{ratio:.1f}")
        else:
            check(False, "could not measure long-vs-short duration")

    # ── STT round-trip (TTS a known passage, transcribe it back) ────────────
    if not args.quick and whisper_on and kokoro_on:
        print("\nSTT round-trip — long audio transcribed without truncation")
        _, audio, actype = request(f"{base}/tts", {"text": LONG_TEXT})
        adur = wav_duration(audio)
        if adur and "audio/wav" in actype:
            print(f"  (synthesized {adur:.0f}s of audio to transcribe)")
            st, b, _ = request(f"{base}/stt", raw=audio,
                               headers={"Content-Type": "audio/wav"})
            check(st == 200, "POST /stt returns 200", f"got {st}")
            if st == 200:
                text = json.loads(b).get("text", "")
                # A truncated transcript would miss the late sentences; check that
                # a number from near the END of the passage survived.
                check("sentence number 1" in text.lower() or "sentence number one" in text.lower(),
                      "transcript includes the opening")
                check("60" in text or "sixty" in text.lower(),
                      "transcript reaches sentence 60 — long-form not truncated",
                      f"tail missing; got {len(text)} chars")
        else:
            check(False, "could not synthesize audio for the STT round-trip")
    elif not args.quick:
        print("\nSTT round-trip — skipped (needs whisper + kokoro ON)")

    # ── STT error contract ──────────────────────────────────────────────────
    print("\nPOST /stt — error contract")
    st, _, _ = request(f"{base}/stt", raw=b"", headers={"Content-Type": "audio/wav"})
    check(st == 400, "empty audio → 400", f"got {st}")
    st, _, _ = request(f"{base}/stt", raw=b"not audio at all", headers={"Content-Type": "audio/wav"})
    check(st in (400, 500), "undecodable audio → 4xx/5xx, not a fake transcript", f"got {st}")

    print(f"\n{'─'*52}\n  {passed} passed, {failed} failed\n")
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
