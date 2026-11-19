#!/usr/bin/env python3
"""Install pinned, unmodified fonts and licenses into the guest EXT4 tree.

Binary fonts stay in the build cache. Both downloads and extracted members are
verified against the reviewed lock before installation; builds fail closed.
"""
import base64
import hashlib
import json
import shutil
import subprocess
import zipfile

from targets import ROOT

CACHE = ROOT/'build'/'font-downloads'


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def fetch(resource):
    destination = CACHE/resource['cache']
    if destination.is_file() and sha256(destination) == resource['sha256']:
        return destination
    CACHE.mkdir(parents=True, exist_ok=True)
    temporary = destination.with_suffix(destination.suffix + '.download')
    subprocess.run(['curl', '-fLsS', '--retry', '2', '--connect-timeout', '15',
                    '--max-time', '180', resource['url'], '-o', str(temporary)], check=True)
    if resource.get('encoding') == 'github-blob':
        temporary.write_bytes(base64.b64decode(json.loads(temporary.read_text())['content']))
    if sha256(temporary) != resource['sha256']:
        temporary.unlink()
        raise ValueError('Font resource checksum mismatch: ' + resource['url'])
    temporary.replace(destination)
    return destination


def font_file(font):
    """Return a verified TTF for both the atlas generator and guest installer."""
    cached = CACHE/font['filename']
    if not cached.is_file() or sha256(cached) != font['sha256']:
        source = fetch(font['source'])
        if 'member' in font:
            if source.suffix == '.zip':
                with zipfile.ZipFile(source) as archive:
                    cached.write_bytes(archive.read(font['member']))
            else:
                # A fixed, reviewed member; never extract remote paths.
                with cached.open('wb') as stream:
                    subprocess.run(['7z', 'e', '-so', str(source), font['member']],
                                   check=True, stdout=stream)
        elif source != cached:
            shutil.copyfile(source, cached)
    if sha256(cached) != font['sha256']:
        raise ValueError('Extracted font checksum mismatch: ' + font['filename'])
    return cached


def install(root):
    lock = json.loads((ROOT/'assets'/'fonts'/'fonts.lock.json').read_text())
    directory = root/'usr'/'share'/'fonts'
    directory.mkdir(parents=True, exist_ok=True)
    entries = []
    for font in lock['fonts']:
        cached = font_file(font)
        shutil.copyfile(cached, directory/font['filename'])
        license_source = fetch(font['license'])
        license_name = font['family'].replace(' ', '-') + '-LICENSE.txt'
        shutil.copyfile(license_source, directory/license_name)
        entries.append({'family': font['family'], 'version': font['version'],
                        'path': '/usr/share/fonts/' + font['filename'],
                        'sha256': font['sha256'],
                        'license': '/usr/share/fonts/' + license_name,
                        'license_sha256': font['license']['sha256']})
    manifest = {'terminal': 'Sarasa Mono SC', 'early_console': 'ASCII 8x18 bitmap',
                'fonts': entries}
    (directory/'manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
    return manifest
