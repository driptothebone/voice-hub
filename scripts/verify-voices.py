#!/usr/bin/env python3
"""Live verification of Voice Hub's voice catalog against a running server.

The Swift tests cover resolution logic; this covers the thing logic can't prove —
that every voice the catalog offers actually SYNTHESIZES real audio through the
network path, and that a bad request is refused instead of quietly speaking as
someone else.

    python3 scripts/verify-voices.py                  # full sweep (all served voices)
    python3 scripts/verify-voices.py --quick          # contract + a 4-voice sample
    python3 scripts/verify-voices.py --host 1.2.3.4   # verify a remote install

Requires Voice Hub's network server to be ON (Settings → Network Server).
"""

import argparse
import json
import struct
import sys
import urllib.error
import urllib.request

SENTENCE = "The quick brown fox jumps over the lazy dog."
TIMEOUT = 180

# Backward-compatible aliases → the raw id they must keep resolving to. A change
# here silently changes the selected voice for an existing API client.
CLIENT_CONTRACT = {
    "Heart": "af_heart", "River": "af_river", "Michael": "am_michael",
    "Adam": "am_adam", "Bella": "af_bella", "Daniel": "bm_daniel",
    "Lewis": "bm_lewis", "George": "bm_george", "Santa": "am_santa",
    "Echo": "am_echo", "Onyx": "am_onyx",
}

passed = failed = 0


def check(ok, label, detail=""):
    global passed, failed
    if ok:
        passed += 1
        print(f"  \033[32mPASS\033[0m {label}")
    else:
        failed += 1
        print(f"  \033[31mFAIL\033[0m {label}" + (f" — {detail}" if detail else ""))
    return ok


def request(url, payload=None, headers=None):
    """Return (status, body_bytes, content_type). Never raises on HTTP errors."""
    data = json.dumps(payload).encode() if payload is not None else None
    req = urllib.request.Request(url, data=data, headers=headers or {})
    if data:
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
    pos, rate, bits, channels = 12, None, None, None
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


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=8788)
    ap.add_argument("--quick", action="store_true",
                    help="skip the per-voice synthesis sweep (sample 4 instead)")
    args = ap.parse_args()
    base = f"http://{args.host}:{args.port}"

    print(f"\nVoice Hub voice verification → {base}\n")

    status, body, _ = request(f"{base}/health")
    if status != 200:
        print(f"  server not reachable at {base} ({body.decode(errors='replace')[:200]})")
        print("  turn on Settings → Network Server, then re-run.")
        return 2
    health = json.loads(body)
    print(f"  server v{health.get('version')} (build {health.get('build')}), "
          f"kokoro={'on' if health.get('kokoro') else 'OFF'}\n")

    # ── GET /voices reflects the installed catalog ──────────────────────────
    print("GET /voices")
    status, body, _ = request(f"{base}/voices")
    if not check(status == 200, "endpoint responds 200", f"got {status}"):
        return 1
    catalog = json.loads(body)
    voices = catalog.get("voices", [])
    unavailable = catalog.get("unavailable", [])
    check(len(voices) > 0, f"lists {len(voices)} available voices")
    check(all(v.get("installed") for v in voices), "every available voice is installed")
    check(all("id" in v and "locale" in v and "name" in v for v in voices),
          "every entry carries name + raw id + locale")
    check(all("reason" in v for v in unavailable),
          f"all {len(unavailable)} unavailable entries explain why")
    check(catalog.get("default") in [v["name"] for v in voices],
          "the default voice is itself available")
    names = [v["name"] for v in voices]
    check(len(names) == len(set(names)), "friendly names are unique")

    # ── Backward compatibility for aliases already in use ───────────────────
    print("\nClient alias contract")
    by_name = {v["name"]: v for v in voices}
    for alias, expected_id in sorted(CLIENT_CONTRACT.items()):
        entry = by_name.get(alias)
        check(entry is not None and entry["id"] == expected_id,
              f"{alias} → {expected_id}",
              f"got {entry['id'] if entry else 'MISSING'}")

    # ── Strict resolution: bad input must never become a different voice ────
    print("\nStrict resolution")
    status, body, ctype = request(f"{base}/tts",
                                  {"text": SENTENCE, "voice": "Nonexistent"})
    check(status == 400 and "audio" not in ctype,
          "unknown voice → 400, no audio", f"got {status} {ctype}")
    if status == 400:
        err = json.loads(body)
        check("available" in err, "the error lists available alternatives")

    unserved = next((v["name"] for v in unavailable), None)
    if unserved:
        status, body, ctype = request(f"{base}/tts", {"text": SENTENCE, "voice": unserved})
        check(status == 400 and "audio" not in ctype,
              f"unavailable voice ({unserved}) → 400", f"got {status}")

    status, body, _ = request(f"{base}/tts", {"text": SENTENCE})
    check(status == 200 and wav_duration(body) is not None,
          "omitted voice → default voice audio", f"got {status}")

    raw_id = voices[0]["id"]
    status, body, _ = request(f"{base}/tts", {"text": SENTENCE, "voice": raw_id})
    check(status == 200 and wav_duration(body) is not None,
          f"raw id ({raw_id}) synthesizes", f"got {status}")

    status, body, _ = request(f"{base}/tts",
                              {"text": SENTENCE, "voice": voices[0]["name"].upper()})
    check(status == 200, "friendly name is case-insensitive", f"got {status}")

    # ── One real synthesis per catalogued voice ─────────────────────────────
    sweep = voices[:4] if args.quick else voices
    print(f"\nSynthesis sweep ({len(sweep)} voice{'s' if len(sweep) != 1 else ''})")
    durations = {}
    for v in sweep:
        status, body, ctype = request(f"{base}/tts", {"text": SENTENCE, "voice": v["name"]})
        dur = wav_duration(body) if status == 200 else None
        ok = status == 200 and dur is not None and dur > 0.4
        durations[v["name"]] = dur
        check(ok, f"{v['name']:<12} {v['id']:<14} "
                  f"{f'{dur:.2f}s' if dur else '—':>7}",
              f"status={status} bytes={len(body)}")

    # Different voices must produce different audio — identical durations across
    # the board would mean the server is ignoring `voice` and speaking as one.
    if len(durations) >= 4:
        distinct = len({round(d, 2) for d in durations.values() if d})
        check(distinct > 1, "voices produce distinct audio (not all one voice)",
              "every voice returned identical audio length")

    print(f"\n{passed} passed, {failed} failed\n")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
