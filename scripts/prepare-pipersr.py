#!/usr/bin/env python3
"""Fetch fixed CC-BY-4.0 model files from the author's release; execute no upstream code."""
import hashlib
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[1]
REVISION = '7bc566a63a11ae63f71b90d57f3c4280802ce444'
MODEL = 'PiperSR_2x_video_720p.mlpackage'
FILES = {
    'Manifest.json':'7d1b8a5d6c0392f92fa9a330d2064b06b2a07dd0f71822defa3003c90c08f16b',
    'Data/com.apple.CoreML/model.mlmodel':'5db1b32bb9fb02a2feebb724a59b44b53dc2024e45aec1734482b7dd97d1b7a5',
    'Data/com.apple.CoreML/weights/weight.bin':'cadece5739d80dd17aa96ac760455cee5c9318e097057e40c69111d84de68252',
}


def main():
    directory = ROOT/'.research/pipersr-video'/MODEL
    for relative, expected in FILES.items():
        path = directory/relative
        data = path.read_bytes() if path.exists() else subprocess.check_output([
            'curl','--fail','--location','--silent','--show-error','--max-time','90',
            '--max-filesize','10000000',
            f'https://huggingface.co/ModelPiper/PiperSR-2x/resolve/{REVISION}/{MODEL}/{relative}'])
        if hashlib.sha256(data).hexdigest() != expected:
            raise ValueError(f'Checksum mismatch: {relative}')
        path.parent.mkdir(parents=True,exist_ok=True)
        if not path.exists():
            path.write_bytes(data)
    print(directory)


if __name__ == '__main__':
    main()
