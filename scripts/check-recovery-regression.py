#!/usr/bin/env python3
"""Bounded direct-source scenario check. No native engines or SwiftPM cache.
Run with storage_guard --reserve-gib 1 --run python3 scripts/check-recovery-regression.py --output SCRATCH
"""
import argparse, json, os, pathlib, subprocess
p=argparse.ArgumentParser(); p.add_argument('--output', type=pathlib.Path, required=True); a=p.parse_args()
r=pathlib.Path(__file__).resolve().parents[1]; o=a.output.resolve(); o.mkdir(parents=True, exist_ok=True)
env=dict(os.environ, TMPDIR=str(o), CLANG_MODULE_CACHE_PATH=str(o/'cache'), SWIFT_MODULECACHE_PATH=str(o/'cache'))
def run(args):
    return subprocess.run([str(x) for x in args], env=env, check=True, capture_output=True, text=True)
for module in ['VoiceHubControl', 'TicToolsTheme', 'VoiceCore']:
    sources=sorted((r/('VoiceHub/Sources/'+module)).glob('*.swift'))
    cmd=['swiftc','-DDEBUG','-emit-library','-emit-module','-module-name',module,'-I',o,'-L',o,'-Xlinker','-rpath','-Xlinker',o]
    if module=='VoiceCore': cmd+=['-lVoiceHubControl','-lTicToolsTheme']
    cmd += [*sources,'-o',o/('lib'+module+'.dylib'),'-emit-module-path',o/(module+'.swiftmodule')]
    try: result=run(cmd)
    except subprocess.CalledProcessError as e:
        (o/'build-error.log').write_text(e.stderr); print(e.stderr); raise
    (o/(module+'-build.log')).write_text(result.stderr)
run(['swiftc','-DDEBUG','-I',o,'-L',o,'-lVoiceCore','-lVoiceHubControl','-lTicToolsTheme','-Xlinker','-rpath','-Xlinker',o,r/'VoiceHub/Sources/VoiceHubScenarios/main.swift','-o',o/'VoiceHubScenarios'])
value=json.loads(run([o/'VoiceHubScenarios','paste-history-failure']).stdout.splitlines()[-1])
(o/'recovery-results.json').write_text(json.dumps(value, indent=2))
checks=[]
for row in value['rows']:
    checks += [row[k] is True for k in ['present','retryable','audio_kept','recent_visible','saved_on_retry','removed_after_retry']]
    checks += [row['state']=='failed', row['manifest_transcript']==row['transcript'],row['deliveries']==row['deliveries_after_retry']]
print(json.dumps({'passed':sum(checks),'total':len(checks),'result':value}))
raise SystemExit(not all(checks))
