#!/usr/bin/env python3
"""Verify official release assets and update the shared side-loading source."""

import argparse
from copy import deepcopy
from datetime import datetime
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import struct
import tempfile
import zipfile

REPO = "YoWenhow/Ehako"
REPO_ID = "1450887509"
REPOSITORY = f"https://github.com/{REPO}"
RAW_ROOT = f"https://raw.githubusercontent.com/{REPO}/main"
SOURCE_URL = RAW_ROOT + "/native/Distribution/source.json"
APP_ICON_URL = RAW_ROOT + "/native/Resources/AppIcon.png"
SOURCE_IDENTIFIER = "org.ehako.source"
APP_IDENTIFIER = "org.ehako.app"
FIRST_EHAKO_BUILD = 421
APP_PATH = "Payload/ErosNative.app/"
VERSION_PATTERN = r"[0-9]+(?:\.[0-9]+){0,2}"
BUILD_PATTERN = r"[1-9][0-9]*"
DIGEST_PATTERN = r"[0-9a-f]{64}"
SUBTITLE = "Eros FE 的 iPhone 原生客户端"
DESCRIPTION = "Ehako（えはこ）源自 Eros FE，支持画廊浏览、搜索、阅读、收藏及下载。"
LEGACY_VERSION_KEYS = {"version", "versionDate", "versionDescription", "downloadURL", "size"}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def read_json(path):
    return json.loads(path.read_text(encoding="utf-8"))


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def filename_for(version, build):
    return f"Ehako-{version}-Build{build}-unsigned.ipa"


def asset_url(build, name):
    return f"{REPOSITORY}/releases/download/build{build}/{name}"


def date_is_published(text):
    if not isinstance(text, str):
        return False
    try:
        return datetime.fromisoformat(text).tzinfo is not None
    except ValueError:
        return False


def release_description(value):
    if value is None:
        return None
    require(isinstance(value, str), "Invalid public release notes")
    text = value.replace("\r\n", "\n").replace("\r", "\n")
    require(all(character in "\n\t" or (character >= " " and character != "\x7f") for character in text),
            "Invalid public release notes")
    return text.strip() or None


def legacy_version_fields(entry):
    fields = {
        "version": entry["version"],
        "versionDate": entry["date"],
        "downloadURL": entry["downloadURL"],
        "size": entry["size"],
    }
    if description := entry.get("localizedDescription"):
        fields["versionDescription"] = description
    return fields


def verify_asset(assets, build, path):
    matching = [asset for asset in assets if asset.get("name") == path.name]
    require(len(matching) == 1, f"Expected one release asset named {path.name}")
    asset = matching[0]
    require(asset.get("browser_download_url") == asset_url(build, path.name), "Unexpected release asset URL")
    require(type(asset.get("size")) is int and asset["size"] == path.stat().st_size, f"Wrong size for {path.name}")
    sha256 = digest(path)
    require(asset.get("digest") == f"sha256:{sha256}", f"Wrong release digest for {path.name}")
    return sha256


def is_unsigned_executable(binary):
    require(len(binary) >= 32, "Truncated app executable")
    require(struct.unpack_from("<I", binary)[0] == 0xFEEDFACF, "Expected a thin little-endian Mach-O executable")
    count, command_bytes = struct.unpack_from("<II", binary, 16)
    offset = 32
    end = offset + command_bytes
    require(end <= len(binary), "Truncated executable load commands")
    for _ in range(count):
        require(offset + 8 <= end, "Truncated executable load command")
        command, size = struct.unpack_from("<II", binary, offset)
        require(size >= 8 and offset + size <= end, "Invalid executable load command")
        if command == 0x1D:
            require(size >= 16, "Truncated signature command")
            if struct.unpack_from("<I", binary, offset + 12)[0] > 0:
                return False
        offset += size
    require(offset == end, "Inconsistent executable load commands")
    return True


def read_ipa(ipa, icon):
    with zipfile.ZipFile(ipa) as archive:
        names = archive.namelist()
        require(len(set(names)) == len(names), "Duplicate IPA entries")
        require(all(name in ("Payload/", APP_PATH) or name.startswith(APP_PATH) for name in names),
                "Unexpected IPA root")
        require(not any("_CodeSignature" in name.split("/") or name.endswith(".mobileprovision") for name in names),
                "Signed or provisioned IPAs cannot be added")
        info = plistlib.loads(archive.read(APP_PATH + "Info.plist"))
        require(isinstance(info, dict), "Invalid app Info.plist")
        require(info.get("CFBundleIdentifier") == APP_IDENTIFIER, "IPA has an unexpected Bundle ID")
        require(info.get("CFBundleName") == info.get("CFBundleDisplayName") == "Ehako"
                and info.get("CFBundleURLTypes") == [
                    {"CFBundleURLName": APP_IDENTIFIER + ".links", "CFBundleURLSchemes": ["ehako"]}]
                and info.get("BGTaskSchedulerPermittedIdentifiers") == [APP_IDENTIFIER + ".downloads.continued.*"]
                and not any(key.startswith("Transfer") or key == "EhakoMigration" for key in info),
                "Unexpected Ehako identity or private migration build")
        require(info.get("CFBundlePackageType") == "APPL" and info.get("CFBundleExecutable") == "ErosNative",
                "IPA does not contain the public Ehako application")
        require(info.get("CFBundleSupportedPlatforms") == ["iPhoneOS"], "IPA is not an iPhoneOS build")
        require(archive.read(APP_PATH + "AppIcon.png") == icon.read_bytes(), "IPA icon differs from the public source icon")
        require(is_unsigned_executable(archive.read(APP_PATH + "ErosNative")), "Signed IPAs cannot be added")
    privacy = {
        key: description for key, description in info.items()
        if key.startswith("NS") and key.endswith("UsageDescription")
    }
    require(all(isinstance(value, str) and value for value in privacy.values()), "Invalid IPA privacy description")
    return info, {"entitlements": [], "privacy": dict(sorted(privacy.items()))}


def release_entry(release_path, ipa, sums_path, icon):
    release = read_json(release_path)
    require(isinstance(release, dict), "Invalid release metadata")
    tag = release.get("tag_name", "")
    require(isinstance(tag, str) and re.fullmatch("build" + BUILD_PATTERN, tag), "Invalid public Build tag")
    build = tag[5:]
    require(int(build) >= FIRST_EHAKO_BUILD, "Release predates the Ehako Bundle ID")
    require(release.get("html_url") == f"{REPOSITORY}/releases/tag/{tag}", "Unexpected repository or release page")
    require(release.get("draft") is False and release.get("prerelease") is False,
            "Only official published releases can enter the source")
    published = release.get("published_at")
    require(date_is_published(published), "Release is missing an ISO-8601 publication time")
    assets = release.get("assets")
    require(isinstance(assets, list) and all(isinstance(asset, dict) for asset in assets), "Invalid release asset list")
    require(sums_path.name == "SHA256SUMS", "Use the SHA256SUMS file attached to the same release")
    verify_asset(assets, build, sums_path)
    sha256 = verify_asset(assets, build, ipa)
    sums = [line.split(maxsplit=1) for line in sums_path.read_text(encoding="utf-8").splitlines()]
    matches = [parts[0] for parts in sums if len(parts) == 2 and parts[1].lstrip("*") == ipa.name]
    require(matches == [sha256], "IPA does not match the release SHA256SUMS")
    info, permissions = read_ipa(ipa, icon)
    version = info.get("CFBundleShortVersionString", "")
    minimum = info.get("MinimumOSVersion", "")
    require(isinstance(version, str) and re.fullmatch(VERSION_PATTERN, version), "Invalid IPA short version")
    require(isinstance(minimum, str) and re.fullmatch(VERSION_PATTERN, minimum), "Invalid IPA minimum iOS")
    require(info.get("CFBundleVersion") == build and ipa.name == filename_for(version, build),
            "IPA Build, short version and asset filename do not agree")
    entry = {
        "version": version,
        "buildVersion": build,
        "date": published,
        "downloadURL": asset_url(build, ipa.name),
        "size": ipa.stat().st_size,
        "minOSVersion": minimum,
        "sha256": sha256,
    }
    if description := release_description(release.get("body")):
        entry["localizedDescription"] = description
    return entry, permissions


def empty_source():
    return {
        "name": "Ehako",
        "identifier": SOURCE_IDENTIFIER,
        "sourceURL": SOURCE_URL,
        "subtitle": SUBTITLE,
        "description": DESCRIPTION,
        "website": REPOSITORY,
        "iconURL": APP_ICON_URL,
        "featuredApps": [APP_IDENTIFIER],
        "apps": [{
            "name": "Ehako",
            "bundleIdentifier": APP_IDENTIFIER,
            "developerName": "YoWenhow",
            "subtitle": SUBTITLE,
            "localizedDescription": DESCRIPTION,
            "iconURL": APP_ICON_URL,
            "category": "entertainment",
            "versions": [],
            "appPermissions": {"entitlements": [], "privacy": {}},
        }],
    }


def validate(source):
    require(isinstance(source, dict) and source.get("identifier") == SOURCE_IDENTIFIER, "Unexpected source identifier")
    require(source.get("name") == "Ehako" and source.get("website") == REPOSITORY and
            source.get("iconURL") == APP_ICON_URL, "Unexpected source metadata")
    require(source.get("sourceURL", SOURCE_URL) == SOURCE_URL and
            source.get("featuredApps", [APP_IDENTIFIER]) == [APP_IDENTIFIER], "Unexpected source link or featured app")
    apps = source.get("apps")
    require(isinstance(apps, list) and len(apps) == 1 and isinstance(apps[0], dict), "Expected one app in the source")
    app = apps[0]
    require(app.get("name") == source["name"], "App and source branding must match")
    require(app.get("bundleIdentifier") == APP_IDENTIFIER and app.get("iconURL") == APP_ICON_URL,
            "Unexpected Bundle ID or app icon link")
    require(not {"marketplaceID", "Build", "assetURLs"} & app.keys(), "Notarized marketplace fields are not used")
    permissions = app.get("appPermissions")
    require(isinstance(permissions, dict) and permissions.get("entitlements") == [] and
            isinstance(permissions.get("privacy"), dict), "Invalid public app permissions")
    versions = app.get("versions")
    require(isinstance(versions, list), "Invalid versions array")
    previous = None
    for item in versions:
        require(isinstance(item, dict) and "assetURLs" not in item, "Invalid version entry")
        version = item.get("version")
        build = item.get("buildVersion")
        digest_value = item.get("sha256")
        minimum = item.get("minOSVersion")
        require(isinstance(version, str) and re.fullmatch(VERSION_PATTERN, version) and
                isinstance(build, str) and re.fullmatch(BUILD_PATTERN, build), "Invalid source version or Build")
        require(isinstance(digest_value, str) and re.fullmatch(DIGEST_PATTERN, digest_value), "Invalid source SHA-256")
        require(isinstance(minimum, str) and re.fullmatch(VERSION_PATTERN, minimum) and
                date_is_published(item.get("date")), "Invalid source date or minimum iOS")
        require(type(item.get("size")) is int and item["size"] > 0 and
                item.get("downloadURL") == asset_url(build, filename_for(version, build)), "Invalid source asset metadata")
        number = int(build)
        require(number >= FIRST_EHAKO_BUILD, "Build predates the Ehako Bundle ID")
        require(previous is None or number < previous, "Builds must be unique and newest first")
        previous = number
        if "localizedDescription" in item:
            description = item["localizedDescription"]
            require(description and release_description(description) == description, "Invalid source version description")
    legacy = {key: app[key] for key in LEGACY_VERSION_KEYS & app.keys()}
    require(not legacy or (versions and type(legacy.get("size")) is int and
                           legacy == legacy_version_fields(versions[0])),
            "Legacy app version fields differ from latest version")
    return app


def merge(source, verified):
    updated = deepcopy(source)
    app = validate(updated)
    updated["description"] = app["localizedDescription"] = DESCRIPTION
    versions = {item["buildVersion"]: item for item in app["versions"]}
    for entry, permissions in verified:
        build = entry["buildVersion"]
        require(isinstance(build, str) and re.fullmatch(BUILD_PATTERN, build) and
                int(build) >= FIRST_EHAKO_BUILD, "Build predates the Ehako Bundle ID")
        if versions:
            require(app["appPermissions"] == permissions,
                    "IPA permissions changed; check compatibility of the retained versions before changing the declaration")
        app["appPermissions"] = permissions
        existing = versions.get(build, {})
        current_asset = {key: value for key, value in entry.items() if key != "localizedDescription"}
        existing_asset = {key: value for key, value in existing.items() if key != "localizedDescription"}
        require(not existing or existing_asset == current_asset, "An already-listed Build has changed")
        versions[build] = existing | entry
    latest_by_version = {}
    for item in sorted(versions.values(), key=lambda item: int(item["buildVersion"]), reverse=True):
        latest_by_version.setdefault(item["version"], item)
    app["versions"] = list(latest_by_version.values())
    require(bool(app["versions"]), "The source must contain a verified version")
    updated["sourceURL"] = SOURCE_URL
    updated.setdefault("subtitle", SUBTITLE)
    updated.setdefault("description", DESCRIPTION)
    updated.setdefault("featuredApps", [APP_IDENTIFIER])
    app.setdefault("subtitle", SUBTITLE)
    app.setdefault("category", "entertainment")
    # Older clients and Feather's row identity still read the app-level URL.
    app.pop("versionDescription", None)
    app.update(legacy_version_fields(app["versions"][0]))
    validate(updated)
    return updated


def write_json(path, source):
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=path.parent, delete=False) as stream:
            temporary = Path(stream.name)
            stream.write(json.dumps(source, ensure_ascii=False, indent=2) + "\n")
        os.chmod(temporary, 0o644)
        os.replace(temporary, path)
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, default=Path(__file__).with_name("source.json"))
    parser.add_argument("--icon", type=Path, default=Path(__file__).resolve().parents[1] / "Resources" / "AppIcon.png")
    parser.add_argument("--release", action="append", type=Path, nargs=3, required=True,
                        metavar=("RELEASE_JSON", "IPA", "SHA256SUMS"), help="verified public release input; repeatable")
    parser.add_argument("--write", action="store_true", help="write the local source after all release checks pass")
    args = parser.parse_args()
    try:
        existing = read_json(args.source) if args.source.exists() else empty_source()
        verified = [release_entry(*paths, args.icon) for paths in args.release]
        updated = merge(existing, verified)
        if args.write:
            write_json(args.source, updated)
        else:
            require(args.source.exists() and updated == existing, "Source does not match the verified release data")
        print(json.dumps({"status": "PASS", "sourceURL": SOURCE_URL,
                          "verifiedBuilds": [entry["buildVersion"] for entry, _ in verified],
                          "listedBuilds": [entry["buildVersion"] for entry in updated["apps"][0]["versions"]]},
                         ensure_ascii=False))
    except (ValueError, OSError, KeyError, TypeError, zipfile.BadZipFile, plistlib.InvalidFileException) as error:
        parser.exit(1, f"Verification failed: {error}\n")


if __name__ == "__main__":
    main()
