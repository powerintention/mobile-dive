#!/usr/bin/env python3
"""Update SideStore / AltSource v2 source.json with a newly built MobileDive.ipa."""
import argparse
import datetime as dt
import hashlib
import json
from pathlib import Path


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--source", default="source.json")
    p.add_argument("--ipa", required=True)
    p.add_argument("--version", required=True)
    p.add_argument("--build", required=True)
    p.add_argument("--min-os", required=True)
    p.add_argument("--download-url", required=True)
    p.add_argument("--description", default="")
    p.add_argument("--date", default="")
    args = p.parse_args()

    source_path = Path(args.source)
    ipa_path = Path(args.ipa)
    data = json.loads(source_path.read_text(encoding="utf-8"))

    size = ipa_path.stat().st_size
    digest = sha256_file(ipa_path)
    date_str = args.date or dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    desc = args.description or f"Mobile Dive PI {args.version} · build {args.build} (sideload sans PacketTunnel, VPN Loopback externe)."

    entry = {
        "version": str(args.version),
        "buildVersion": str(args.build),
        "date": date_str,
        "localizedDescription": desc,
        "downloadURL": args.download_url,
        "size": size,
        "sha256": digest,
        "minOSVersion": str(args.min_os),
    }

    apps = data.get("apps", [])
    if not apps:
        raise SystemExit("source.json has no apps[] entry")
    versions = apps[0].get("versions", [])
    versions = [
        v for v in versions
        if not (str(v.get("version")) == entry["version"] and str(v.get("buildVersion")) == entry["buildVersion"])
    ]
    versions.insert(0, entry)
    apps[0]["versions"] = versions

    source_path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    print(json.dumps(entry, indent=2, ensure_ascii=False))


if __name__ == "__main__":
    main()
