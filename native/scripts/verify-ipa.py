#!/usr/bin/env python3
"""Validate actual T05 IPA contents, including Mach-O platform and minimum OS."""
import argparse
import hashlib
import json
import plistlib
from pathlib import Path, PurePosixPath
import struct
import zipfile

from app_icon_catalog import inspect_app_icon

parser = argparse.ArgumentParser()
parser.add_argument('ipa', type=Path)
parser.add_argument('--expected-bundle-id', default='org.ehako.app')
parser.add_argument('--signed', action='store_true', help='Require a profile and Mach-O code signature; device install verifies Apple trust.')
parser.add_argument('--expected-icon-catalog', type=Path, help='Require the known compiled app icon asset catalog.')
parser.add_argument('--require-file-sharing', action='store_true', help='Require a Documents folder visible in Files.')
args = parser.parse_args()

def require(condition, message):
    if not condition:
        raise SystemExit('FAIL: ' + message)

def version(value):
    return f'{value >> 16}.{(value >> 8) & 255}.{value & 255}'

with zipfile.ZipFile(args.ipa) as archive:
    require(archive.testzip() is None, 'ZIP CRC mismatch')
    names = archive.namelist()
    require(len(names) == len(set(names)), 'duplicate archive entries')
    prefix = 'Payload/ErosNative.app/'
    for name in names:
        path = PurePosixPath(name)
        require(not path.is_absolute() and '..' not in path.parts, 'unsafe ZIP path')
        require(name in ('Payload/', 'Payload/ErosNative.app/') or name.startswith(prefix), 'unexpected IPA root')
        require(not any(p.endswith('.sdk') or p.lower() in ('tests', 'fixtures', '.build', '.git') for p in path.parts), 'SDK/cache/test content in IPA')
        require(path.suffix.lower() not in ('.p8', '.p12', '.key', '.xip', '.swift'), 'private/source/toolchain file in IPA')
    plist = plistlib.loads(archive.read(prefix + 'Info.plist'))
    require(plist['CFBundleIdentifier'] == args.expected_bundle_id, 'unexpected bundle ID')
    require(args.expected_bundle_id == 'org.ehako.app', 'only the exact native Ehako identifier is allowed')
    require(plist.get('CFBundleName') == plist.get('CFBundleDisplayName') == 'Ehako'
            and 'EhakoMigration' not in plist, 'not the shipping app')
    require(plist.get('BGTaskSchedulerPermittedIdentifiers') == [args.expected_bundle_id + '.downloads.continued.*'],
            'background task identifier does not match the app')
    require(plist.get('CFBundleURLTypes') == [
        {'CFBundleURLName': args.expected_bundle_id + '.links', 'CFBundleURLSchemes': ['ehako']}
    ], 'unexpected link scheme or URL identifier')
    require(plist['CFBundleExecutable'] == 'ErosNative', 'unexpected executable')
    require(plist['CFBundlePackageType'] == 'APPL', 'not an application bundle')
    require(plist['MinimumOSVersion'] == '27.0', 'plist deployment target differs from 27.0')
    require(plist['UIDeviceFamily'] == [1], 'device family must be iPhone only')
    orientations = ['UIInterfaceOrientationPortrait', 'UIInterfaceOrientationLandscapeLeft', 'UIInterfaceOrientationLandscapeRight']
    require(plist['UISupportedInterfaceOrientations'] == orientations, 'incorrect orientations')
    require(plist['CFBundleSupportedPlatforms'] == ['iPhoneOS'], 'not an iPhoneOS bundle')
    require(plist['UIRequiredDeviceCapabilities'] == ['arm64'], 'ARM64 capability missing')
    require(plist['LSRequiresIPhoneOS'] is True, 'iPhoneOS requirement missing')
    file_sharing = {key: plist.get(key) is True for key in (
        'UIFileSharingEnabled', 'LSSupportsOpeningDocumentsInPlace')}
    if args.require_file_sharing:
        require(all(file_sharing.values()), 'both file sharing keys must be Boolean true')
    binary = archive.read(prefix + plist['CFBundleExecutable'])
    executable_mode = archive.getinfo(prefix + plist['CFBundleExecutable']).external_attr >> 16
    require(executable_mode & 0o111, 'executable permission missing from ZIP')
    require(len(binary) >= 32, 'truncated Mach-O')
    magic, cpu, subtype, filetype, count, command_size, flags, reserved = struct.unpack_from('<8I', binary)
    require(magic == 0xFEEDFACF and cpu == 0x0100000C and filetype == 2, 'expected thin ARM64 Mach-O executable')
    offset = 32
    build = None
    has_signature = False
    for _ in range(count):
        command, size = struct.unpack_from('<II', binary, offset)
        require(size >= 8 and offset + size <= 32 + command_size <= len(binary), 'invalid Mach-O load command')
        if command == 0x32:
            platform, minimum, sdk, tools = struct.unpack_from('<4I', binary, offset + 8)
            build = {'platform': platform, 'minimumOS': version(minimum), 'sdk': version(sdk)}
        if command == 0x1D:
            signature_offset, signature_size = struct.unpack_from('<II', binary, offset + 8)
            has_signature = signature_size > 0 and signature_offset + signature_size <= len(binary)
        offset += size
    require(build is not None and build['platform'] == 2, 'Mach-O must target iOS device, not simulator/macOS')
    require(build['minimumOS'] == '27.0.0', 'Mach-O deployment target differs from plist')
    icon_name = plist['CFBundleIconFile'] + '.png'
    icon = archive.read(prefix + icon_name)
    require(icon[:8] == b'\x89PNG\r\n\x1a\n', 'icon is not PNG')
    require(struct.unpack_from('>II', icon, 16) == (1024, 1024), 'expected 1024x1024 icon')
    require(icon[25] == 2, 'icon must be opaque RGB')
    icon_catalog = None
    primary = plist.get('CFBundleIcons', {}).get('CFBundlePrimaryIcon')
    catalog_path = prefix + 'Assets.car'
    if primary is not None or catalog_path in names or args.expected_icon_catalog is not None:
        require(isinstance(primary, dict) and primary.get('CFBundleIconName') == 'AppIcon',
                'missing primary AppIcon catalog registration')
        require(primary.get('CFBundleIconFiles') == ['AppIcon60x60'], 'unexpected AppIcon fallback registration')
        fallback_path = prefix + 'AppIcon60x60@2x.png'
        require(catalog_path in names and fallback_path in names, 'compiled AppIcon catalog or fallback missing')
        fallback = archive.read(fallback_path)
        require(fallback[:8] == b'\x89PNG\r\n\x1a\n' and struct.unpack_from('>II', fallback, 16) == (120, 120),
                'unexpected SpringBoard fallback image')
        car = archive.read(catalog_path)
        if args.expected_icon_catalog is not None:
            require(car == args.expected_icon_catalog.read_bytes(), 'unrecognized AppIcon catalog contents')
        try:
            icon_catalog = inspect_app_icon(car, 'AppIcon')
        except (ValueError, KeyError, struct.error) as error:
            raise SystemExit(f'FAIL: invalid compiled AppIcon: {error}') from None
        icon_catalog['sha256'] = hashlib.sha256(car).hexdigest()
    if args.signed:
        require(prefix + 'embedded.mobileprovision' in names and has_signature, 'signed artifact missing profile/code signature')
    else:
        require(prefix + 'embedded.mobileprovision' not in names, 'unsigned artifact must not contain a provisioning profile')
    report = {
        'status': 'PASS', 'artifactKind': 'development-signed-ipa' if args.signed else 'unsigned-ipa-not-for-device-install',
        'bundleID': plist['CFBundleIdentifier'], 'version': plist['CFBundleShortVersionString'],
        'build': plist['CFBundleVersion'], 'minimumOS': plist['MinimumOSVersion'],
        'deviceFamily': plist['UIDeviceFamily'], 'orientations': orientations,
        'machO': build, 'icon': icon_name, 'iconSHA256': hashlib.sha256(icon).hexdigest(),
        'archiveEntryCount': len(names), 'fileSharing': file_sharing,
        'sha256': hashlib.sha256(args.ipa.read_bytes()).hexdigest(),
        'signingAndDeviceInstall': 'signature-present-device-install-NOT_RUN' if args.signed else 'NOT_RUN'
    }
    if icon_catalog is not None:
        report['iconCatalog'] = icon_catalog
    print(json.dumps(report, ensure_ascii=False, indent=2))
