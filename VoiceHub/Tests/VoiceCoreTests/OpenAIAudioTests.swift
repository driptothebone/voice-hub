import Foundation
import XCTest
@testable import VoiceCore

final class OpenAIAudioTests: XCTestCase {
    func testMultipartPreservesBinaryAudioAndRejectsBrokenFraming() {
        let binary = Data([0, 255, 13, 10, 12, 0])
        var body = Data("--boundary\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\nwhisper-1\r\n--boundary\r\nContent-Disposition: form-data; name=\"file\"; filename=\"clip.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8)
        body.append(binary)
        body.append(Data("\r\n--boundary--\r\n".utf8))
        let fields = OpenAIAudio.multipart(body, contentType: "multipart/form-data; boundary=boundary")
        XCTAssertEqual(fields?["file"], binary)
        XCTAssertEqual(OpenAIAudio.string(fields ?? [:], "model"), "whisper-1")
        XCTAssertNil(OpenAIAudio.multipart(body.dropLast(4), contentType: "multipart/form-data; boundary=boundary"))
        XCTAssertNil(OpenAIAudio.multipart(body, contentType: "application/json"))
    }

    func testOpenAIMappingAuthLimitsAndErrors() throws {
        for alias in OpenAIAudio.aliases {
            XCTAssertEqual(OpenAIAudio.voice(alias), KokoroVoiceCatalog.defaultName)
            XCTAssertEqual(OpenAIAudio.voice(alias, defaultVoice: "Emma"), "Emma")
        }
        XCTAssertEqual(OpenAIAudio.voice("af_heart"), "af_heart")
        let voices = OpenAIAudio.voices(kokoro: KokoroVoiceCatalog.available,
                                       piper: ["en_US-ljspeech-high"])
        XCTAssertTrue(voices.contains { $0["id"] == "piper:en_US-ljspeech-high" && $0["name"] == "en_US-ljspeech-high (Piper)" })
        XCTAssertEqual(voices.filter { $0["id"]?.hasPrefix("piper:") == true }.count, 1)
        XCTAssertEqual(Set(voices.compactMap { $0["id"] }).count, voices.count)
        XCTAssertEqual(Services.audioEncodingSpec(for: "mp3")?.codec, "libmp3lame")
        XCTAssertEqual(Services.audioEncodingSpec(for: "mp3")?.container, "mp3")
        XCTAssertNil(Services.audioEncodingSpec(for: "unknown"))
        XCTAssertEqual(VoiceModelsServer.maximumBodyBytes(for: "/v1/audio/voices"), 0)
        XCTAssertEqual(VoiceModelsServer.maximumBodyBytes(for: "/v1/audio/models"), 0)
        let salt = Data(repeating: 1, count: 16)
        let key = APIKey(id: "00000001", name: "webui", scopes: [.stt, .tts], createdAt: Date(),
                         expiresAt: nil, revokedAt: nil, salt: salt,
                         hash: APIKeySecret.digest(of: "key", salt: salt), legacy: true)
        func preflight(_ path: String, _ headers: [String: String]) -> VoiceModelsServer.Response? {
            APIAuthorizer.response(for: APIAuthorizer.decide(
                path: path, presentedToken: APIAuthorizer.presentedToken(headers: headers),
                peer: .lan, requireLocalKey: false, keys: [key], now: Date()), path: path)
        }
        XCTAssertNil(preflight("/v1/audio/voices", ["authorization": "Bearer key"]))
        XCTAssertEqual(preflight("/v1/audio/models", [:])?.status, 401)
        XCTAssertEqual(VoiceModelsServer.maximumBodyBytes(for: "/v1/audio/speech"), 1 << 20)
        XCTAssertEqual(VoiceModelsServer.maximumBodyBytes(for: "/v1/audio/transcriptions"), 512 << 20)
        XCTAssertEqual(VoiceModelsServer.maximumBodyBytes(for: "/v1/models"), 0)
        XCTAssertNil(preflight("/v1/models", ["authorization": "Bearer key"]))
        let denied = try XCTUnwrap(preflight("/v1/models", [:]))
        XCTAssertEqual(denied.status, 401)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: denied.body) as? [String: [String: String]])
        XCTAssertEqual(payload["error"]?["type"], "invalid_request_error")
        XCTAssertEqual(payload["error"]?["code"], "missing_key")
        XCTAssertEqual(OpenAIAudio.error("off", status: 503).status, 503)
    }

    /// Integrator decision D4: a Voice Hub Whisper model name is never
    /// swapped for another model; OpenAI's names use the Settings model.
    func testTranscriptionModelIsStrictForVoiceHubNames() {
        func model(_ requested: String, installed: Set<String> = ["large-v3"],
                   configured: String = "large-v3") -> String {
            OpenAIAudio.whisperModel(requested: requested, installed: { installed.contains($0) },
                                     configured: configured)
        }
        // Installed: used as asked.
        XCTAssertEqual(model("large-v3", configured: "large-v3-turbo"), "large-v3")
        XCTAssertEqual(model(" large-v3 "), "large-v3")
        XCTAssertEqual(model("my-finetune", installed: ["my-finetune"]), "my-finetune")
        // A Voice Hub name that is not installed is passed on unchanged, so
        // /stt answers 400 unknown model instead of running another model.
        XCTAssertEqual(model("large-v3-turbo"), "large-v3-turbo")
        XCTAssertEqual(model("large-v3", installed: ["large-v3-turbo"], configured: "large-v3-turbo"), "large-v3")
        for name in ["medium", "small.en", "large-v2", "base-q5_1", "large-v3-turbo-q8_0"] {
            XCTAssertEqual(model(name), name, name)
            XCTAssertTrue(OpenAIAudio.isWhisperModelName(name), name)
        }
        // ggml names are lower case: a differently cased name is that model
        // (so /stt applies its pinned-size check), installed or not.
        XCTAssertTrue(OpenAIAudio.isWhisperModelName("Large-V3"))
        XCTAssertEqual(model("Large-V3", installed: ["Large-V3", "large-v3"], configured: "large-v3-turbo"), "large-v3")
        XCTAssertEqual(model("LARGE-V3-TURBO"), "large-v3-turbo")
        // A pinned download's manifest id names the same model, never the
        // configured one: asking for turbo by that id never gets large-v3.
        XCTAssertEqual(model("whisper-large-v3-turbo"), "large-v3-turbo")
        XCTAssertEqual(model("Whisper-Large-V3", installed: ["large-v3-turbo"], configured: "large-v3-turbo"), "large-v3")
        XCTAssertEqual(model("kokoro-model", configured: "large-v3-turbo"), "large-v3-turbo",
                       "a non-Whisper manifest id is not a Whisper model")
        // OpenAI's own names use the model chosen in Settings.
        for name in ["whisper-1", "gpt-4o-transcribe", "gpt-4o-mini-transcribe", "tts-1", "large-v4", "medium-plus"] {
            XCTAssertEqual(model(name, configured: "large-v3-turbo"), "large-v3-turbo", name)
            XCTAssertFalse(OpenAIAudio.isWhisperModelName(name), name)
        }
    }

    func testUnknownModelUsesOpenAIsModelNotFoundCode() throws {
        let unknown = VoiceModelsServer.Response.json(
            ["error": "unknown model", "model": "large-v3-turbo", "available": ["large-v3"]], status: 400)
        let mapped = try XCTUnwrap(OpenAIAudio.unknownModelError(unknown))
        XCTAssertEqual(mapped.status, 400)
        let error = try XCTUnwrap((try JSONSerialization.jsonObject(with: mapped.body) as? [String: Any])?["error"]
                                  as? [String: String])
        XCTAssertEqual(error["code"], "model_not_found")
        XCTAssertEqual(error["type"], "invalid_request_error")
        XCTAssertEqual(error["message"], "unknown model: large-v3-turbo is not installed. Installed: large-v3.")
        let none = try XCTUnwrap(OpenAIAudio.unknownModelError(.json(
            ["error": "unknown model", "model": "large-v3", "available": [String]()], status: 400)))
        XCTAssertTrue(String(decoding: none.body, as: UTF8.self).contains("No Whisper model is installed."))
        // Anything else keeps the generic mapping.
        XCTAssertNil(OpenAIAudio.unknownModelError(.json(["error": "empty body"], status: 400)))
        XCTAssertNil(OpenAIAudio.unknownModelError(.json(["error": "whisper disabled"], status: 503)))
    }
}
