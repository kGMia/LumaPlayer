#!/usr/bin/env python3
"""Build local, time-aligned SDR review clips from existing enhancement outputs.

Requires ffmpeg/ffprobe. Does not run models or infer perceptual quality scores.
"""
import argparse
from fractions import Fraction
import hashlib
import json
from pathlib import Path
import subprocess


def run(command):
    return subprocess.run(command, check=True, capture_output=True, text=True, timeout=180).stdout


def probe(path, frames):
    data = json.loads(run(['ffprobe', '-v', 'error', '-select_streams', 'v:0',
        '-read_intervals', f'%+#{frames+32}', '-show_streams', '-show_frames',
        '-show_entries', 'stream=width,height,color_space,color_transfer,color_primaries:frame=best_effort_timestamp_time',
        '-of', 'json', str(path)]))
    stream = data['streams'][0]
    if any(stream.get(key) != 'bt709' for key in ('color_space', 'color_transfer', 'color_primaries')):
        raise ValueError('Only explicitly tagged BT.709 SDR inputs are supported')
    pts = [Fraction(f['best_effort_timestamp_time']) for f in data['frames'][:frames]]
    if len(pts) != frames or any(b <= a for a, b in zip(pts, pts[1:])):
        raise ValueError('Missing or non-increasing video timestamps')
    return stream, pts


def digest(path):
    with path.open('rb') as source:
        return hashlib.file_digest(source, 'sha256').hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('source', 'fsrcnnx', 'piper', 'output'):
        parser.add_argument(name, type=Path)
    parser.add_argument('--frames', type=int, default=48)
    parser.add_argument('--crop', type=int, default=640, help='Square crop size in output pixels')
    parser.add_argument('--x', type=int, help='Crop origin in output pixels; default center')
    parser.add_argument('--y', type=int, help='Crop origin in output pixels; default center')
    args = parser.parse_args()
    if not 2 <= args.frames <= 120:
        parser.error('Use 2–120 frames')
    paths = [args.source.resolve(), args.fsrcnnx.resolve(), args.piper.resolve()]
    streams, timestamps = zip(*(probe(p, args.frames) for p in paths))
    if timestamps[0] != timestamps[1] or timestamps[0] != timestamps[2]:
        parser.error('Input timestamps do not match; refusing a misleading comparison')
    w, h = streams[2]['width'], streams[2]['height']
    if (w, h) != (streams[1]['width'], streams[1]['height']) or (w, h) != (2*streams[0]['width'], 2*streams[0]['height']):
        parser.error('Enhancements must have matching 2× source dimensions')
    size = args.crop
    x = args.x if args.x is not None else (w-size)//2
    y = args.y if args.y is not None else (h-size)//2
    if size < 16 or size % 2 or x < 0 or y < 0 or x+size > w or y+size > h:
        parser.error('Crop must be an even-sized square within the enhanced image')
    before = [digest(p) for p in paths]
    args.output.mkdir(parents=True, exist_ok=False)
    # Normalize all clips by the same starting timestamp. Preserve VFR intervals.
    inputs = sum((['-i', str(p)] for p in paths), [])
    crops = [f'[{i}:v]trim=end_frame={args.frames},setpts=PTS-STARTPTS,' +
        (f'scale={w}:{h}:flags=lanczos,' if i == 0 else '') +
        f'crop={size}:{size}:{x}:{y}:exact=1,setsar=1[c{i}]' for i in range(3)]
    graph = ';'.join(crops) + ';[c0][c1][c2]hstack=inputs=3:shortest=1[v]'
    movie = args.output/'comparison.mov'
    run(['ffmpeg', '-v', 'error', '-nostdin', '-n', *inputs, '-filter_complex', graph,
        '-map', '[v]', '-an', '-frames:v', str(args.frames), '-fps_mode', 'passthrough',
        '-c:v', 'libx264', '-crf', '12', '-preset', 'fast', '-pix_fmt', 'yuv420p',
        '-color_primaries', 'bt709', '-color_trc', 'bt709', '-colorspace', 'bt709',
        '-bsf:v', 'h264_metadata=colour_primaries=1:transfer_characteristics=1:matrix_coefficients=1', str(movie)])
    # PNGs use the same crop graph before the review video's extra lossy encoding.
    for frame in (0, args.frames//2, args.frames-1):
        run(['ffmpeg', '-v', 'error', '-nostdin', '-n', *inputs,
             '-filter_complex', graph+f';[v]select=eq(n\\,{frame})[still]',
             '-map', '[still]', '-frames:v', '1', str(args.output/f'frame-{frame:03}.png')])
    output_stream, output_pts = probe(movie, args.frames)
    expected = [p-timestamps[0][0] for p in timestamps[0]]
    if any(abs(a-b) > Fraction(1, 10000) for a, b in zip(output_pts, expected)):
        raise ValueError('Review export changed presentation timing')
    if before != [digest(p) for p in paths]:
        raise ValueError('An input changed during export')
    report = {'order_left_to_right': ['Source · Lanczos 2×', 'FSRCNNX8', 'PiperSR'],
        'inputs': [{'filename':p.name, 'sha256':sha} for p, sha in zip(paths, before)],
        'frames':args.frames, 'crop_output_pixels':{'x':x, 'y':y, 'size':size},
        'output':output_stream, 'pts_verified':True,
        'limitations':'Existing model outputs are lossy H264. Review video adds CRF12 encoding. PNGs avoid that additional generation. No high-resolution ground truth, quality score, or temporal-stability verdict. Matching timestamps do not establish source provenance; use outputs generated from the supplied source.'}
    (args.output/'report.json').write_text(json.dumps(report, indent=2)+'\n')
    (args.output/'index.html').write_text('''<!doctype html><meta charset="utf-8"><title>Super-resolution comparison</title>
<style>body{font:16px system-ui;background:#171719;color:#eee;max-width:1600px;margin:32px auto;padding:16px}video,img{width:100%;border-radius:12px}.labels{display:grid;grid-template-columns:repeat(3,1fr);text-align:center;margin:12px 0}p{color:#bbb}</style>
<h1>Super-resolution comparison</h1><p>Matching pixel crops, left to right. Use full screen for detail; playback controls allow looping and scrubbing. These are short, video-only samples, not realtime performance evidence.</p>
<div class="labels"><b>Source · Lanczos 2×</b><b>FSRCNNX8</b><b>PiperSR</b></div>
<video src="comparison.mov" controls loop playsinline></video>
<p>Look for detail, ringing around edges, amplified noise and texture flicker. No reference ground truth is available. PNG frames below avoid the comparison video's extra encoding.</p>''' + ''.join(f'<p>Frame {f}</p><img src="frame-{f:03}.png" loading="lazy">' for f in (0,args.frames//2,args.frames-1)))
    print(args.output/'index.html')


if __name__ == '__main__':
    main()
