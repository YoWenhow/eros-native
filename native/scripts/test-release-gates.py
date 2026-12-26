#!/usr/bin/env python3
"""Exercise the release manifest and resource checker without an SDK or device."""
import hashlib
import json
import plistlib
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

from build_input_files import digest, source_files, validate_snapshot

root = Path(__file__).resolve().parents[1]
sources = source_files(root)
assert any(r["path"].startswith("Prototypes/F21ArchiveExtraction/Sources/") for r in sources)
assert any(r["path"].startswith("Vendor/ZIPFoundation/Sources/") for r in sources)
try:
    validate_snapshot(root, [r for r in sources if not r["path"].startswith("Prototypes/F21ArchiveExtraction/")])
except ValueError as exc:
    assert "Incomplete snapshot" in str(exc)
else:
    raise AssertionError("F21 omitted from a supplied snapshot was accepted")

def fixture_ipa(path, build, executable=b"synthetic executable", extra=False):
    prefix = "Payload/ErosNative.app/"
    with zipfile.ZipFile(path, "w") as ipa:
        ipa.writestr(prefix + "ErosNative", executable)
        ipa.writestr(prefix + "Info.plist", plistlib.dumps({"CFBundleVersion": build, "CFBundleShortVersionString": "0.0"}))
        for name, source in {
            "AppIcon.png": "Resources/AppIcon.png",
            "ErosNative_ErosNative.bundle/ThirdPartyNotices.txt": "Sources/ErosNative/Resources/ThirdPartyNotices.txt",
            "ZIPFoundation_ZIPFoundation.bundle/PrivacyInfo.xcprivacy": "Vendor/ZIPFoundation/Sources/ZIPFoundation/Resources/PrivacyInfo.xcprivacy",
        }.items():
            ipa.write(root/source, prefix + name)
        if extra:
            ipa.writestr(prefix + "unexpected-fixture.txt", b"unlisted")

with tempfile.TemporaryDirectory(prefix="eros-distribution-") as tmp:
    folder = Path(tmp)
    source = folder/"original.ipa"
    candidate = folder/"candidate.ipa"
    manifest = folder/"manifest.json"
    fixture_ipa(source, "1")
    list_hash = hashlib.sha256(json.dumps(sources, sort_keys=True).encode()).hexdigest()
    manifest.write_text(json.dumps({"build": "1", "artifact": {"sha256": digest(source), "status": "PASS"},
        "sourceFiles": sources, "sourceManifestSHA256": list_hash, "sourceFilesSHA256": list_hash}))
    cmd = [sys.executable, str(root/"scripts/audit-distribution.py"), str(candidate),
           "--build-manifest", str(manifest), "--source-ipa", str(source)]
    fixture_ipa(candidate, "2")
    result = json.loads(subprocess.check_output(cmd))
    assert result["build"] == "2" and result["provenance"]["sourceBuild"] == "1"
    for name, options, reason in (
        ("changed executable", {"executable": b"different"}, "changed bundled payload"),
        ("unlisted resource", {"extra": True}, "Unexpected packaged file"),
    ):
        fixture_ipa(candidate, "2", **options)
        res = subprocess.run(cmd, capture_output=True, text=True)
        assert res.returncode != 0 and reason in res.stderr, name
print("PASS: complete native inputs, build-number-only variant, changed payload and unexpected resource")

# A different signing prefix or suffix would install another empty container.
with tempfile.TemporaryDirectory(prefix="ehako-identity-") as tmp:
    ipa = Path(tmp) / "fixture.ipa"
    expected = "org.ehako.app"
    for bundle in ("XTL-TEST." + expected, expected + ".test", "com.example.ehako"):
        with zipfile.ZipFile(ipa, "w") as archive:
            archive.writestr("Payload/ErosNative.app/Info.plist", plistlib.dumps({"CFBundleIdentifier": bundle}))
        verify = [sys.executable, str(root / "scripts/verify-ipa.py"), str(ipa)]
        for override, reason in [([], "unexpected bundle ID"), (["--expected-bundle-id", bundle], "exact native Ehako")]:
            result = subprocess.run(verify + override, text=True, capture_output=True)
            assert result.returncode and reason in result.stderr, (bundle, result.stderr)
print("PASS: prefixed, suffixed and development IDs rejected, including explicit overrides")
