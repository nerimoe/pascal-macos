#!/usr/bin/env python3
"""Run on macOS with a real bundle: python3 test_nvk_runtime_install.py BUNDLE."""
import contextlib
import hashlib
import io
import json
from pathlib import Path
import runpy
import sys
import tempfile
from unittest.mock import patch
import os


def main():
    bundle = Path(sys.argv[1]).resolve()
    installer = runpy.run_path(str(Path(__file__).resolve().parents[2] /
                                  'userland/mesa/scripts/install-nvk-runtime.py'))
    install = installer['main']
    names = installer['LIBRARIES']
    manifest = json.loads((bundle/'manifest.json').read_text())
    digest = lambda p: hashlib.sha256(p.read_bytes()).hexdigest()
    with tempfile.TemporaryDirectory(prefix='nvk-install-check-') as tmp:
        root = Path(tmp).resolve()
        def old_target(label, metadata=False):
            target = root/label
            target.mkdir()
            for name in names:
                (target/name).write_bytes(('old '+name).encode())
            if metadata:
                (target/'nvk-runtime').mkdir()
                (target/'nvk-runtime/manifest.json').write_text('{"old":true}\n')
            return target
        def snapshot(target):
            return {str(p.relative_to(target)): p.read_bytes()
                    for p in target.rglob('*') if p.is_file()}
        replace = os.replace
        for label, metadata, fail_name in [('dependency-failure',False,'libz.1.dylib'),
                                            ('interrupted-publish',False,'libz.1.dylib'),
                                            ('metadata-failure',True,'nvk-runtime')]:
            target = old_target(label,metadata)
            before = snapshot(target)
            failed = False
            def fail_once(source,dest):
                nonlocal failed
                if not failed and Path(source).name == fail_name and Path(dest).parent == target:
                    failed = True
                    if label == 'interrupted-publish':
                        replace(source,dest)
                        raise KeyboardInterrupt('injected publication interruption')
                    raise OSError('injected publication failure')
                return replace(source,dest)
            try:
                with patch('os.replace',side_effect=fail_once):
                    install([str(bundle),str(target),str(root/(label+'-backup'))])
            except (OSError, KeyboardInterrupt) as e:
                assert str(e) in ('injected publication failure','injected publication interruption')
            else:
                raise AssertionError('injected failure did not occur')
            assert failed and snapshot(target)==before
            print('PASS complete rollback after '+label)
        target = old_target('success')
        backup = root/'success-backup'
        before = snapshot(target)
        install([str(bundle),str(target),str(backup)])
        assert all(digest(target/name)==manifest[name]['bundled_sha256'] for name in names)
        assert all((backup/name).read_bytes()==before[name] for name in names)
        assert (target/'nvk-runtime/licenses/libzlib/LICENSE').is_file()
        def rejected(source,dest,bak):
            with contextlib.redirect_stderr(io.StringIO()):
                try:
                    install([str(source),str(dest),str(bak)])
                except SystemExit as e:
                    assert e.code==2
                else:
                    raise AssertionError('invalid installation accepted')
        installed = snapshot(target)
        rejected(bundle,target,backup)
        rejected(bundle,target,target/'overlap')
        assert snapshot(target)==installed
        bad = root/'bad-bundle'
        bad.mkdir()
        for name in names:
            (bad/name).symlink_to(bundle/name)
        altered = json.loads((bundle/'manifest.json').read_text())
        altered[names[0]]['bundled_sha256']='0'*64
        (bad/'manifest.json').write_text(json.dumps(altered))
        rejected(bad,target,root/'bad-backup')
        assert not (root/'bad-backup').exists() and snapshot(target)==installed
        print('PASS checked install, exact backups, license preservation and invalid-input rejection')


if __name__=='__main__':
    main()
