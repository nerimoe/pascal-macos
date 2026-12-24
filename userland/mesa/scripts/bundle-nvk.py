#!/usr/bin/env python3
"""Stage the current macOS NVK and its three conda runtime libraries together."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import tempfile


def command(*args):
    return subprocess.check_output(args, text=True, stderr=subprocess.STDOUT)


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def dependencies(path):
    identity = command('otool', '-D', str(path)).splitlines()[1].strip()
    return [line.strip().split(' (compatibility version ', 1)[0]
            for line in command('otool', '-L', str(path)).splitlines()[1:]
            if line.strip().split(' (compatibility version ', 1)[0] != identity]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('nvk', type=Path)
    parser.add_argument('conda_prefix', type=Path)
    parser.add_argument('output', type=Path, help='new directory; never an installed bundle')
    args = parser.parse_args()
    output = args.output.absolute()
    if output.exists():
        parser.error('output already exists')
    prefix = args.conda_prefix.resolve()
    sources = {'libvulkan_nouveau.dylib': args.nvk.resolve()}
    packages = {'libSPIRV-Tools.dylib': 'spirv-tools', 'libz.1.dylib': 'libzlib',
                'libc++.1.dylib': 'libcxx'}
    sources.update({name: (prefix / 'lib' / name).resolve() for name in packages})
    links, licenses, manifest = {}, {}, {}
    # Validate the complete dependency set and license inputs before writing anything.
    for name, source in sources.items():
        if not source.is_file() or command('lipo', '-archs', str(source)).strip() != 'x86_64':
            parser.error(f'expected an x86_64 dylib: {source}')
        links[name] = {}
        for dep in dependencies(source):
            if dep.startswith(('/usr/lib/', '/System/Library/')):
                continue
            target = Path(dep).name
            if target not in sources or not (dep == '@rpath/' + target or
                    Path(dep).is_absolute() and Path(dep).resolve() == sources[target]):
                parser.error(f'unexpected runtime dependency: {source}: {dep}')
            links[name][dep] = '@loader_path/' + target
        manifest[name] = {'source': str(source), 'source_sha256': sha(source)}
        if name in packages:
            records = list((prefix / 'conda-meta').glob(packages[name] + '-*.json'))
            records = [json.loads(p.read_text()) for p in records]
            records = [r for r in records if r['name'] == packages[name]]
            if len(records) != 1:
                parser.error(f'expected one conda package record: {packages[name]}')
            record = records[0]
            directory = Path(record['link']['source']) / 'info/licenses'
            if not directory.is_dir() or not any(directory.iterdir()):
                # Restored build environments omit conda's package cache.
                vendor = Path(__file__).resolve().parents[1] / 'licenses'
                catalog = json.loads((vendor / 'manifest.json').read_text())
                entry = catalog.get(packages[name], {})
                if any(entry.get(k) != record[k] for k in ('name', 'version', 'build')) or \
                        entry.get('source_sha256') != manifest[name]['source_sha256']:
                    parser.error(f'no matching bundled dependency licenses: {source}')
                directory = vendor / packages[name]
                files = {str(p.relative_to(directory)): sha(p)
                         for p in directory.rglob('*') if p.is_file()}
                if not files or files != entry['files']:
                    parser.error(f'bundled license hashes do not match: {directory}')
            licenses[name] = directory
            manifest[name]['package'] = {k: record[k] for k in ('name', 'version', 'build')}
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='.nvk-bundle-', dir=output.parent) as tmp:
        stage = Path(tmp) / 'bundle'
        stage.mkdir()
        for name, source in sources.items():
            dest = stage / name
            shutil.copyfile(source, dest)
            dest.chmod(0o755)
            command('install_name_tool', '-id', '@rpath/' + name, str(dest))
            for old, new in links[name].items():
                command('install_name_tool', '-change', old, new, str(dest))
            rpaths = re.findall(r'cmd LC_RPATH\s+cmdsize \d+\s+path (.+) \(offset \d+\)',
                                command('otool', '-l', str(dest)))
            for rpath in rpaths:
                command('install_name_tool', '-delete_rpath', rpath, str(dest))
            command('codesign', '--force', '--sign', '-', str(dest))
            command('codesign', '--verify', '--strict', str(dest))
            if any(not d.startswith(('/usr/lib/', '/System/Library/', '@loader_path/'))
                   for d in dependencies(dest)):
                raise RuntimeError(f'nonlocal dependency remains: {dest}')
            if name in licenses:
                shutil.copytree(licenses[name], stage / 'licenses' / packages[name])
            manifest[name]['bundled_sha256'] = sha(dest)
        for name, source in sources.items():
            if sha(source) != manifest[name]['source_sha256']:
                raise RuntimeError(f'source changed during packaging: {source}')
        (stage / 'manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
        if output.exists():
            raise FileExistsError(output)
        stage.rename(output)
    print(output)


if __name__ == '__main__':
    main()
