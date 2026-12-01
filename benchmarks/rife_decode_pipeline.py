#!/usr/bin/env python3
"""Bounded decode + native RIFE test without a window; does not measure presentation."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'scripts'))
from ipc import command


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('input', type=Path)
    p.add_argument('--output', type=Path, required=True)
    p.add_argument('--fps', type=int, choices=(48, 60), default=48)
    p.add_argument('--tier', choices=('fast', 'balanced', 'hq'), default='balanced')
    a = p.parse_args()
    if not a.input.is_file() or a.output.exists():
        p.error('Need existing media and a new output directory')
    a.output.mkdir(parents=True)
    snapshots = []
    with tempfile.TemporaryDirectory(prefix='luma-rife-') as temporary:
        sock = str(Path(temporary) / 'mpv.sock')
        args = [str(ROOT/'build/mpv/mpv'), '--no-config', '--vo=null', '--ao=null',
                '--hwdec=videotoolbox-copy', '--untimed', '--keep-open=yes', '--idle=yes',
                '--input-terminal=no', '--term-status-msg=', '--msg-color=no',
                '--length=8', '--input-ipc-server='+sock,
                f'--vf=@iive-rife:iive-rife=fps={a.fps}:tier={a.tier}:fallback=yes', str(a.input.resolve())]
        with (a.output/'pipeline.log').open('w') as log:
            child = subprocess.Popen(args, stdout=log, stderr=log, env=dict(os.environ, IIVE_PROFILE='1'))
            error = None
            try:
                deadline = time.monotonic() + 90
                while time.monotonic() < deadline:
                    if child.poll() is not None:
                        raise RuntimeError(f'Exited before EOF: {child.returncode}')
                    if Path(sock).exists():
                        sample = {}
                        for key in ('eof-reached', 'hwdec-current', 'video-out-params', 'vf-metadata/iive-rife'):
                            reply = command(['get_property', key], sock)
                            sample[key] = reply.get('data') if reply.get('error') == 'success' else None
                        snapshots.append(sample)
                        if sample['eof-reached']:
                            break
                    time.sleep(.1)
                else:
                    raise TimeoutError('90 second limit')
            except Exception as exc:
                error = str(exc)
            finally:
                if child.poll() is None:
                    try:
                        command(['quit'], sock)
                        child.wait(timeout=5)
                    except Exception:
                        child.kill(); child.wait()
    events = [json.loads(line.split('IIVE_PROFILE ', 1)[1]) for line in
              (a.output/'pipeline.log').read_text().splitlines() if 'IIVE_PROFILE {' in line]
    outputs = [e for e in events if e.get('stage') == 'rife' and e.get('event') == 'output']
    warm = [e for e in outputs if e['pts'] >= outputs[0]['pts']+1] if outputs else []
    elapsed = warm[-1]['time_s']-warm[0]['time_s'] if len(warm)>1 else 0
    final = snapshots[-1] if snapshots else {}
    meta = final.get('vf-metadata/iive-rife') or {}
    ordered = bool(outputs) and all(b['pts'] > x['pts'] for x,b in zip(outputs, outputs[1:]))
    cadence = len(outputs)>1 and all(abs(b['pts']-x['pts']-1/a.fps)<1e-6 for x,b in zip(outputs, outputs[1:]))
    degraded = any((s.get('vf-metadata/iive-rife') or {}).get('fallback') == 'yes' for s in snapshots)
    with a.input.open('rb') as source:
        source_hash = hashlib.file_digest(source, 'sha256').hexdigest()
    passed = int(meta.get('error_events', 0)) == 0 and not error and child.returncode == 0 and ordered and cadence and len(warm)>20 and int(meta.get('generated',0))>0 and not degraded
    result = dict(scope='decode + native RIFE + null output; unpaced, no presentation/audio synchronization test',
                  source_sha256=source_hash, mpv_sha256=hashlib.sha256((ROOT/'build/mpv/mpv').read_bytes()).hexdigest(), tier=a.tier, target_fps=a.fps,
                  passed=passed, error=error, exit_code=child.returncode, output_frames=len(outputs),
                  monotonic_pts=ordered, target_cadence=cadence, fallback_observed=degraded,
                  warm_emission_fps=(len(warm)-1)/elapsed if elapsed>0 else None,
                  display_fps=None, player_realtime=None, final=final)
    (a.output/'report.json').write_text(json.dumps(result,indent=2)+'\n')
    print(json.dumps(result,indent=2))
    if not passed:
        raise SystemExit(1)


if __name__ == '__main__':
    main()
