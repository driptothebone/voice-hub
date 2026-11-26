# macOS approvals: what Voice Hub asks for, and why

Voice Hub processes speech on your Mac by default. It has no account, telemetry
or cloud speech service. macOS still asks you to approve a few things, because the app
listens to your microphone and types text into other apps. This page lists every
prompt you can see, when it appears, what it is used for, and what happens if you
say no.

macOS asks for approvals as you use the features that need them.

To see what is already approved and what is still missing, run `voice-hub doctor`
(see [CLI.md](CLI.md#doctor)). It lists each approval with its status and the
exact click needed, which is also how an agent helping you knows what to ask
for. Only a Microphone that is denied or restricted makes doctor exit with
code 7 (a person must act). A missing Accessibility approval and prompts macOS
has not shown yet are listed as `info`; a refused Automation approval is a
`warning`, because pasting and Speak Selection need it. The command cannot
approve anything for you: macOS accepts these only from a person at the Mac.

## 1. First launch: "Downloaded from the internet"

**When:** the first time you open the app after downloading it.

**Why:** macOS may ask you to confirm you meant to open the download. Releases
starting with 1.6.62 are signed with Apple Developer ID and notarized by Apple.

**What to do:** verify the download as shown in [INSTALL.md](INSTALL.md), then
click **Open** on the standard confirmation. If macOS blocks the app or reports
malware, stop and follow the guidance in the installation guide.

If you upgrade from a build signed with a different certificate, macOS may ask
for Microphone and Accessibility approvals again.

## 2. Microphone

**When:** the first time you dictate (Dictate button, the F16 hotkey, or
`voice-hub dictation start`, which exits with code 7 until you click **Allow**).
Dictation needs a downloaded Whisper model first, so the prompt cannot appear
before that download.

**Why:** to record what you say so Whisper can transcribe it on your Mac.

**Where the audio goes:** the app keeps queued recordings on disk so they can
survive a crash or restart. It removes them when the job is finished or
discarded; failed jobs that can be retried may keep their audio. With **This Mac**
selected, audio stays on this Mac. Choosing **Speech servers** can send audio
to those servers. Details: [PRIVACY.md](../PRIVACY.md).

**If you say no:** text-to-speech still works; dictation can't start. You can turn
it on later in **System Settings → Privacy & Security → Microphone**.

## 3. Accessibility

**When:** when Voice Hub tries to deliver a transcript into another app or you
use **Speak Selection** (or its shortcut) to read text from another app.

**Why:**

- **Typing the text in directly.** With Accessibility, Voice Hub inserts the
  transcript straight into the text field you were in, without touching your
  clipboard.
- **Checking it is still the right place.** Before inserting, Voice Hub checks
  that the target app, window and text field captured when you stop dictating are
  still in front (for example, that a browser didn't switch to the address bar or
  another tab). If anything changed, it holds the text for you to insert
  manually instead of pasting it somewhere wrong.

- **Reading a selection.** Voice Hub needs Accessibility to send the copy
  shortcut to the app whose text you want to hear.

For insertion checks, Voice Hub inspects the destination window and field. It does not record your keystrokes or read other apps' content in the
background.

**If you say no:** dictation still works. Depending on the destination, Voice
Hub may fall back to a paste, leave the transcript on the clipboard, or hold it
for manual insertion. Use **Copy Last** or **Recent** to retrieve it. To read
aloud without Accessibility, type or paste the text in Voice Hub and click
**Speak**.

**Change it:** System Settings → Privacy & Security → Accessibility.

## 4. Automation: "Voice Hub wants access to control System Events"

**When:** when Voice Hub first asks System Events to copy selected text or
paste a transcript.

**Why:** Voice Hub asks System Events to press **⌘C** (to copy the text you
highlighted, so it can be read aloud) or **⌘V** (to paste a transcript). Your
original clipboard is restored after Speak Selection copies text.

**If you say no:** type or paste text into Voice Hub's own box to have it read
aloud, and paste transcripts yourself with ⌘V.

**Change it:** System Settings → Privacy & Security → Automation → Voice Hub.

## 5. Network prompts (only if you turn on network access)

Voice Hub has an optional local HTTP server for your own tools. By default it
is off, and when you turn it on it listens **only on this Mac** (`127.0.0.1`),
which does not need Local Network access. Normal same-Mac CLI commands use the
local socket. Remote `--host` requests and speech server discovery or
connection can use the network.

Other devices need a **named API key**, so you first create one (Settings →
Local API → **Create key…**, or `voice-hub --yes keys create <name>`), or pair another Voice Hub app using
**Add a device…**. The **Local network (Wi-Fi/LAN)** and **Tailscale** switches
stay closed unless a usable key exists or a pairing code is waiting. macOS may
ask:

- **"Do you want the application Voice Hub to accept incoming network
  connections?"** if the macOS firewall is on. Click **Allow** only if you want
  other devices to reach Voice Hub.
- **Local Network access** ("Voice Hub would like to find and connect to devices
  on your local network"), on recent macOS versions. Click **Allow** for the
  same reason. You can change it later in **System Settings → Privacy &
  Security → Local Network**.

`voice-hub doctor` reports whether the firewall is on. macOS does not let apps
read the Local Network setting, so doctor shows it as unknown; if another device
cannot connect, check that setting.

**If you say no:** Voice Hub keeps working on this Mac; other devices cannot
reach it.

## What Voice Hub does not ask for

No Screen Recording, Input Monitoring, Full Disk Access, Camera, Contacts,
Calendar, Location or Photos. The global dictation hotkey uses a standard macOS
hotkey registration that needs no permission. Voice Hub uses your keychain
only if you add a speech server: that server's key is
saved there, and nowhere else. The API keys Voice Hub itself hands out are
stored as fingerprints in a file only you can read.

## Internet access

With speech processing set to **This Mac**, internet access is not needed for
dictation or read-aloud once the runtimes and models are installed:

- **Download 3.1 GB** in Settings → Models (or `voice-hub models download
  large-v3`) fetches the Whisper `large-v3` model, and the optional **Download
  1.6 GB** (or `voice-hub models download large-v3-turbo`) fetches the faster,
  slightly less accurate `large-v3-turbo` model. Both come from a pinned
  [whisper.cpp model revision](MODEL-DISTRIBUTION.md) on Hugging Face, and each
  file is checked against its exact size and SHA-256 before it is used.
- **Download 354 MB** on the **Kokoro read-aloud model** row fetches its model
  and voice files, checked the same way. Other optional models are listed in
  [Model distribution](MODEL-DISTRIBUTION.md).
- **Settings → About → Check for Updates** sends a request to GitHub only when
  you use it (or run `voice-hub update check`).

If you choose **Speech servers**, Voice Hub can send audio for transcription
and text for read-aloud to the servers you added.
