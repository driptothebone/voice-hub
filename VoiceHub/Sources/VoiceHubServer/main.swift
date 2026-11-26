// voice-hub-server: Voice Hub's headless speech server for Linux. Built only
// on Linux (see Package.swift); the macOS app serves the same API itself.
import VoiceCore

HeadlessServer.run(arguments: CommandLine.arguments)
