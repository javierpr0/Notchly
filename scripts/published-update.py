#!/usr/bin/env python3
"""Validate release metadata and the exact downloaded artifact before Sparkle signing."""
import argparse
from datetime import datetime
from email.utils import format_datetime
import hashlib
import json
from pathlib import Path
import re

MAX_DMG_BYTES = 500 * 1024 * 1024


def validate_release(release, repo, version, expected_sha):
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        raise ValueError("Invalid release version")
    if not re.fullmatch(r"[a-f0-9]{64}", expected_sha):
        raise ValueError("Invalid SHA256")
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repo):
        raise ValueError("Invalid repository")
    tag = f"v{version}"
    if (release.get("tag_name") != tag or release.get("draft") is not False
            or release.get("prerelease") is not False):
        raise ValueError("Expected published stable release")
    assets = [asset for asset in release.get("assets", []) if asset.get("name") == "Notchly.dmg"]
    if len(assets) != 1:
        raise ValueError("Expected exactly one Notchly.dmg")
    asset = assets[0]
    size = asset.get("size")
    url = f"https://github.com/{repo}/releases/download/{tag}/Notchly.dmg"
    if (asset.get("state") != "uploaded" or asset.get("digest") != f"sha256:{expected_sha}"
            or type(size) is not int or not 0 < size <= MAX_DMG_BYTES
            or asset.get("browser_download_url", "").lower() != url.lower()):
        raise ValueError("Release artifact metadata does not match")
    published = datetime.fromisoformat(release["published_at"].replace("Z", "+00:00"))
    if published.utcoffset() is None:
        raise ValueError("Missing publication timezone")
    return {"size": size, "pub_date": format_datetime(published), "url": url,
            "notes": f"https://github.com/{repo}/releases/tag/{tag}"}


def validate_file(file, metadata, expected_sha):
    if not file.is_file() or file.is_symlink() or file.stat().st_size != metadata["size"]:
        raise ValueError("Downloaded artifact size does not match")
    digest = hashlib.sha256()
    with file.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    if digest.hexdigest() != expected_sha:
        raise ValueError("Downloaded artifact digest does not match")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--release", type=Path, required=True)
    parser.add_argument("--repo", required=True)
    parser.add_argument("--version", required=True)
    parser.add_argument("--sha256", required=True)
    parser.add_argument("--dmg", type=Path)
    args = parser.parse_args()
    metadata = validate_release(json.loads(args.release.read_text()), args.repo, args.version, args.sha256)
    if args.dmg is not None:
        validate_file(args.dmg, metadata, args.sha256)
    print(json.dumps(metadata))


if __name__ == "__main__":
    main()
