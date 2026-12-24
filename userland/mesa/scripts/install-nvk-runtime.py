#!/usr/bin/env python3
"""Update an existing NVK directory from a checked runtime bundle, keeping a backup."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile


LIBRARIES = ('libc++.1.dylib', 'libSPIRV-Tools.dylib', 'libz.1.dylib',
             'libvulkan_nouveau.dylib')
NAMES = LIBRARIES + ('nvk-runtime',)


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def command(*args):
    return subprocess.check_output(args, text=True, stderr=subprocess.STDOUT)


def copy(source, dest):
    if source.is_dir():
        shutil.copytree(source, dest)
    else:
        shutil.copyfile(source, dest)
        dest.chmod(source.stat().st_mode & 0o777)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('bundle', type=Path)
    parser.add_argument('target', type=Path)
    parser.add_argument('backup', type=Path, help='new backup directory')
    args = parser.parse_args(argv)
    bundle, target, backup = (p.resolve() for p in (args.bundle, args.target, args.backup))
    if not target.is_dir() or not (target / LIBRARIES[-1]).is_file():
        parser.error('target must contain an existing NVK installation')
    if backup.exists() or backup.is_relative_to(target) or backup.is_relative_to(bundle):
        parser.error('backup must be a new directory outside the target and bundle')
    manifest = json.loads((bundle / 'manifest.json').read_text())
    if set(manifest) != set(LIBRARIES):
        parser.error('unexpected runtime library set')
    for name in LIBRARIES:
        source = bundle / name
        if sha(source) != manifest[name]['bundled_sha256']:
            parser.error(f'bundle hash mismatch: {name}')
        command('codesign', '--verify', '--strict', str(source))
        if command('lipo', '-archs', str(source)).strip() != 'x86_64':
            parser.error(f'expected x86_64: {name}')
        if 'cmd LC_RPATH' in command('otool', '-l', str(source)):
            parser.error(f'bundle still has LC_RPATH: {name}')
        identity = command('otool', '-D', str(source)).splitlines()[1].strip()
        for line in command('otool', '-L', str(source)).splitlines()[1:]:
            dep = line.strip().split(' (compatibility version ', 1)[0]
            if dep != identity and not dep.startswith(('/usr/lib/', '/System/Library/')) and \
                    dep not in ['@loader_path/' + n for n in LIBRARIES]:
                parser.error(f'nonlocal dependency: {name}: {dep}')
        if name != LIBRARIES[-1]:
            expected_package = {'libc++.1.dylib': 'libcxx', 'libSPIRV-Tools.dylib': 'spirv-tools',
                                'libz.1.dylib': 'libzlib'}[name]
            if manifest[name].get('package', {}).get('name') != expected_package or not any(
                    p.is_file() for p in (bundle / 'licenses' / expected_package).rglob('*')):
                parser.error(f'missing dependency package/license: {name}')
    for name in LIBRARIES:
        if (target / name).exists() and not (target / name).is_file():
            parser.error(f'target is not a file: {name}')
    if (target / 'nvk-runtime').exists() and not (target / 'nvk-runtime/manifest.json').is_file():
        parser.error('unrecognized existing nvk-runtime metadata')
    # Prepare every replacement and backup before the first installed file changes.
    backup.mkdir(parents=True)
    existed = {name: (target / name).exists() for name in NAMES}
    for name in NAMES:
        if existed[name]:
            copy(target / name, backup / name)
    (backup / 'state.json').write_text(json.dumps(existed, indent=2) + '\n')
    with tempfile.TemporaryDirectory(prefix='.nvk-install-', dir=target) as tmp:
        stage = Path(tmp)
        for name in LIBRARIES:
            copy(bundle / name, stage / name)
            if sha(stage / name) != manifest[name]['bundled_sha256']:
                raise RuntimeError(f'source changed during staging: {name}')
        metadata = stage / 'nvk-runtime'
        metadata.mkdir()
        shutil.copyfile(bundle / 'manifest.json', metadata / 'manifest.json')
        shutil.copytree(bundle / 'licenses', metadata / 'licenses')
        if os.geteuid() == 0:
            owner = target.stat()
            for path in stage.rglob('*'):
                os.chown(path, owner.st_uid, owner.st_gid)
        changed = []
        try:
            # Dependencies first; publish the NVK library only when all three exist.
            for name in LIBRARIES:
                changed.append(name)
                os.replace(stage / name, target / name)
            changed.append('nvk-runtime')
            if existed['nvk-runtime']:
                os.replace(target / 'nvk-runtime', stage / 'old-metadata')
            os.replace(metadata, target / 'nvk-runtime')
        except BaseException:
            # Undo completed changes; leave the backup available for diagnosis.
            for name in reversed(changed):
                if existed[name]:
                    copy(backup / name, stage / ('restore-' + name))
                    if (target / name).is_dir():
                        shutil.rmtree(target / name)
                    os.replace(stage / ('restore-' + name), target / name)
                elif (target / name).is_dir():
                    shutil.rmtree(target / name)
                else:
                    (target / name).unlink(missing_ok=True)
            raise
    print(f'Installed {target}; rollback files: {backup}')


if __name__ == '__main__':
    main()
