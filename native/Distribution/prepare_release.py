#!/usr/bin/env python3
"""Check public release identity and prepare the audited, unsigned IPA."""
import argparse
from copy import copy
from hashlib import sha256
import json
import os
from pathlib import Path
import plistlib
import re
import struct
import subprocess
import sys
from tempfile import TemporaryDirectory
from zipfile import ZipFile

from update_source import (APP_PATH, BUILD_PATTERN, FIRST_EHAKO_BUILD, REPO, REPO_ID, REPOSITORY, VERSION_PATTERN,
                           digest, filename_for, read_ipa, require)

NATIVE = Path(__file__).resolve().parents[1]
EXECUTABLE = APP_PATH + "ErosNative"
PRIVATE_DATA = re.compile(
    rb"gh[pousr]_[A-Za-z0-9_]{20,}|github_pat_[A-Za-z0-9_]{30,}"
    rb"|-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY-----"
    rb"|(?i:com\.[a-z0-9-]+\.(?:erosnative|eroszoomprobe|ehako)|xtl-[a-f0-9]{8})"
    rb"|(?i:/mnt/[a-z]/users/|[a-z]:\\users\\|/home/[^/\s]+/src/|/var/tmp/eros-native-public-)"
)
DOWNLOAD_LINK = re.compile(
    rf"^\[下载 Build[0-9]+ 和 SHA256SUMS\]\({re.escape(REPOSITORY)}/releases/tag/build[0-9]+\)$",
    re.MULTILINE,
)


def release_identity():
    if os.environ.get("GITHUB_ACTIONS") == "true":
        require(os.environ.get("GITHUB_REPOSITORY_ID") == REPO_ID and
                os.environ.get("GITHUB_REPOSITORY") == REPO, "Unexpected source repository")
    with (NATIVE / "Configuration/Info.plist").open("rb") as source:
        info = plistlib.load(source)
    version, build = info["CFBundleShortVersionString"], info["CFBundleVersion"]
    require(re.fullmatch(VERSION_PATTERN, version), "Invalid CFBundleShortVersionString")
    require(re.fullmatch(BUILD_PATTERN, build) and int(build) >= FIRST_EHAKO_BUILD, "Invalid CFBundleVersion")
    if os.environ.get("GITHUB_EVENT_NAME") == "push":
        require(os.environ.get("GITHUB_REF") == f"refs/tags/build{build}",
                "Build tag and CFBundleVersion must match")
    title = f"{version} (Build{build})"
    readme = (NATIVE.parent / "README.md").read_text(encoding="utf-8")
    first_release = re.search(r"^## ([^\n]+)\n(.*?)(?=^## |\Z)", readme, re.MULTILINE | re.DOTALL)
    require(first_release and first_release[1] == title,
            f"Update the first README release section to match {title}")
    notes = DOWNLOAD_LINK.sub("", first_release[2]).strip()
    require(notes and not PRIVATE_DATA.search(notes.encode()), "Missing or non-public release notes")
    return version, build, "## 更新内容\n\n" + notes + "\n"


def image_layout(binary):
    magic, cpu, _, kind, command_count, command_bytes = struct.unpack_from("<6I", binary)
    require((magic, cpu, kind) == (0xFEEDFACF, 0x0100000C, 2), "Expected a thin ARM64 executable")
    end = 32 + command_bytes
    require(end <= len(binary), "Incomplete Mach-O load commands")
    sections, stabs = {}, None
    cursor = 32
    for _ in range(command_count):
        command, size = struct.unpack_from("<2I", binary, cursor)
        require(size >= 8 and cursor + size <= end, "Invalid Mach-O load command")
        require(command != 0x1D, "Found a Mach-O code signature")
        if command == 0x19:
            count, = struct.unpack_from("<I", binary, cursor + 64)
            require(72 + count * 80 <= size, "Invalid Mach-O segment")
            for index in range(count):
                start = cursor + 72 + index * 80
                section, segment, address, length, offset, _, _, _, flags = struct.unpack_from(
                    "<16s16sQQIIIII", binary, start)
                key = (segment.rstrip(b"\0"), section.rstrip(b"\0"))
                require(key not in sections, "Duplicate Mach-O section")
                content_hash = None
                if (flags & 0xFF) not in (1, 0xC, 0x12):  # zero-fill sections have no file bytes
                    require(offset + length <= len(binary), "Truncated Mach-O section")
                    content_hash = sha256(binary[offset:offset + length]).hexdigest()
                sections[key] = (address, length, content_hash)
        if command == 0x2:
            symbols, count = struct.unpack_from("<2I", binary, cursor + 8)
            require(symbols + count * 16 <= len(binary), "Truncated Mach-O symbol table")
            stabs = sum(bool(binary[symbols + index * 16 + 4] & 0xE0) for index in range(count))
        cursor += size
    require(cursor == end and stabs is not None and (b"__TEXT", b"__text") in sections,
            "Incomplete Mach-O executable or symbol table")
    return sections, stabs


def prepare(source, out, version, build, notes, strip_command):
    name = filename_for(version, build)
    icon = NATIVE / "Resources/AppIcon.png"
    with TemporaryDirectory(dir=out) as temporary, ZipFile(source) as archive:
        require(archive.testzip() is None, "Original IPA ZIP checksum failed")
        info, _ = read_ipa(source, icon)
        require((info["CFBundleShortVersionString"], info["CFBundleVersion"]) == (version, build),
                "Built IPA does not match the source version and Build")
        binary = archive.read(EXECUTABLE)
        sections, stabs = image_layout(binary)
        temp = Path(temporary)
        raw, stripped = temp / "raw", temp / "stripped"
        raw.write_bytes(binary)
        subprocess.run([*strip_command, "-o", str(stripped), str(raw)], check=True)
        executable = stripped.read_bytes()
        stripped_sections, stripped_stabs = image_layout(executable)
        require(sections == stripped_sections and stripped_stabs == 0,
                "Stripping debug symbols changed runtime sections or left debug symbols")

        candidate = temp / name
        with ZipFile(candidate, "w", strict_timestamps=False) as package:
            for member in archive.infolist():
                data = executable if member.filename == EXECUTABLE else archive.read(member)
                require(not PRIVATE_DATA.search(data), f"Non-public data found in {member.filename}")
                package.writestr(copy(member), data)

        read_ipa(candidate, icon)
        verify = [sys.executable, str(NATIVE / "scripts/verify-ipa.py"), str(candidate),
                  "--require-file-sharing", "--expected-icon-catalog", str(icon.parent / "AppIconCatalog/Assets.car")]
        audit = [sys.executable, str(NATIVE / "scripts/audit-distribution.py"), str(candidate)]
        verification = json.loads(subprocess.check_output(verify))
        subprocess.run(audit, check=True)
        lock = json.loads((NATIVE / "Configuration/toolchain-lock.json").read_text(encoding="utf-8"))
        def components(version):
            return tuple(map(int, (version + ".0").split(".")[:3]))

        require(components(lock["deploymentTarget"]) <= components(verification["machO"]["sdk"])
                <= components(lock["darwinSDK"]["version"]), "IPA Mach-O SDK is outside the locked range")
        verification["debugSymbolsRemoved"] = stabs
        verification["runtimeSectionsPreserved"] = len(sections)
        (out / "verification.json").write_text(json.dumps(verification, indent=2) + "\n", encoding="utf-8")
        (out / "SHA256SUMS").write_text(f"{digest(candidate)}  {name}\n", encoding="utf-8")
        (out / "release-notes.md").write_text(notes, encoding="utf-8")
        candidate.replace(out / name)

    if output := os.environ.get("GITHUB_OUTPUT"):
        with Path(output).open("a", encoding="utf-8") as stream:
            stream.write(f"version={version}\nbuild={build}\nipa={name}\n")
    print(json.dumps(verification, indent=2))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("out", type=Path)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--ipa", type=Path)
    mode.add_argument("--check-version", action="store_true")
    parser.add_argument("--llvm-strip", type=Path, help="Use a local llvm-strip when auditing an existing IPA")
    args = parser.parse_args()
    version, build, notes = release_identity()
    if args.check_version:
        print(f"{version} (Build{build})")
    else:
        strip_command = [str(args.llvm_strip), "--strip-debug"] if args.llvm_strip else ["xcrun", "strip", "-S"]
        prepare(args.ipa.resolve(), args.out.resolve(), version, build, notes, strip_command)


if __name__ == "__main__":
    main()
