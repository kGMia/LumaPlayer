#!/usr/bin/env python3
"""One entry point for existing build, layered regression checks and signed packaging scripts."""
import argparse
import os
from pathlib import Path
import shlex
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
BUILDS = {"player": "build-player-modern.sh", "native": "build-native.sh", "mpv": "build-mpv.sh"}

# Pure logic / offline checks: no libmpv runtime, Metal/IOSurface, AV/ffmpeg fixtures, or .app bundle.
FAST_CHECKS = {
    "artwork-theme": ("check-artwork-theme.py",),
    "audio-artwork": ("check-audio-artwork.sh",),
    "browser-grouping": ("check-browser-grouping.py",),
    "browser-watcher": ("check-browser-watcher.sh",),
    "current-metadata": ("check-current-metadata.py",),
    "file-dialogs": ("check-file-dialogs.sh",),
    "hdr-math": ("check-hdr-math.sh",),
    "hdr-seek": ("check-hdr-seek.sh",),
    "live-text": ("check-live-text.sh",),
    "network-media": ("check-network-media.sh",),
    "nfo-write": ("check-nfo-write.py",),
    "onedrive": ("check-onedrive.sh",),
    "online-match-state": ("check-online-match-state.py",),
    "playback-activity": ("check-playback-activity.sh",),
    "playback-memory": ("check-playback-memory.sh",),
    "playback-preferences": ("check-playback-preferences.sh",),
    "playback-shortcuts": ("check-playback-shortcuts.sh",),
    "queue-selection": ("check-queue-selection.py",),
    "remote-browser": ("check-remote-browser.sh",),
    "remote-metadata": ("check-remote-metadata.sh",),
    "settings-navigation": ("check-settings-navigation.py",),
    "spotlight-scope": ("check-spotlight-scope.py",),
    "transport": ("check-transport-feedback.sh",),
    "ui-refresh": ("check-ui-refresh.sh",),
}

# Native / media / GPU / Keychain checks: require libmpv, Metal/IOSurface, ffmpeg/AVFoundation, or Keychain.
NATIVE_CHECKS = {
    "asset-image": ("check-asset-image.sh",),
    "edr-surface": ("check-edr-surface.sh",),
    "frame-step": ("check-frame-step.sh",),
    "hdr-frame": ("check-hdr-frame.sh",),
    "local-cover": ("check-local-cover.sh",),
    "native-preview": ("check-native-preview.sh",),
    "network-recovery": ("check-network-recovery.sh",),
    "network-servers": ("check-network-servers.sh",),
    "nv12-normalizer": ("test-nv12-normalizer.sh",),
    "playback-geometry": ("check-playback-geometry.sh",),
    "queue": ("check-queue-metadata.sh",),
    "remote-batch": ("check-remote-batch.sh",),
    "remote-queue": ("check-remote-queue.sh",),
    "timeline-preview": ("check-timeline-preview.sh",),
    "vt-surface": ("check-vt-surface.py",),
}

# Environment & packaged .app bundle checks.
PACKAGING_CHECKS = {
    "environment": ("check-environment.sh",),
    "player-identity": ("check-player-identity.sh",),
    "app-linkage": ("check-app-linkage.py", str(ROOT / "build/Luma Player.app"), "--standalone"),
    "relocated-player": ("check-relocated-player.py", str(ROOT / "build/Luma Player.app")),
}

CHECKS = {**FAST_CHECKS, **NATIVE_CHECKS, **PACKAGING_CHECKS}
SUITES = {
    "fast": list(FAST_CHECKS),
    "native": list(NATIVE_CHECKS),
    "packaging": list(PACKAGING_CHECKS),
    "all": list(FAST_CHECKS) + list(NATIVE_CHECKS) + list(PACKAGING_CHECKS),
}


def build_check_command(name: str) -> list[str]:
    entry = CHECKS[name]
    script = ROOT / "scripts" / entry[0]
    runner = [sys.executable, str(script)] if script.suffix == ".py" else ["bash", str(script)]
    return runner + list(entry[1:])


def default_developer_dir() -> str:
    for candidate in (
        Path("/Applications/Xcode.app/Contents/Developer"),
        Path("/Library/Developer/CommandLineTools"),
    ):
        try:
            if candidate.is_dir() and os.access(candidate, os.R_OK | os.X_OK):
                return str(candidate)
        except OSError:
            continue
    return "/Applications/Xcode.app/Contents/Developer"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dry-run", action="store_true", help="Print commands without executing them")
    commands = parser.add_subparsers(dest="command", required=True)

    build = commands.add_parser("build", help="Build a component; player also signs and packages")
    build.add_argument("target", choices=BUILDS)
    build.add_argument("--configuration", choices=("Debug", "Release"), default="Debug",
                       help="Player configuration; native/mpv use their existing release scripts")

    check = commands.add_parser("check", help="Run selected checks or a layered regression suite (fast/native/packaging/all); no GUI")
    check.add_argument("targets", nargs="*", metavar="TARGET",
                       help="Individual check names (see --list)")
    check.add_argument("--suite", choices=tuple(SUITES), help="Run a predefined check suite: fast, native, packaging, or all")
    check.add_argument("--list", action="store_true", help="List available suites and checks without running them")
    check.add_argument("--continue-on-error", action="store_true",
                       help="Run all selected checks and print a summary instead of stopping on the first failure")

    package = commands.add_parser("package", help="Package an existing signed player build")
    package.add_argument("--configuration", choices=("Debug", "Release"), default="Debug")
    package.add_argument("--source-app", type=Path)

    args = parser.parse_args()
    environment = dict(os.environ)
    environment.setdefault("DEVELOPER_DIR", default_developer_dir())

    if args.command == "check":
        if args.list:
            for suite_name in ("fast", "native", "packaging"):
                items = SUITES[suite_name]
                print(f"[{suite_name}] ({len(items)} checks)")
                for name in items:
                    print(f"  {name:22s} -> scripts/{CHECKS[name][0]}")
            print(f"[all] ({len(SUITES['all'])} checks: fast + native + packaging)")
            return 0
        unknown = [name for name in args.targets if name not in CHECKS]
        if unknown:
            check.error("unknown check target(s): " + ", ".join(unknown) + " (use --list to view valid targets)")
        selected: list[str] = []
        if args.suite:
            selected.extend(SUITES[args.suite])
        selected.extend(args.targets)
        selected = list(dict.fromkeys(selected))
        if not selected:
            check.error("specify at least one TARGET, --suite {fast,native,packaging,all}, or --list")

        passed: list[str] = []
        failed: list[tuple[str, int]] = []
        for name in selected:
            job = build_check_command(name)
            print(f"==> [{name}] {shlex.join(job)}", flush=True)
            if args.dry_run:
                continue
            result = subprocess.run(job, cwd=ROOT, env=environment)
            if result.returncode:
                code = result.returncode if result.returncode > 0 else 1
                failed.append((name, code))
                if not args.continue_on_error:
                    return code
            else:
                passed.append(name)
        if not args.dry_run and (args.continue_on_error or len(selected) > 1):
            print(f"\nSummary: {len(passed)}/{len(selected)} passed, {len(failed)} failed.", flush=True)
            if failed:
                print("Failed checks: " + ", ".join(f"{n} (exit {c})" for n, c in failed), flush=True)
                return 1
        return 0

    if args.command == "build":
        jobs = [["bash", str(ROOT / "scripts" / BUILDS[args.target])]]
        if args.target == "player":
            jobs[0].append(args.configuration)
    else:
        jobs = [[sys.executable, str(ROOT / "scripts/package-player.py"), args.configuration]]
        if args.source_app:
            jobs[0].extend(["--source-app", str(args.source_app.resolve())])

    for job in jobs:
        print(shlex.join(job), flush=True)
        if not args.dry_run:
            result = subprocess.run(job, cwd=ROOT, env=environment)
            if result.returncode:
                return result.returncode if result.returncode > 0 else 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
