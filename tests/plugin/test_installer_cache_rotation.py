"""Exercise the installer's actual Darwin cache publication without live caches."""
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest


SOURCE = Path(__file__).resolve().parents[2] / 'tools/install/install-nvmtl.sh'
code = SOURCE.read_text().split("<<'PY_CACHE'\n", 1)[1].split('\nPY_CACHE', 1)[0]
scope = {}
if sys.platform == 'darwin':
    exec(code.rsplit('\nrotate_caches(', 1)[0], scope)


@unittest.skipUnless(sys.platform == 'darwin', 'requires Darwin directory publication APIs')
class CacheRotation(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name) / 'live'
        self.backup = Path(self.temp.name) / 'backup'
        self.root.mkdir()
        self.backup.mkdir()
        for name in ('aircache', 'spvcache'):
            path = self.root / name
            path.mkdir()
            path.chmod(0o775)
            (path / 'shader').write_bytes(b'original ' + name.encode())

    def rotate(self):
        scope['rotate_caches'](self.root, self.backup)

    def test_publication_preserves_data_permissions_acl_and_xattrs(self):
        path = self.root / 'aircache'
        subprocess.run(['xattr', '-w', 'com.neri.cache-test', 'kept', str(path)], check=True)
        subprocess.run(['chmod', '+a', 'everyone allow readattr', str(path)], check=True)
        before_acl = subprocess.check_output(['ls', '-lde', str(path)], text=True).splitlines()[1:]
        before = {p.name: p.stat() for p in self.root.iterdir()}
        self.rotate()
        for name, old in before.items():
            live, saved = self.root / name, self.backup / name
            self.assertEqual(list(live.iterdir()), [])
            self.assertEqual((saved / 'shader').read_bytes(), b'original ' + name.encode())
            new = live.stat()
            self.assertEqual((new.st_uid, new.st_gid, stat.S_IMODE(new.st_mode)),
                             (old.st_uid, old.st_gid, stat.S_IMODE(old.st_mode)))
        self.assertEqual(subprocess.check_output(['xattr', '-p', 'com.neri.cache-test', str(path)]), b'kept\n')
        self.assertEqual(subprocess.check_output(['ls', '-lde', str(path)], text=True).splitlines()[1:], before_acl)

    def test_second_swap_failure_restores_first(self):
        original = scope['swap']
        calls = []

        def fail_second(a, b):
            calls.append(a.name)
            if len(calls) == 2:
                raise OSError(5, 'injected second swap failure')
            original(a, b)

        scope['swap'] = fail_second
        try:
            with self.assertRaisesRegex(OSError, 'injected'):
                self.rotate()
        finally:
            scope['swap'] = original
        self.assertEqual(calls, ['aircache', 'spvcache', 'aircache'])
        for name in ('aircache', 'spvcache'):
            self.assertEqual((self.root / name / 'shader').read_bytes(), b'original ' + name.encode())

    def test_symlink_is_rejected_before_either_cache_changes(self):
        path = self.root / 'spvcache'
        path.rename(self.root / 'real-spvcache')
        path.symlink_to(self.root / 'real-spvcache')
        with self.assertRaisesRegex(RuntimeError, 'unsafe'):
            self.rotate()
        self.assertTrue((self.root / 'aircache/shader').exists())
        self.assertEqual(list(self.backup.iterdir()), [])

    def test_existing_backup_is_never_overwritten(self):
        (self.backup / 'spvcache').mkdir()
        (self.backup / 'spvcache/keep').write_bytes(b'keep')
        with self.assertRaisesRegex(RuntimeError, 'unsafe'):
            self.rotate()
        self.assertEqual((self.backup / 'spvcache/keep').read_bytes(), b'keep')
        self.assertTrue((self.root / 'aircache/shader').exists())

    def test_absent_caches_need_no_publication(self):
        other = self.root / 'absent'
        other.mkdir()
        scope['rotate_caches'](other, self.backup)
        self.assertEqual(list(self.backup.iterdir()), [])

    @unittest.skipUnless(os.geteuid() == 0, 'ownership change requires root')
    def test_other_owner_is_preserved(self):
        import pwd
        nobody = pwd.getpwnam('nobody')
        os.chown(self.root / 'aircache', nobody.pw_uid, nobody.pw_gid)
        self.rotate()
        for path in (self.root / 'aircache', self.backup / 'aircache'):
            info = path.stat()
            self.assertEqual((info.st_uid, info.st_gid), (nobody.pw_uid, nobody.pw_gid))


if __name__ == '__main__':
    unittest.main()
