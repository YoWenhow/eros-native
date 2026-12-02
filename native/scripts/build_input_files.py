"""Inputs copied to a clean ErosNative build and recorded in its provenance."""
import hashlib
import os
from pathlib import Path

INPUTS = (
    "Package.swift", "Package.resolved", "xtool.yml", "Configuration/Info.plist",
    "Configuration/toolchain-lock.json", "Sources", "Resources", "Packages", "scripts",
    "Prototypes/F21ArchiveExtraction", "Vendor/ZIPFoundation",
)
# These are production dependencies reached through ErosServices. A tree made
# by an older freezer can be missing the entire package it is asked to attest.
REQUIRED = (
    "Prototypes/F21ArchiveExtraction/Package.swift",
    "Prototypes/F21ArchiveExtraction/Sources/F21ArchiveExtraction/ArchiveExtractor.swift",
    "Prototypes/F21ArchiveExtraction/Sources/F21ArchiveExtraction/ArchivePagePlanner.swift",
    "Vendor/ZIPFoundation/Package.swift", "Vendor/ZIPFoundation/LICENSE",
    "Vendor/ZIPFoundation/Sources/CZLib/module.modulemap",
    "Vendor/ZIPFoundation/Sources/ZIPFoundation/Resources/PrivacyInfo.xcprivacy",
)
IGNORED = {".build", ".swiftpm", ".git", "dist", "xtool", ".xtool", "__pycache__", "evidence", "logs"}
PRIVATE = {".p8", ".p12", ".mobileprovision", ".key", ".ipa", ".xip", ".cer"}


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def check_path(root, relative):
    path = root / relative
    if not relative.parts or relative.is_absolute() or ".." in relative.parts or IGNORED.intersection(relative.parts):
        raise ValueError(f"Invalid snapshot input: {relative}")
    if path.resolve() != path or path.suffix.lower() in PRIVATE or ".local." in path.name or path.name.startswith(".env"):
        raise ValueError(f"Refusing private or redirected input: {relative}")
    return path


def raise_walk_error(error):
    raise error


def source_files(root):
    root = root.resolve()
    paths = []
    for name in INPUTS:
        item = check_path(root, Path(name))
        if item.is_file():
            paths.append(item)
            continue
        if not item.is_dir():
            raise ValueError(f"Missing native build input: {name}")
        for parent, dirs, names in os.walk(item, onerror=raise_walk_error):
            dirs[:] = sorted(d for d in dirs if d not in IGNORED)
            for child in dirs:
                check_path(root, (Path(parent) / child).relative_to(root))
            for child in names:
                if child in IGNORED:
                    continue
                path = check_path(root, (Path(parent) / child).relative_to(root))
                if not path.is_file():
                    raise ValueError(f"Unexpected input type: {path.name}")
                paths.append(path)
    rows = [{"path": p.relative_to(root).as_posix(), "sha256": digest(p)} for p in sorted(paths)]
    missing = set(REQUIRED).difference(row["path"] for row in rows)
    if missing:
        raise ValueError("Missing production inputs: " + ", ".join(sorted(missing)))
    return rows


def validate_snapshot(root, manifest):
    # Explicit snapshots can include additional tracked project metadata.
    # Require every production input and verify every claimed extra file too.
    expected = {row["path"]: row["sha256"] for row in source_files(root)}
    seen = set()
    for row in manifest:
        name = row["path"]
        relative = Path(name)
        if name != relative.as_posix() or name in seen:
            raise ValueError(f"Duplicate or noncanonical snapshot input: {name}")
        seen.add(name)
        actual = expected.get(name)
        if actual is None:
            actual = digest(check_path(root.resolve(), relative))
        if actual != row["sha256"]:
            raise ValueError(f"Snapshot source changed: {name}")
    missing = set(expected) - seen
    if missing:
        raise ValueError("Incomplete snapshot: " + ", ".join(sorted(missing)))
