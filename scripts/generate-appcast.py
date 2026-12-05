#!/usr/bin/env python3
"""Generate Sparkle 2 appcast.xml and native latest.json for a Luma Player release DMG."""
import argparse
import datetime
import email.utils
import hashlib
import json
from pathlib import Path
import plistlib
import shutil
import subprocess
import xml.etree.ElementTree as ET


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dmg", type=Path, required=True, help="Path to release .dmg")
    parser.add_argument("--download-url", required=True, help="Public HTTPS download URL for the .dmg")
    parser.add_argument("--app", type=Path, default=Path("build/Luma Player.app"), help="Packaged .app for Info.plist metadata")
    parser.add_argument("--notes", default="", help="Short release notes text")
    parser.add_argument("--ed-signature", default="", help="Optional Sparkle EdDSA signature (or auto-signed if sign_update is on PATH)")
    parser.add_argument("--output-dir", type=Path, default=Path("dist"), help="Directory for appcast.xml and latest.json")
    args = parser.parse_args()

    dmg = args.dmg.resolve()
    if not dmg.is_file():
        raise SystemExit(f"DMG not found: {dmg}")
    info_plist = args.app.resolve() / "Contents/Info.plist"
    if not info_plist.is_file():
        raise SystemExit(f"Info.plist not found: {info_plist}")
    info = plistlib.loads(info_plist.read_bytes())
    short_version = str(info.get("CFBundleShortVersionString", "1.0.0"))
    build_version = str(info.get("CFBundleVersion", "1"))
    min_os = str(info.get("LSMinimumSystemVersion", "26.0"))

    length = dmg.stat().st_size
    sha256 = hashlib.sha256(dmg.read_bytes()).hexdigest()
    ed_sig = args.ed_signature.strip()
    if not ed_sig:
        sign_tool = shutil.which("sign_update")
        if sign_tool:
            out = subprocess.check_output([sign_tool, str(dmg)], text=True).strip()
            for token in out.split():
                if token.startswith('sparkle:edSignature="'):
                    ed_sig = token.split('"', 2)[1]

    pub_date = email.utils.format_datetime(datetime.datetime.now(datetime.timezone.utc))
    args.output_dir.mkdir(parents=True, exist_ok=True)

    # Sparkle 2 appcast.xml
    sparkle_ns = "http://www.andymatuschak.org/xml-namespaces/sparkle"
    ET.register_namespace("sparkle", sparkle_ns)
    rss = ET.Element("rss", {"version": "2.0"})
    channel = ET.SubElement(rss, "channel")
    ET.SubElement(channel, "title").text = "Luma Player Updates"
    ET.SubElement(channel, "language").text = "en"
    item = ET.SubElement(channel, "item")
    ET.SubElement(item, "title").text = f"Luma Player {short_version}"
    ET.SubElement(item, "pubDate").text = pub_date
    ET.SubElement(item, f"{{{sparkle_ns}}}version").text = build_version
    ET.SubElement(item, f"{{{sparkle_ns}}}shortVersionString").text = short_version
    ET.SubElement(item, f"{{{sparkle_ns}}}minimumSystemVersion").text = min_os
    if args.notes:
        ET.SubElement(item, "description").text = args.notes
    enc_attrs = {
        "url": args.download_url,
        "length": str(length),
        "type": "application/octet-stream",
    }
    if ed_sig:
        enc_attrs[f"{{{sparkle_ns}}}edSignature"] = ed_sig
    ET.SubElement(item, "enclosure", enc_attrs)

    appcast_path = args.output_dir / "appcast.xml"
    tree = ET.ElementTree(rss)
    ET.indent(tree, space="  ")
    tree.write(appcast_path, encoding="utf-8", xml_declaration=True)

    # Native zero-dependency JSON feed
    latest = {
        "version": short_version,
        "build": build_version,
        "minimumSystemVersion": min_os,
        "url": args.download_url,
        "sha256": sha256,
        "length": length,
        "publishedAtUTC": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        "notes": args.notes,
    }
    latest_path = args.output_dir / "latest.json"
    latest_path.write_text(json.dumps(latest, indent=2) + "\n", encoding="utf-8")

    print(f"Generated {appcast_path} and {latest_path} (v{short_version} build {build_version})")


if __name__ == "__main__":
    main()
