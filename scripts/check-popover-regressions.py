#!/usr/bin/env python3
"""Inert source-linked presented fixture; no installed app, mic or clipboard.
Run via storage_guard --reserve-gib 1 --run python3 this-script --output SCRATCH.
Only compiled copies receive coordinate markers; source hashes and exact edits
are retained. Markers are noninteractive backgrounds on real production labels.
"""
import argparse
import hashlib
import json
import os
import pathlib
import shutil
import subprocess

p = argparse.ArgumentParser()
p.add_argument('--output', type=pathlib.Path, required=True)
p.add_argument('--event-delivery', choices=['internal', 'process'], default='internal',
               help='internal AppKit fixture events; process delivery requires existing macOS permission and never prompts')
p.add_argument('--foreground', action='store_true', help='Owner-authorized foreground fixture only; restore prior application afterward')
p.add_argument('--host', choices=['window', 'popover'], default='popover', help='Real NSPopover (default) or baseline synthetic window')
p.add_argument('--recent-only', action='store_true', help='Bounded nonactivated Retro first-click regression, no native menu driver')
p.add_argument('--direct-recent-actions', action='store_true', help='Render isolation only: invoke the production Recent toggle without mouse delivery')
a = p.parse_args()
if a.direct_recent_actions and (not a.recent_only or a.foreground or a.event_delivery != 'internal'):
    p.error('--direct-recent-actions requires --recent-only without foreground or process events')
r = pathlib.Path(__file__).resolve().parents[1]
o = a.output.resolve()
o.mkdir(parents=True, exist_ok=True)
env = dict(os.environ, CLANG_MODULE_CACHE_PATH=str(o/'cache'), SWIFT_MODULECACHE_PATH=str(o/'cache'), TMPDIR=str(o))
def run(cmd):
    subprocess.run([str(x) for x in cmd], check=True, env=env, timeout=150)
def digest(paths):
    return {str(s.relative_to(r)): hashlib.sha256(s.read_bytes()).hexdigest() for s in paths}
theme = sorted((r/'VoiceHub/Sources/TicToolsTheme').glob('*.swift'))
core = [r/('VoiceHub/Sources/VoiceCore/'+n+'.swift') for n in ['VoicePopover', 'STTSection', 'TTSSection', 'RecentTranscriptsPanel', 'VoiceHubTheme', 'DashboardLayout']]
fixture = r/'scripts/fixtures/PopoverRegression.swift'
# Reuse the unchanged theme artifact; never alter production theme sources.
theme_hash = digest(theme)
cache_stamp = o/'theme-source-hashes.json'
if not cache_stamp.exists() or json.loads(cache_stamp.read_text()) != theme_hash:
    run(['swiftc', '-emit-library', '-emit-module', '-module-name', 'TicToolsTheme', *theme, '-o', o/'libTicToolsTheme.dylib', '-emit-module-path', o/'TicToolsTheme.swiftmodule'])
    cache_stamp.write_text(json.dumps(theme_hash))
instrumented = o/'instrumented'
instrumented.mkdir(exist_ok=True)
edits = {
 # Do not read recentOpen here: even a debug print registers a SwiftUI
 # dependency and can conceal the cold-start bug under investigation.
 'VoicePopover': [],
 'STTSection': [
  ('.pillButtonProminent(tint:', '.probeTarget("primary", enabled: showsQueue)\n                .pillButtonProminent(tint:'),
  ('.help("Copy last transcription to clipboard")', '.help("Copy last transcription to clipboard")\n                .probeTarget("copy", enabled: showsQueue)'),
  ('.menuStyle(.button)', '.probeTarget("recent-native", enabled: showsQueue && !theme.isRetro)\n                    .menuStyle(.button)'),
  ('Button { recentOpen.toggle() }', 'Button { Markers.recentActions += 1; recentOpen.toggle() }'),
  ('Image(systemName: recentOpen ? "chevron.up" : "chevron.down")', 'Image(systemName: Markers.chevron(recentOpen, visible: showsQueue))'),
  ('.buttonStyle(.voiceControl)\n                        .onKeyPress', '.buttonStyle(.voiceControl)\n                        .onAppear { if showsQueue { Markers.recentToggle = { Markers.recentActions += 1; recentOpen.toggle() } } }\n                        .onKeyPress'),
  ('.onKeyPress(.downArrow)',  '.probeTarget("recent-retro", enabled: showsQueue)\n                        .onKeyPress(.downArrow)'),
  ('Button("Insert") { appState.insertNow(job.id) }', 'Button("Insert") { appState.insertNow(job.id) }\n                    .probeTarget("insert")'),
  ('Button("Retry") { appState.retryJob(job.id) }', 'Button("Retry") { appState.retryJob(job.id) }\n                    .probeTarget("retry")'),
 ],
 'RecentTranscriptsPanel': [('.onTapGesture { choose(entry) }', '.onTapGesture { choose(entry) }\n                            .probeTarget("recent-row")')],
}
compiled = []
for s in core:
    text = s.read_text()
    for old, new in edits.get(s.stem, []):
        assert text.count(old) == 1, (s, old)
        text = text.replace(old, new)
    target = instrumented/s.name
    target.write_text(text)
    compiled.append(target)
app = o/'PopoverRegression.app/Contents'
(app/'MacOS').mkdir(parents=True, exist_ok=True)
run(['swiftc', '-parse-as-library', '-I', o, '-L', o, '-lTicToolsTheme', '-Xlinker', '-rpath', '-Xlinker', o, *compiled, fixture, '-o', app/'MacOS/PopoverRegression'])
for lang in ['en', 'fr']:
    src = r/('VoiceHub/Localizations/'+lang+'.lproj')
    if src.exists():
        shutil.copytree(src, app/'Resources'/src.name, dirs_exist_ok=True)
(o/'manifest.json').write_text(json.dumps({'sources': digest(theme+core+[fixture]), 'instrumentation': edits, 'foreground_requested': a.foreground, 'host': a.host, 'recent_only': a.recent_only, 'direct_recent_actions': a.direct_recent_actions, 'routing': ('direct binding toggle, no mouse delivery' if a.direct_recent_actions else a.event_delivery) + ': own fixture PID/windows only; real NSApp.run; no clipboard or real app state; neither direct actions nor internal NSEvents are physical pointer or installed-app evidence'}, indent=2))
completed = []
(o/'summary.json').write_text(json.dumps({'status': 'running', 'completed_languages': completed}))
try:
    for lang in ['en', 'fr']:
        run([app/'MacOS/PopoverRegression', o, lang, r/'VoiceHub/Sources/TicToolsTheme/Resources/PressStart2P-Regular.ttf', '-AppleLanguages', '('+lang+')', '--host-'+a.host] + (['--process-events'] if a.event_delivery == 'process' else []) + (['--foreground'] if a.foreground else []) + (['--recent-only'] if a.recent_only else []) + (['--direct-recent-actions'] if a.direct_recent_actions else []))
        completed.append(lang)
except (subprocess.SubprocessError, OSError) as error:
    # Old per-language files are not current-run evidence after a timeout.
    (o/'summary.json').write_text(json.dumps({'status': 'blocked', 'error': str(error), 'completed_languages': completed, 'do_not_aggregate_stale_language_files': True}, indent=2))
    raise
checks = [c for lang in ['en', 'fr'] for c in json.loads((o/('results-'+lang+'.json')).read_text())['checks']]
summary = {'status': 'complete', 'passed': sum(c['pass'] for c in checks), 'total': len(checks), 'failures': [c for c in checks if not c['pass']]}
(o/'summary.json').write_text(json.dumps(summary, indent=2))
print(json.dumps(summary))
raise SystemExit(any(not c['pass'] for c in checks))
