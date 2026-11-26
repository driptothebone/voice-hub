"""Prevent a new ingress or platform from running Whisper outside VoiceCore."""
import re
from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[2]
SOURCE = ROOT / 'VoiceHub/Sources'
CORE = SOURCE / 'VoiceCore'


class WhisperRouteTests(unittest.TestCase):
    def test_single_production_decoder_gateway(self):
        # All native launches must be behind runWhisperCli: its wrapper owns
        # the flags/cleanup and its Swift caller owns corroborated repeat retry.
        references = {}
        for file in sorted(SOURCE.rglob('*.swift')):
            relative = str(file.relative_to(SOURCE))
            text = '\n'.join(line.split('//', 1)[0] for line in file.read_text().splitlines())
            for token in ('runWhisperCli(', 'runWhisperCommand(', 'whisperDecoderInvocation('):
                if count := text.count(token):
                    references[token, relative] = count
            for line in text.splitlines():
                if 'Paths.whisperCli' in line:
                    # Readiness may still inspect the selected native executable,
                    # but only the guarded invocation may use it for inference.
                    self.assertRegex(line.strip(),
                                     r'^(?:guard |if !|&& )?(?:FileManager\.default|fileManager)'
                                     r'\.isExecutableFile\(atPath: Paths\.whisperCli\)[, {]*$'
                                     r'|^whisperExecutable: String = Paths\.whisperCli,$'
                                     r'|^let invocation = whisperDecoderInvocation\(wrapper: Paths\.whisperWrapper, cli: Paths\.whisperCli,$',
                                     relative)
            if relative != 'VoiceCore/EngineModels.swift':
                self.assertNotRegex(text, r'"(?:[^"\n]*/)?(?:whisper-cli|whisper-real|whisper_wrapper\.sh)"', relative)
        self.assertEqual(references, {
            ('runWhisperCli(', 'VoiceCore/SpeechEngines.swift'): 4,
            ('runWhisperCommand(', 'VoiceCore/SpeechEngines.swift'): 2,
            ('whisperDecoderInvocation(', 'VoiceCore/SpeechEngines.swift'): 2,
        })

    def test_production_ingress_and_deployment_reach_shared_gateway(self):
        api = (CORE / 'VoiceAppState+API.swift').read_text()
        self.assertIn('case ("POST", "/stt"):', api)
        self.assertIn('case ("POST", "/v1/audio/transcriptions"):', api)
        self.assertIn('Services.transcribe(audioFile: audioFile, model: model, language: language, retryBudget: retryBudget)', api)
        self.assertRegex(api, r'ServerRouting\.transcribe\(audioFile: wavPath, model: model, language: language,\s+source: \.api, retryBudget: budget\)')
        self.assertIn('self.handleServerRequest(request, respond: respond)', (CORE / 'Linux/HeadlessVoiceHub.swift').read_text())
        app = (CORE / 'VoiceAppState.swift').read_text()
        self.assertIn('self.handleServerRequest(req, respond: respond)', app)
        self.assertIn('ServerRouting.transcribeDictation(', app)
        self.assertIn('Services.transcribe(', (CORE / 'ServerDictationRouting.swift').read_text())
        self.assertIn('Services.transcribe(', (CORE / 'ServerRouting.swift').read_text())
        self.assertIn('forward(request, reply: call.reply, handle: state.handleServerRequest)', (CORE / 'ControlCommands+Core.swift').read_text())
        self.assertIn('path: "/stt", query: query', (SOURCE / 'VoiceHubCLI/CLIAPI.swift').read_text())
        self.assertIn('submitSTT(forwarded)', api)
        self.assertIn('work: work, onComplete: isAsync ? nil', api)
        engines = (CORE / 'SpeechEngines.swift').read_text()
        self.assertIsNotNone(re.search(r'let invocation = whisperDecoderInvocation\(.*?runWhisperCommand\(.*?invocation\.wrapper.*?invocation\.arguments', engines, re.S),
                             'native decoding must pass through the shared wrapper')
        self.assertRegex(engines,
                         r'return runWhisperCommand\([^)]*?retryChunks:\s*retryChunks\s*\)',
                         'production must forward its pause-chunk retry, not nil')
        self.assertRegex(engines,
                         r'return runWhisperCli\([^)]*?retryChunks:\s*\{\s*retry in\s*decodeWhisperChunks\(',
                         'eligible production calls must supply the actual chunk decoder')
        self.assertIn('whisper_wrapper.sh" "$SHARE_DIR/build/whisper_wrapper.sh"', (ROOT / 'linux/install.sh').read_text())
        self.assertIn('cmp build/whisper_wrapper.sh', (ROOT / 'VoiceHub/build.sh').read_text())
