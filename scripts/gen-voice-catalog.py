#!/usr/bin/env python3
"""Generate the canonical Kokoro voice catalog from the installed voice archive.

The catalog (VoiceHub/kokoro-voices.json) is the ONE source of truth consumed by
every TTS entry point — the Swift UI/resolver and both synthesis scripts. It is
generated from the real archive so a catalog entry can never name a voice that
isn't actually installed, then committed to the repo and shipped in the bundle.

Re-run after replacing voices-v1.0.bin:

    python3 scripts/gen-voice-catalog.py

Language support note: Kokoro phonemizes through espeak-ng. That is accurate for
English and the Latin-script European languages, but Japanese/Chinese need the
misaki[ja]/misaki[zh] phonemizers (not bundled) and espeak mangles them — it
reads kana as the literal words "Chinese letter" and drops Mandarin tone marks.
Hindi leaks (en)/(hi) language-switch markers into the phoneme string. Those
voices stay in the catalog (they ARE installed) but are marked unserved so the
resolver refuses them loudly instead of speaking garbage.
"""

import json
import os
import sys
import zipfile

ARCHIVE = os.path.join(
    os.environ.get(
        "VOICEHUB_MODELS_ROOT",
        os.path.expanduser("~/Library/Application Support/VoiceHub/Models"),
    ),
    "kokoro",
    "voices-v1.0.bin",
)
OUT = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                   "VoiceHub", "kokoro-voices.json")

# Kokoro voice-id prefixes: <locale-letter><gender-letter>_<name>
LOCALES = {
    "a": ("en-US", "en-us", "American English", True, None),
    "b": ("en-GB", "en-gb", "British English", True, None),
    "e": ("es-ES", "es", "Spanish", True, None),
    "f": ("fr-FR", "fr-fr", "French", True, None),
    "i": ("it-IT", "it", "Italian", False,
          "Italian is not served by this build (English, French and Spanish only)."),
    "p": ("pt-BR", "pt-br", "Portuguese", False,
          "Portuguese is not served by this build (English, French and Spanish only)."),
    "h": ("hi-IN", "hi", "Hindi", False,
          "Hindi phonemization leaks espeak language-switch markers; no Hindi phonemizer is bundled."),
    "j": ("ja-JP", "ja", "Japanese", False,
          "Japanese needs the misaki[ja] phonemizer, which is not bundled; espeak mangles kana."),
    "z": ("zh-CN", "cmn", "Chinese", False,
          "Mandarin needs the misaki[zh] phonemizer, which is not bundled; espeak drops tone marks."),
}

# Friendly names that must stay exact because existing API clients may persist
# them in configuration.
LEGACY_NAMES = {
    "af_heart": "Heart", "af_river": "River", "af_kore": "Kore",
    "af_sarah": "Sarah", "af_bella": "Bella",
    "am_michael": "Michael", "am_adam": "Adam", "am_onyx": "Onyx",
    "am_santa": "Santa", "am_echo": "Echo",
    "bf_emma": "Emma", "bm_lewis": "Lewis", "bm_daniel": "Daniel",
    "bm_george": "George",
    "ff_siwis": "Siwis FR",
}

# Suffix disambiguates names that repeat across locales (Santa is am_santa AND
# em_santa AND pm_santa; Alpha is hf_alpha AND jf_alpha; Dora is ef_dora AND
# pf_dora). English keeps the bare name; every other locale gets a tag.
LOCALE_TAG = {"e": "ES", "f": "FR", "i": "IT", "p": "PT", "h": "HI", "j": "JA", "z": "ZH"}


def friendly(voice_id: str) -> str:
    if voice_id in LEGACY_NAMES:
        return LEGACY_NAMES[voice_id]
    prefix, _, stem = voice_id.partition("_")
    base = stem.replace("_", " ").title()
    tag = LOCALE_TAG.get(prefix[0])
    return f"{base} {tag}" if tag else base


def main() -> int:
    if not os.path.exists(ARCHIVE):
        print(f"archive not found: {ARCHIVE}", file=sys.stderr)
        return 1

    with zipfile.ZipFile(ARCHIVE) as z:
        ids = sorted(n[:-4] for n in z.namelist() if n.endswith(".npy"))

    voices = []
    for vid in ids:
        prefix = vid.split("_")[0]
        loc = prefix[0]
        gender = "female" if len(prefix) > 1 and prefix[1] == "f" else "male"
        if loc not in LOCALES:
            print(f"unknown locale prefix in {vid!r} — add it to LOCALES", file=sys.stderr)
            return 1
        locale, lang, group, served, reason = LOCALES[loc]
        entry = {
            "id": vid,
            "name": friendly(vid),
            "locale": locale,
            "lang": lang,          # espeak-ng code passed to Kokoro.create()
            "group": group,        # UI grouping / display
            "gender": gender,
            "served": served,
        }
        if not served:
            entry["unavailableReason"] = reason
        voices.append(entry)

    names = [v["name"] for v in voices]
    dupes = {n for n in names if names.count(n) > 1}
    if dupes:
        print(f"duplicate friendly names: {sorted(dupes)}", file=sys.stderr)
        return 1

    catalog = {
        "version": 1,
        "engine": "kokoro",
        "archive": os.path.basename(ARCHIVE),
        "default": "River",
        "voices": voices,
    }
    with open(OUT, "w") as f:
        json.dump(catalog, f, indent=2)
        f.write("\n")

    served = sum(1 for v in voices if v["served"])
    print(f"wrote {OUT}: {len(voices)} voices ({served} served, {len(voices) - served} unserved)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
