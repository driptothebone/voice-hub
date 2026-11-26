import Foundation
import VoiceHubCLI

// The voice-hub command. All behaviour lives in VoiceHubCLI (tested there);
// this only wires the real console, system, HTTP and control socket.
exit(CLIRunner.live().run(Array(CommandLine.arguments.dropFirst())))
