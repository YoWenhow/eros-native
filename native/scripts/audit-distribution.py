#!/usr/bin/env python3
"""Allowlist packaged resources and compare their bytes to audited repository inputs."""
import argparse,hashlib,json,plistlib,zipfile
from pathlib import Path
from build_input_files import digest, validate_snapshot

p = argparse.ArgumentParser()
p.add_argument("ipa", type=Path)
p.add_argument("--build-manifest", type=Path, help="Verify source file hashes and the source IPA identity")
p.add_argument("--source-ipa", type=Path, help="Original unsigned IPA when checking a build-number-only variant")
a = p.parse_args()
r=Path(__file__).resolve().parents[1];prefix='Payload/ErosNative.app/'
expected={
'ErosNative_ErosNative.bundle/ThirdPartyNotices.txt':r/'Sources/ErosNative/Resources/ThirdPartyNotices.txt',
'ZIPFoundation_ZIPFoundation.bundle/PrivacyInfo.xcprivacy':r/'Vendor/ZIPFoundation/Sources/ZIPFoundation/Resources/PrivacyInfo.xcprivacy',
'AppIcon.png':r/'Resources/AppIcon.png'}
platform={'Info.plist','ErosNative','embedded.mobileprovision','_CodeSignature/CodeResources','ErosNative_ErosNative.bundle/Info.plist','ZIPFoundation_ZIPFoundation.bundle/Info.plist'}
with zipfile.ZipFile(a.ipa) as z:
    info=plistlib.loads(z.read(prefix+'Info.plist'))
    if 'CFBundleIcons' in info:
        if info['CFBundleIcons'].get('CFBundlePrimaryIcon') != {
            'CFBundleIconName': 'AppIcon', 'CFBundleIconFiles': ['AppIcon60x60']
        }:
            raise SystemExit('Unexpected AppIcon registration')
        for name in ('Assets.car', 'AppIcon60x60@2x.png'):
            expected[name]=r/'Resources/AppIconCatalog'/name
    files=[n for n in z.namelist() if not n.endswith('/')]
    if len(files)!=len(set(files)):raise SystemExit('Duplicate files')
    seen=set()
    for n in files:
        if not n.startswith(prefix):raise SystemExit('Unexpected archive root')
        rel=n[len(prefix):];seen.add(rel)
        if rel not in expected and rel not in platform:raise SystemExit('Unexpected packaged file: '+rel)
        if rel in expected and z.read(n)!=expected[rel].read_bytes():raise SystemExit('Resource differs from audited source: '+rel)
    if set(expected)-seen:raise SystemExit('Missing source resources')
def verify_provenance(manifest_path, source_ipa):
    manifest = json.loads(manifest_path.read_text())
    validate_snapshot(r, manifest["sourceFiles"])
    file_list_hash = hashlib.sha256(json.dumps(manifest["sourceFiles"], sort_keys=True).encode()).hexdigest()
    if file_list_hash != manifest.get("sourceFilesSHA256"):
        raise SystemExit("Source file list digest differs from the verified manifest")
    source = source_ipa or a.ipa
    source_hash = digest(source)
    if manifest["artifact"]["sha256"] != source_hash or manifest["artifact"]["status"] != "PASS":
        raise SystemExit("Source IPA differs from the verified build manifest")
    with zipfile.ZipFile(source) as original, zipfile.ZipFile(a.ipa) as final:
        original_info = plistlib.loads(original.read(prefix + "Info.plist"))
        source_build = original_info.pop("CFBundleVersion")
        final_info = dict(info)
        final_info.pop("CFBundleVersion")
        if str(source_build) != str(manifest["build"]) or original_info != final_info:
            raise SystemExit("Unsigned variant changed metadata beyond the build number")
        if source_hash != final_hash:
            paths = [name for name in original.namelist() if not name.endswith("/")]
            if len(set(paths)) != len(paths) or set(paths) != set(files):
                raise SystemExit("Unsigned variant changed its bundle members")
            for name in paths:
                if name != prefix + "Info.plist" and original.read(name) != final.read(name):
                    raise SystemExit("Unsigned variant changed bundled payload")
    return {"sourceBuild": source_build, "sourceIPA_SHA256": source_hash,
            "sourceManifestSHA256": manifest["sourceManifestSHA256"], "sourceFilesSHA256": file_list_hash,
            "buildManifestSHA256": digest(manifest_path), "sourceFilesChecked": len(manifest["sourceFiles"])}

final_hash = digest(a.ipa)
if a.source_ipa and not a.build_manifest:
    p.error("--source-ipa requires --build-manifest")
provenance = verify_provenance(a.build_manifest, a.source_ipa) if a.build_manifest else None

print(json.dumps({'status':'PASS','build':info['CFBundleVersion'],'version':info['CFBundleShortVersionString'],'sha256':final_hash,**({'provenance':provenance} if provenance else {}),'resourceFilesCompared':len(expected),'fileCount':len(files),'files':sorted(seen),'privateSourceFixturesPackaged':False,'rawLogsOrDatabasePackaged':False,'note':'Allowlist compares resource payloads to audited source. Production package excludes offline/performance fixtures and acceptance resource bundles. Signed provisioning metadata is expected and remains local; no byte-string scan claim about executable.'},indent=2))
