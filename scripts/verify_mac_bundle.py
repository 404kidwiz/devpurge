"""Check local bundle metadata and release-only content before signing."""
from __future__ import annotations

import argparse
import mmap
from pathlib import Path
import plistlib
import re


def verify(app: Path, version: str, build: str | None = None) -> None:
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        raise ValueError("Invalid release version")
    contents = app / "Contents"
    with (contents / "Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    if not isinstance(info, dict) or info.get("CFBundleShortVersionString") != version:
        raise ValueError("Bundle version does not match the DMG version")
    if info.get("CFBundleExecutable") != "DevPurge" or not re.fullmatch(r"[1-9][0-9]*", str(info.get("CFBundleVersion", ""))):
        raise ValueError("Unexpected executable or invalid build number")
    if build is not None and info["CFBundleVersion"] != build:
        raise ValueError("Bundle build does not match the release build")
    binary = contents / "MacOS" / "DevPurge"
    if binary.is_symlink() or not binary.is_file():
        raise ValueError("Expected a regular DevPurge executable")
    with binary.open("rb") as stream, mmap.mmap(stream.fileno(), 0, access=mmap.ACCESS_READ) as data:
        if data.find(b"DEVPURGE-DEV-") != -1:
            raise ValueError("Development license marker in release binary")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("version")
    parser.add_argument("--build")
    args = parser.parse_args()
    try:
        verify(args.app, args.version, args.build)
    except (OSError, ValueError, plistlib.InvalidFileException) as error:
        parser.exit(1, f"Release verification failed: {error}\n")
