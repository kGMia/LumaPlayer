#!/usr/bin/env python3
"""Fetch pinned creator weights only; never execute downloaded Python/pickle code."""
import hashlib
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[1]
COMMIT = '9c785a8c63ee33742797e4ee354dbcf505fc7e1d'
SHA256 = '8b166c75831ea7f694d9058ee9c8df8148af8cc1d2b57e69e6581b15cab572f7'
URL = f'https://raw.githubusercontent.com/jcj83429/upscaling/{COMMIT}/2xLiveActionV1_SPAN/2xLiveActionV1_SPAN_490000.pth'


def main():
    output = ROOT / '.research/liveaction-span/model.pth'
    payload = output.read_bytes() if output.exists() else subprocess.check_output(
        ['curl', '--fail', '--location', '--silent', '--show-error', '--max-time', '90',
         '--max-filesize', '30000000', URL])
    if hashlib.sha256(payload).hexdigest() != SHA256:
        raise ValueError('Checkpoint checksum mismatch')
    output.parent.mkdir(parents=True, exist_ok=True)
    if not output.exists():
        output.write_bytes(payload)
    print(output)


if __name__ == '__main__':
    main()
