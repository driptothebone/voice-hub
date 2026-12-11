import Foundation
import VoiceHubControl

/// One command or subcommand: what the parser accepts and what `--help` shows.
struct CLICommandSpec {
    let path: [String]
    /// Usage words after the command, e.g. "<id>" or "[<N>]".
    let arguments: String
    let minimumArguments: Int
    let maximumArguments: Int
    /// Command-specific options: flag, value name (nil for a switch), text.
    let options: [(flag: String, value: String?, text: String)]
    let summary: String
    let details: String?
    let examples: [String]

    var name: String { path.joined(separator: " ") }
    var optionFlags: Set<String> { Set(options.map(\.flag)) }

    var usage: String {
        let optionText = options.map { option in
            option.value.map { "[\(option.flag) \($0)]" } ?? "[\(option.flag)]"
        }
        return (["voice-hub", name, arguments] + optionText).filter { !$0.isEmpty }.joined(separator: " ")
    }

    init(_ path: [String], _ arguments: String = "", min: Int = 0, max: Int? = nil,
         options: [(flag: String, value: String?, text: String)] = [],
         summary: String, details: String? = nil, examples: [String]) {
        self.path = path
        self.arguments = arguments
        self.minimumArguments = min
        self.maximumArguments = max ?? min
        self.options = options
        self.summary = summary
        self.details = details
        self.examples = examples
    }
}

struct CLIGroupSpec {
    let name: String
    let summary: String
    let subcommands: [String]
}

enum CLISpecs {
    static let groups: [CLIGroupSpec] = [
        CLIGroupSpec(name: "playback", summary: "Pause, resume or stop the app's read-aloud.", subcommands: ["pause", "stop"]),
        CLIGroupSpec(name: "dictation", summary: "Record from the microphone and transcribe in the app.",
                     subcommands: ["start", "stop", "toggle", "cancel", "insert-last"]),
        CLIGroupSpec(name: "history", summary: "Recent transcripts.", subcommands: ["list", "show", "copy", "copy-last", "clear"]),
        CLIGroupSpec(name: "jobs", summary: "Dictation jobs that are waiting, held or failed.",
                     subcommands: ["list", "retry", "discard", "insert"]),
        CLIGroupSpec(name: "models", summary: "Speech models and engines.",
                     subcommands: ["list", "download", "verify", "repair", "cancel", "remove", "enable", "disable"]),
        CLIGroupSpec(name: "settings", summary: "Every setting from the Settings window.", subcommands: ["list", "get", "set"]),
        CLIGroupSpec(name: "audio", summary: "Microphones and speakers.", subcommands: ["devices"]),
        CLIGroupSpec(name: "network", summary: "The HTTP API for other devices: switches, port and access log.",
                     subcommands: ["status", "api", "lan", "tailscale", "port", "require-key", "access-log"]),
        CLIGroupSpec(name: "keys", summary: "Named API keys for other devices.", subcommands: ["list", "create", "revoke", "rename"]),
        CLIGroupSpec(name: "servers", summary: "This Mac's speech servers (Settings → Models → Speech servers): add by code, link or key, pair again, order, check. Mac only.",
                     subcommands: ["list", "found", "add", "pair-again", "rename", "move", "address", "remove", "remove-key",
                                   "reset", "check"]),
        CLIGroupSpec(name: "cli", summary: "The voice-hub command's link in ~/.local/bin (made by the app at launch).",
                     subcommands: ["status", "install", "remove"]),
        CLIGroupSpec(name: "update", summary: "Check GitHub for a newer Voice Hub release.", subcommands: ["check"]),
        CLIGroupSpec(name: "app", summary: "Start, quit or identify the running app.", subcommands: ["launch", "open", "quit", "relaunch", "info"]),
    ]

    static let commands: [CLICommandSpec] = [
        CLICommandSpec(["status"], summary: "Show the app version, engines, dictation, playback and network state.",
                       details: "Works on \(CLIPlatform.thisMachine) and, with --host, on another device (then it shows the API's health).",
                       examples: ["voice-hub status", "voice-hub --json status", "voice-hub --host 100.101.102.103 status"]),
        CLICommandSpec(["voices"], options: [("--engine", "kokoro|piper", "Which engine's voices to list (default kokoro).")],
                       summary: "List the voices you can speak with.",
                       examples: ["voice-hub voices", "voice-hub voices --engine piper", "voice-hub --json voices"]),
        CLICommandSpec(["languages"], summary: "List the dictation languages and the speech voices by language.",
                       examples: ["voice-hub languages"]),
        CLICommandSpec(["transcribe"], "<file>", min: 0, max: 1,
                       options: [("--language", "auto|en|fr|es", "Spoken language (default: the app's dictation language)."),
                                 ("--model", "ID", "Whisper model, for example large-v3 or large-v3-turbo (default: the app's selected model). An unknown or missing model fails; it is never replaced."),
                                 ("--job", "ID", "Instead of sending a file, wait for a transcription job that was already sent and print its text.")],
                       summary: "Transcribe an audio file (any format FFmpeg reads, up to 512 MiB).",
                       details: """
                       Voice Hub transcribes the file as a background job. The command prints the job id and its progress on stderr (JSON Lines on stdout with --json) and waits for as long as the job is queued or running; there is no time limit on the command's side.
                       If the command is interrupted (Ctrl-C) or loses contact with Voice Hub, the job keeps running in the app. Use the job id it printed to get the text: voice-hub transcribe --job <id>. Voice Hub keeps a finished result for 5 minutes.
                       Exit 9 means the model is not downloaded (voice-hub models download <id>); exit 5 means Voice Hub does not know the model you named.
                       """,
                       examples: ["voice-hub transcribe meeting.wav", "voice-hub transcribe note.ogg --language fr",
                                  "voice-hub --json transcribe interview.mp3 --model large-v3-turbo",
                                  "voice-hub transcribe --job 521E008E-5E11-4B62-BCCA-9ADAEFC56460"]),
        CLICommandSpec(["speak"], "\"<text>\"", min: 0, max: 1,
                       options: [("--voice", "NAME", "Voice name or id (strict: an unknown voice fails). Use piper:<voice> with --out for a Piper voice."),
                                 ("--out", "file.wav", "Save the speech to a WAV file instead of playing it."),
                                 ("--play", nil, "Synthesize through the API and play it from this command (the old behaviour)."),
                                 ("--selection", nil, "Instead of text: press the app's Speak button (the Speak box's text, else the text selected in the app you used last).")],
                       summary: "Read text aloud in the app, or save it as a WAV file.",
                       details: "On \(CLIPlatform.thisMachine) the app reads the text aloud with your engine, speaker and speed settings. With --host, the speech is made on the other device and played here. To hear a voice before choosing it (Settings' preview button), speak a sentence with --voice.",
                       examples: ["voice-hub speak \"Hello from Voice Hub\"", "voice-hub speak \"Bonjour\" --voice ff_siwis",
                                  "voice-hub speak \"Hello\" --voice River --out hello.wav", "voice-hub speak --selection"]),
        CLICommandSpec(["playback", "pause"], summary: "Pause the app's read-aloud, or resume it when paused.",
                       examples: ["voice-hub playback pause"]),
        CLICommandSpec(["playback", "stop"], summary: "Stop the app's read-aloud.", examples: ["voice-hub playback stop"]),
        CLICommandSpec(["dictation", "start"], summary: "Start recording from the microphone.",
                       details: "The first time, macOS asks a person to allow the microphone (exit code 7 until then).",
                       examples: ["voice-hub dictation start"]),
        CLICommandSpec(["dictation", "stop"],
                       options: [("--insert", nil, "Insert the transcript into the app in front, like the dictation shortcut."),
                                 ("--wait", nil, "Wait for the transcript and print it.")],
                       summary: "Stop recording and transcribe.",
                       details: "Without --insert the transcript only goes to history (and to the clipboard if auto-copy is on); it is never typed into another app.",
                       examples: ["voice-hub dictation stop --wait", "voice-hub dictation stop --insert"]),
        CLICommandSpec(["dictation", "toggle"], summary: "Start or stop recording, exactly like the dictation shortcut.",
                       examples: ["voice-hub dictation toggle"]),
        CLICommandSpec(["dictation", "cancel"], summary: "Discard the recording in progress and every queued dictation (needs --yes).",
                       examples: ["voice-hub --yes dictation cancel"]),
        CLICommandSpec(["dictation", "insert-last"], summary: "Insert the most recent transcript into the app in front.",
                       details: "Uses the same checks as the Insert button; the transcript is held if the target looks wrong.",
                       examples: ["voice-hub dictation insert-last"]),
        CLICommandSpec(["history", "list"],
                       options: [("--limit", "N", "How many entries (default 20)."),
                                 ("--full", nil, "Print the whole text of each entry.")],
                       summary: "List recent transcripts, newest first (number 1 is the newest).",
                       examples: ["voice-hub history list", "voice-hub history list --limit 5 --full"]),
        CLICommandSpec(["history", "show"], "<N>", min: 1, summary: "Print one transcript (by number, or by its id).",
                       examples: ["voice-hub history show 1"]),
        CLICommandSpec(["history", "copy"], "[<N>]", min: 0, max: 1,
                       summary: "Copy a transcript to the clipboard (the newest when N is left out).",
                       examples: ["voice-hub history copy 2"]),
        CLICommandSpec(["history", "copy-last"], summary: "Copy the newest transcript to the clipboard.",
                       examples: ["voice-hub history copy-last"]),
        CLICommandSpec(["history", "clear"], summary: "Delete every saved transcript (needs --yes).",
                       examples: ["voice-hub --yes history clear"]),
        CLICommandSpec(["jobs", "list"], summary: "List dictation jobs that are queued, transcribing, held or failed.",
                       examples: ["voice-hub jobs list"]),
        CLICommandSpec(["jobs", "retry"], "<id>", min: 1, summary: "Transcribe a failed job again.",
                       examples: ["voice-hub jobs retry 6F1C2A4E-8E0B-4A55-9D53-0B1E2F3A4B5C"]),
        CLICommandSpec(["jobs", "discard"], "<id>", min: 1, summary: "Discard a job and its recording (needs --yes).",
                       examples: ["voice-hub --yes jobs discard 6F1C2A4E-8E0B-4A55-9D53-0B1E2F3A4B5C"]),
        CLICommandSpec(["jobs", "insert"], "<id>", min: 1, summary: "Insert a held transcript, like the Insert button.",
                       examples: ["voice-hub jobs insert 6F1C2A4E-8E0B-4A55-9D53-0B1E2F3A4B5C"]),
        CLICommandSpec(["models", "list"], summary: "List models: installed, verified, size and which one is selected.",
                       examples: ["voice-hub models list", "voice-hub --json models list"]),
        CLICommandSpec(["models", "download"], "<id>", min: 1,
                       summary: "Download a model and check its size and SHA-256.",
                       details: "Models: large-v3 (the default speech-to-text model, 3.1 GB) and large-v3-turbo (optional, about 1.6 GB, faster and slightly less accurate). The download continues in the app if you stop this command.",
                       examples: ["voice-hub models download large-v3", "voice-hub --json models download large-v3-turbo"]),
        CLICommandSpec(["models", "verify"], "<id>", min: 1, summary: "Check an installed model's SHA-256.",
                       examples: ["voice-hub models verify large-v3"]),
        CLICommandSpec(["models", "repair"], "<id>", min: 1, summary: "Check a model and download it again if it is damaged.",
                       examples: ["voice-hub models repair large-v3"]),
        CLICommandSpec(["models", "cancel"], summary: "Stop the model download, repair or check that is running, like Settings' Cancel button.",
                       details: "Exits 5 when nothing is running. A cancelled download leaves any model that was already installed untouched.",
                       examples: ["voice-hub models cancel"]),
        CLICommandSpec(["models", "remove"], "<id>", min: 1, summary: "Delete a downloaded model from \(CLIPlatform.thisMachine) (needs --yes).",
                       examples: ["voice-hub --yes models remove large-v3-turbo"]),
        CLICommandSpec(["models", "enable"], "<engine>", min: 1, summary: "Turn on an engine: whisper, kokoro or piper.",
                       examples: ["voice-hub models enable piper"]),
        CLICommandSpec(["models", "disable"], "<engine>", min: 1, summary: "Turn off an engine: whisper, kokoro or piper.",
                       examples: ["voice-hub models disable piper"]),
        CLICommandSpec(["settings", "list"], summary: "List every setting with its value, type, allowed values and description.",
                       examples: ["voice-hub settings list", "voice-hub --json settings list"]),
        CLICommandSpec(["settings", "get"], "<key>", min: 1, summary: "Show one setting.",
                       examples: ["voice-hub settings get tts.voice"]),
        CLICommandSpec(["settings", "set"], "<key> <value>", min: 2, summary: "Change one setting. Setting the same value again is fine.",
                       details: "Booleans take on/off. Shortcuts look like F16, cmd+shift+d, a special key on its own (mic, dnd, spotlight) or none (none also clears a shortcut, like Settings' x button).\nTurning network.api, network.lan or network.tailscale on, or network.require_key_local off, grants control: \(ControlConsent.helpLine)",
                       examples: ["voice-hub settings set tts.speed 1.2", "voice-hub settings set stt.language fr",
                                  "voice-hub settings set shortcuts.dictation.1 F16", "voice-hub settings set interface.theme retro"]),
        CLICommandSpec(["audio", "devices"], summary: "List microphones and speakers, and which ones Voice Hub uses.",
                       examples: ["voice-hub audio devices"]),
        CLICommandSpec(["network", "status"], summary: "Show the API listener, each network switch and why it is open or closed.",
                       examples: ["voice-hub network status"]),
        CLICommandSpec(["network", "api"], "on|off", min: 1, summary: "Turn the local HTTP API on or off.",
                       details: "Turning it on grants control (programs on \(CLIPlatform.thisMachine) can use it without a key): \(ControlConsent.helpLine) Turning it off needs nothing.",
                       examples: ["voice-hub --yes network api on", "voice-hub network api off"]),
        CLICommandSpec(["network", "lan"], "on|off", min: 1,
                       summary: "Allow devices on your local network (needs an API key to open).",
                       details: "Turning it on grants control: \(ControlConsent.helpLine) Turning it off needs nothing.",
                       examples: ["voice-hub --yes network lan on", "voice-hub network lan off"]),
        CLICommandSpec(["network", "tailscale"], "on|off", min: 1,
                       summary: "Allow devices on your Tailscale network (needs an API key to open).",
                       details: "Turning it on grants control: \(ControlConsent.helpLine) Turning it off needs nothing.",
                       examples: ["voice-hub --yes network tailscale on", "voice-hub network tailscale off"]),
        CLICommandSpec(["network", "port"], "<n>", min: 1, summary: "Set the API port (1024 to 65535).",
                       examples: ["voice-hub network port 8788"]),
        CLICommandSpec(["network", "require-key"], "on|off", min: 1,
                       summary: "Require a key from \(CLIPlatform.thisMachine) too (off by default).",
                       details: "This stops other user accounts and casual scripts; it is not a wall against software running as you, which can use this command.\nTurning it off grants control (programs on \(CLIPlatform.thisMachine) need no key again): \(ControlConsent.helpLine) Turning it on needs nothing.",
                       examples: ["voice-hub network require-key on", "voice-hub --yes network require-key off"]),
        CLICommandSpec(["network", "access-log"], options: [("--limit", "N", "How many entries (default 50).")],
                       summary: "Show recent API requests: client, route, status and key name (never the key).",
                       examples: ["voice-hub network access-log --limit 20"]),
        CLICommandSpec(["keys", "list"], summary: "List API keys: name, scopes, expiry, last use. Secrets are never shown.",
                       examples: ["voice-hub keys list"]),
        CLICommandSpec(["keys", "create"], "<name>", min: 1,
                       options: [("--scope", "stt,tts", "What the key may do (default stt,tts)."),
                                 ("--expires", "YYYY-MM-DD|Nd|never", "End of that day (local time), N days from now, or never (default never)."),
                                 ("--to-file", "FILE", "Write the secret to FILE instead of printing it. FILE must not exist yet; it is made readable by you only (mode 600).")],
                       summary: "Create a named key for another device. The secret is handed out once.",
                       details: """
                       \(ControlConsent.helpLine)
                       The secret goes to stdout and the notes to stderr, so SECRET=$(voice-hub --yes keys create name) keeps only the secret. With --to-file it goes only into that file, so it never shows in a terminal or a chat; send it on with, for example: ssh other-device 'cat > ~/.voicehub-key' < FILE. Voice Hub keeps a fingerprint and cannot show it again.
                       """,
                       examples: ["voice-hub --yes keys create desk-pi --scope stt --to-file desk-pi.key",
                                  "voice-hub --yes keys create phone --expires 30d",
                                  "voice-hub --yes --json keys create laptop --scope stt,tts --expires 2027-01-31"]),
        CLICommandSpec(["keys", "revoke"], "<name|id>", min: 1, summary: "Revoke a key; devices using it lose access (needs --yes).",
                       examples: ["voice-hub --yes keys revoke desk-pi"]),
        CLICommandSpec(["keys", "rename"], "<name|id> <new>", min: 2, summary: "Rename a key.",
                       examples: ["voice-hub keys rename desk-pi kitchen-pi"]),
        CLICommandSpec(["pair"], "<client-name>", min: 0, max: 1,
                       options: [("--to-file", "FILE", "Write the code (line 1) and the link (line 2) to FILE instead of the terminal. FILE must not exist yet; it is made readable by you only (mode 600)."),
                                 ("--cancel", nil, "End the code that is waiting (no name), like Settings' Cancel. Needs no --yes.")],
                       summary: "Let another device use this machine as its speech server: hands out a one-time code.",
                       details: """
                       \(ControlConsent.helpLine)
                       Prints a one-time code and a voicehub://pair link that work once, for 5 minutes. On the client, open the link, or add this server in Voice Hub's Settings → Models and type the code: the client then gets its own key (stt and tts, never expires) straight into its Keychain, so no key is shown or copied. The code goes to stdout and the link and steps to stderr; with --to-file both go only into that file. While the code waits, the Local network and Tailscale switches that are on let new devices reach /health and /pair even before any key exists; five wrong codes end it. A name that is already paired is paired again: its old key stops working when the new code is used (the notes say so). Revoke a device any time with voice-hub --yes keys revoke <client-name>. For scripts, voice-hub --yes keys create still hands out a key.
                       """,
                       examples: ["voice-hub --yes pair studio-mac", "CODE=$(voice-hub --yes pair laptop)",
                                  "voice-hub --yes pair laptop --to-file laptop.pairing", "voice-hub pair --cancel",
                                  "voice-hub --yes --json pair laptop"]),
        CLICommandSpec(["servers", "list"], summary: "List this Mac's speech servers in order (first one asked first), with their addresses and whether this Mac has a key for each. Keys are never shown.",
                       details: "Each server can be named by its id, its name (any case) or its number in this list. speech_engine says whether speech runs on the servers or on this Mac (voice-hub settings set speech.engine servers|this_mac).",
                       examples: ["voice-hub servers list", "voice-hub --json servers list"]),
        CLICommandSpec(["servers", "found"], options: [("--seconds", "N", "How long to look (1 to 30, default 3).")],
                       summary: "Look for Voice Hub speech servers on this network (Bonjour), like the Add form's Found on this network.",
                       details: "Being found grants nothing: a pairing code still goes only to the server whose /health id is the one found. The first time, macOS may ask a person to allow Local Network access for Voice Hub (exit 7 until then).",
                       examples: ["voice-hub servers found", "voice-hub --json servers found --seconds 5"]),
        CLICommandSpec(["servers", "add"], "<host[:port]>", min: 0, max: 1,
                       options: [("--code", "CODE|-", "The one-time code voice-hub --yes pair <name> shows on the server; - reads it from stdin."),
                                 ("--code-file", "FILE", "Read the code from FILE (first line)."),
                                 ("--link", "URL|-", "A voicehub://pair link instead of an address and code (it says where the server is); - reads it from stdin."),
                                 ("--link-file", "FILE", "Read the link from FILE, for example the one voice-hub --yes pair --to-file wrote."),
                                 ("--key-file", "FILE|-", "For an older server without pairing codes: a key made there with voice-hub --yes keys create, from FILE or stdin (-). Never on the command line."),
                                 ("--server-id", "ID", "With a code: the server_id that servers found showed for this address. The code then goes only to the server whose /health id is this one; if another server answers there now, nothing is sent."),
                                 ("--name", "NAME", "The name on this Mac (default: the server's own).")],
                       summary: "Add a speech server with a pairing code, a pairing link or a key, then check it (Settings → Models → Add…).",
                       details: """
                       \(ControlConsent.helpLine)
                       On the server run voice-hub --yes pair <this-mac-name> first. The code goes only to the server at that address (with a link: only to the server the link names); the key that comes back goes straight into this Mac's Keychain and is never shown. Nothing is saved until the server proved itself. Like Connect, adding a server makes speech run on the speech servers. Give the code, link or key with - (stdin) or a file so it never has to be typed into a chat.
                       To add a server that servers found listed, use the command it prints: it carries --server-id, so the code can only go to that server. A typed address without --server-id sends the code to whoever answers there, as typing the address in Settings does.
                       A server that is already in the list is not sent the code (exit 1, outcome already_added): use servers pair-again. A wrong or expired code exits 4 and changes nothing.
                       """,
                       examples: ["voice-hub --yes servers add 100.64.0.7 --code -", "voice-hub --yes servers add 192.0.2.10:8788 --code K7QM-2XFD --name Studio",
                                  "voice-hub --yes servers add --link-file laptop.pairing", "voice-hub --yes servers add 100.64.0.7 --key-file studio.key"]),
        CLICommandSpec(["servers", "pair-again"], "<server>", min: 1,
                       options: [("--code", "CODE|-", "A new one-time code from voice-hub --yes pair <name> on that server; - reads it from stdin."),
                                 ("--code-file", "FILE", "Read the code from FILE (first line)."),
                                 ("--key-file", "FILE|-", "Instead of a code: a key made there with voice-hub --yes keys create, from FILE or stdin (-).")],
                       summary: "Give this Mac a new key for a server it already has (Pair again…, or Edit → Key).",
                       details: """
                       \(ControlConsent.helpLine)
                       The code goes only to that server's own addresses (and, once it is bound, only to an address that answers with its id). The new key replaces this Mac's key for it in the Keychain; its name, addresses and place in the list stay. On the server, run voice-hub --yes pair with the key name servers list shows (key_name), so the old key is replaced there too.
                       """,
                       examples: ["voice-hub --yes servers pair-again Studio --code -", "voice-hub --yes servers pair-again 2 --key-file studio.key"]),
        CLICommandSpec(["servers", "rename"], "<server> <name>", min: 2,
                       summary: "Rename a server on this Mac (\"\" goes back to the server's own name).",
                       details: "Names are only for you: two servers may share one (the result says so).",
                       examples: ["voice-hub servers rename 1 Studio", "voice-hub servers rename Studio \"\""]),
        CLICommandSpec(["servers", "move"], "<server> up|down", min: 2,
                       summary: "Move a server one place up (asked sooner) or down, like ↑ and ↓.",
                       examples: ["voice-hub servers move Studio up"]),
        CLICommandSpec(["servers", "address"], "add|remove <server> <ip>", min: 3,
                       summary: "Add an address to a server, or remove a typed one (the server's detail).",
                       details: "add: the address must answer as that server and accept this Mac's key before it is saved, so its key never goes to another device. Only a bound server (one that reports its id) can get another address. remove: only an address you typed, never the last one; addresses from the server are replaced when it reports new ones.",
                       examples: ["voice-hub servers address add Studio 100.64.0.9", "voice-hub servers address remove Studio 192.0.2.10"]),
        CLICommandSpec(["servers", "remove"], "<server>", min: 1,
                       summary: "Remove a server and delete this Mac's key for it from the Keychain.",
                       details: """
                       \(ControlConsent.helpLine)
                       The server is removed first. If the Keychain then refuses to delete the key (or still keeps an earlier copy that a key change could not delete), the key stays in the Keychain for now (nothing uses it) and Voice Hub removes it on the next change; the result says key_deleted: false. The key still works on the server until it is revoked there: voice-hub --yes keys revoke <key name> (the result's key_name; null when this Mac doesn't know it: find the key with voice-hub keys list on the server).
                       """,
                       examples: ["voice-hub --yes servers remove Studio"]),
        CLICommandSpec(["servers", "remove-key"], "<server>", min: 1,
                       summary: "Delete this Mac's key for a server (Edit → Remove key); the server stays in the list (needs --yes).",
                       details: "If the Keychain still keeps an earlier copy of the key (a key change it refused to clean up), the result says key_deleted: false and Voice Hub removes that copy on the next change.",
                       examples: ["voice-hub --yes servers remove-key Studio"]),
        CLICommandSpec(["servers", "reset"],
                       summary: "Replace a saved server list this version can't read with an empty one (Reset list; needs --yes).",
                       details: "Only works while servers list says list_unreadable: true. Until then that list is kept exactly as it is and speech runs on this Mac.",
                       examples: ["voice-hub --yes servers reset"]),
        CLICommandSpec(["servers", "check"], "<server>", min: 1,
                       summary: "Ask a server whether it works now (Check), and show its light.",
                       details: "light.state is ready, offline, bad_key or not_set_up, with the reason (cause or problem) and what each engine can do. The command exits 0 whatever the light says; read the state.",
                       examples: ["voice-hub servers check Studio", "voice-hub --json servers check 1"]),
        CLICommandSpec(["cli", "status"], summary: "Show where the voice-hub command is linked and whether ~/.local/bin is on your PATH.",
                       details: "On a Mac, Voice Hub links its bundled command as ~/.local/bin/voice-hub by itself when it starts, unless that name is taken by another program's file (left alone) or you removed the link (remembered). On Linux the command is installed with the server (linux/install.sh) and there is nothing to link.",
                       examples: ["voice-hub cli status", "voice-hub --json cli status"]),
        CLICommandSpec(["cli", "install"], summary: "Link ~/.local/bin/voice-hub to this copy of Voice Hub, like Settings → Agents → Install.",
                       details: "Replaces a link to another copy of Voice Hub, never another program's file (exit 1, nothing changed). Exit 9 when this voice-hub is not the one inside Voice Hub.app.",
                       examples: ["/Applications/Voice\\ Hub.app/Contents/MacOS/voice-hub cli install"]),
        CLICommandSpec(["cli", "remove"], summary: "Remove the ~/.local/bin/voice-hub link and keep it removed at the next launches.",
                       details: "Removes only Voice Hub's own link, never another program's file. Put it back with voice-hub cli install (use the full path inside Voice Hub.app).",
                       examples: ["voice-hub cli remove"]),
        CLICommandSpec(["storage"], summary: "Show how much disk space Voice Hub's own files use, excluding models.",
                       details: "The number Settings shows under Storage: transcript history and app support, without the speech models (see voice-hub models list for those). It only reads; nothing is deleted.",
                       examples: ["voice-hub storage", "voice-hub --json storage"]),
        CLICommandSpec(["update", "check"], options: [("--open", nil, "When an update is available, open its download page in your browser (Settings' Open Download Page).")],
                       summary: "Ask GitHub whether a newer Voice Hub release is published.",
                       details: """
                       Like Settings → Updates → Check for Updates. It checks GitHub for updates only when you run it (or click the button), and it never downloads or installs anything: an available update is a link to its release page.
                       A local build (built from source) is updated from source, not from GitHub releases, so it answers local_build without contacting GitHub. If GitHub can't be reached, the command exits 1.
                       """,
                       examples: ["voice-hub update check", "voice-hub --json update check"]),
        CLICommandSpec(["app", "launch"], summary: "Start Voice Hub in the background and wait until it answers (up to 20 seconds).",
                       details: "The app is the one in VOICEHUB_APP_PATH, else the app this command belongs to. VOICEHUB_* settings in your environment are passed to the app. With VOICEHUB_APP_PATH, every command also talks to that app's control channel (unless VOICEHUB_CONTROL_SOCKET or VOICEHUB_APP_SUPPORT_DIR says otherwise).",
                       examples: ["voice-hub app launch"]),
        CLICommandSpec(["app", "open"], summary: "Show the full Dashboard window, starting the app if needed; presence preferences are unchanged.",
                       examples: ["voice-hub app open", "voice-hub --json app open"]),
        CLICommandSpec(["app", "quit"], summary: "Quit Voice Hub.", examples: ["voice-hub app quit"]),
        CLICommandSpec(["app", "relaunch"], summary: "Quit Voice Hub and start it again, like Settings' Relaunch (for example after a language change).",
                       examples: ["voice-hub app relaunch"]),
        CLICommandSpec(["app", "info"], summary: "Show the running app's version, build, bundle id and process id.",
                       examples: ["voice-hub app info"]),
        CLICommandSpec(["doctor"], options: [("--deep", nil, "Also synthesize a short phrase and transcribe it through the HTTP API.")],
                       summary: "Check permissions, models, the network listener and the \(CLIPlatform.sameMachine) HTTP API.",
                       details: """
                       Lists each problem with its severity and the exact next step. "action" means a person must change something in macOS (a blocked microphone in System Settings); "warning" means something does not work but a voice-hub command or a setting fixes it; "info" is worth knowing. Failed \(CLIPlatform.sameMachine) HTTP checks are warnings.
                       Exit 0: nothing needs a person (warnings and notes may still be listed); 7: at least one "action" problem; 3: Voice Hub is not running.
                       """,
                       examples: ["voice-hub doctor", "voice-hub --json doctor --deep"]),
        CLICommandSpec(["help"], "[command]", min: 0, max: 2, summary: "Show help for a command.",
                       examples: ["voice-hub help models", "voice-hub help keys create"]),
    ]

    /// What each argument means, for every command that takes one.
    static let argumentHelp: [String: [(name: String, text: String)]] = {
        let model = [("<id>", "Model id: large-v3 or large-v3-turbo (see voice-hub models list).")]
        let job = [("<id>", "Job id from voice-hub jobs list.")]
        let onOff = [("on|off", "on or off (true/false and yes/no also work).")]
        let server = [("<server>", "The server's id, its name (any case) or its number in voice-hub servers list.")]
        return [
            "transcribe": [("<file>", "The audio file to transcribe (leave it out with --job).")],
            "speak": [("\"<text>\"", "The text to read. Quote it; unquoted words are joined with spaces.")],
            "history show": [("<N>", "Entry number from voice-hub history list (1 is the newest), or the entry's id.")],
            "history copy": [("<N>", "Entry number (1 is the newest). Leave it out to copy the newest.")],
            "jobs retry": job, "jobs discard": job, "jobs insert": job,
            "models download": model, "models verify": model, "models repair": model, "models remove": model,
            "models enable": [("<engine>", "whisper, kokoro or piper.")],
            "models disable": [("<engine>", "whisper, kokoro or piper.")],
            "settings get": [("<key>", "A setting key, for example tts.voice (see voice-hub settings list).")],
            "settings set": [("<key>", "A setting key (see voice-hub settings list)."),
                             ("<value>", "The new value as you would type it: on/off, a number, a name or a shortcut.")],
            "network api": onOff, "network lan": onOff, "network tailscale": onOff, "network require-key": onOff,
            "network port": [("<n>", "A port number from 1024 to 65535.")],
            "keys create": [("<name>", "1 to 64 letters, digits, dots, dashes or underscores, not used by another key.")],
            "keys revoke": [("<name|id>", "The key's name or id (see voice-hub keys list).")],
            "keys rename": [("<name|id>", "The key's name or id."), ("<new>", "The new name.")],
            "pair": [("<client-name>", "The device that will use this server, 1 to 64 letters, digits, dots, dashes or underscores; it names the key. Leave it out with --cancel.")],
            "servers add": [("<host[:port]>", "The server's numeric IP address, like 100.64.0.7, 192.0.2.10:18788 or [2001:db8::7]:8788 (port 8788 when left out). Leave it out with --link.")],
            "servers pair-again": server, "servers remove": server, "servers remove-key": server, "servers check": server,
            "servers rename": server + [("<name>", "The new name, at most 64 characters; \"\" for the server's own name.")],
            "servers move": server + [("up|down", "up: asked sooner; down: asked later.")],
            "servers address": [("add|remove", "Add an address, or remove a typed one.")] + server
                + [("<ip>", "A numeric IP address, like 100.64.0.9.")],
            "help": [("[command]", "A command or a command and subcommand, for example: models download.")],
        ]
    }()

    static func command(_ path: [String]) -> CLICommandSpec? { commands.first { $0.path == path } }
    static func group(_ name: String) -> CLIGroupSpec? { groups.first { $0.name == name } }

    static let exitCodes = """
    Exit codes:
      0  OK
      1  The request failed
      2  Usage error or invalid value
      3  Voice Hub is not running (or its API is not reachable)
      4  API key missing, wrong, expired or revoked, or not allowed
      5  Not found (setting, key, job, model, entry or voice)
      6  Needs --yes (a destructive command, or one that shares a secret / grants control:
         check with the user first)
      7  A person must change something in macOS first (for example allow the microphone)
      8  Busy (download running, model in use, recording in progress, too many requests); try again
      9  Unavailable (engine off, model not installed, not in this build)
    """

    static let topLevel = """
    voice-hub: control Voice Hub from the command line, on \(CLIPlatform.thisMachine) or from another device.

    Usage: voice-hub [global options] <command> [arguments] [options]

    Use:
      status                     Show the app, engines, dictation and network state
      voices [--engine E]        List voices (kokoro or piper)
      languages                  List dictation languages and speech voices by language
      transcribe <file>          Transcribe an audio file
      speak "<text>"             Read text aloud in the app, or save it with --out file.wav
      playback pause|stop        Pause, resume or stop read-aloud

    Dictation:
      dictation start|stop|toggle|cancel|insert-last
      history list|show|copy|copy-last|clear
      jobs list|retry|discard|insert

    Setup:
      models list|download|verify|repair|cancel|remove|enable|disable
      settings list|get|set
      audio devices
      network status|api|lan|tailscale|port|require-key|access-log
      keys list|create|revoke|rename
      pair <client-name> | pair --cancel
      servers list|found|add|pair-again|rename|move|address|remove|remove-key|reset|check
      cli status|install|remove
      storage
      update check
      app launch|open|quit|relaunch|info
      doctor [--deep]
      help [command]

    Needs --yes (\(ControlConsent.checkFirst.dropLast())):
      keys create, pair, network api|lan|tailscale on, network require-key off
      (and the same switches through settings set), servers add|pair-again|remove.
      Without --yes they exit 6. Use --to-file so a secret goes into a private file,
      and --code -, --link-file or --key-file so one is read from stdin or a file,
      never typed into a terminal or a chat.
      An API key you give the command (--api-key, --token, --api-key-file) needs --yes too, and
      so does sending one from VOICEHUB_API_KEY / VOICEHUB_TOKEN to an HTTP API. Without --yes
      they exit 6 before the key is read or any request is made.

    Global options:
      --json             One JSON object on stdout: {"ok":true,...} or {"ok":false,"error":{...}}
      --yes, -y          Confirm a destructive command, one that shares a secret or grants
                         control, or one that uses an API key. Only after the user said yes.
      --launch           Start Voice Hub first when it is not running
      --host HOST        Use Voice Hub on another device (status, voices, transcribe, speak
                         only). A loopback address (127.0.0.1, localhost) means \(CLIPlatform.thisMachine).
      --port PORT        HTTP API port, used only for HTTP: with --host, or when \(CLIPlatform.thisMachine)'s
                         control channel is not reachable (default 8788, 18788 for a test
                         copy, or VOICEHUB_SERVER_PORT). It never picks which app on
                         \(CLIPlatform.thisMachine) gets a command: that is always the control channel.
      --api-key KEY      API key for another device (or VOICEHUB_API_KEY; --token and
                         VOICEHUB_TOKEN still work). The key is never printed. Needs --yes.
      --api-key-file F   Read that key from file F (first line), or from stdin with -,
                         so it never appears on a command line. Needs --yes, checked
                         before F or stdin is read.
      --help, -h         Help for any command
      --version          Show the version

    On \(CLIPlatform.thisMachine) every command goes through Voice Hub's private control channel and needs no key.
    If Voice Hub is not running, status, voices, transcribe and speak try the HTTP API on
    127.0.0.1; other commands exit 3 (start the app with: voice-hub app launch, or add --launch).

    Environment: VOICEHUB_API_KEY, VOICEHUB_SERVER_PORT, VOICEHUB_CONTROL_SOCKET,
    VOICEHUB_APP_SUPPORT_DIR, VOICEHUB_APP_PATH.

    \(exitCodes)

    Run "voice-hub help <command>" for the details of a command.
    """

    /// Help text for a command path (validated by the parser).
    static func help(_ path: [String]) -> String {
        if path.isEmpty { return topLevel }
        if path.count == 1, let group = group(path[0]) {
            let entries = group.subcommands.compactMap { command([group.name, $0]) }
            let width = (entries.map { $0.usage.count }.max() ?? 0) + 2
            var lines = ["voice-hub \(group.name): \(group.summary)", "", "Commands:"]
            for entry in entries {
                lines.append("  " + entry.usage.padding(toLength: width, withPad: " ", startingAt: 0) + entry.summary)
            }
            lines += ["", "Examples:"] + entries.flatMap { $0.examples.prefix(1) }.map { "  " + $0 }
            lines += ["", "Run \"voice-hub \(group.name) <command> --help\" for details. Global options: voice-hub --help."]
            return lines.joined(separator: "\n")
        }
        guard let spec = command(path) else { return topLevel }
        var lines = ["Usage: \(spec.usage)", "", spec.summary]
        if let details = spec.details { lines += ["", details] }
        if let arguments = argumentHelp[spec.name], !arguments.isEmpty {
            lines += ["", "Arguments:"]
            let width = (arguments.map(\.name.count).max() ?? 0) + 2
            for argument in arguments {
                lines.append("  " + argument.name.padding(toLength: width, withPad: " ", startingAt: 0) + argument.text)
            }
        }
        if !spec.options.isEmpty {
            lines += ["", "Options:"]
            let labels = spec.options.map { option in option.value.map { "\(option.flag) \($0)" } ?? option.flag }
            let width = (labels.map(\.count).max() ?? 0) + 2
            for (label, option) in zip(labels, spec.options) {
                lines.append("  " + label.padding(toLength: width, withPad: " ", startingAt: 0) + option.text)
            }
        }
        lines += ["", "Examples:"] + spec.examples.map { "  " + $0 }
        lines += ["", "Global options (--json, --yes, --launch, --host, --port, --api-key, --api-key-file) and exit codes: voice-hub --help."]
        return lines.joined(separator: "\n")
    }
}
