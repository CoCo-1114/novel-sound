"""Stateful GitHub release/refs simulator. Never contacts a live repository."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from scripts import publish_release as publisher
from scripts.android_update_metadata import check_apk_size

OLD, NEW = 'a' * 40, 'b' * 40


class LookupTest(unittest.TestCase):
    @patch.dict(os.environ, GITHUB_REPOSITORY='fixture/repo')
    @patch('subprocess.run')
    def test_only_explicit_404_is_absent(self, run):
        for error in ('gh: HTTP 500', 'gh: Forbidden (HTTP 403)', 'network unavailable'):
            run.return_value = subprocess.CompletedProcess(['gh'], 1, '', error)
            with self.assertRaises(subprocess.CalledProcessError), patch('builtins.print'):
                publisher.api('releases/tags/preview', optional=True)
        run.return_value = subprocess.CompletedProcess(['gh'], 1, '', 'gh: Not Found (HTTP 404)')
        self.assertIsNone(publisher.api('releases/tags/preview', optional=True))
        run.return_value = subprocess.CompletedProcess(['gh'], 0, 'null', '')
        with self.assertRaises(ValueError):
            publisher.api('releases/tags/preview', optional=True)


class ReleaseTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.addCleanup(os.chdir, os.getcwd())
        os.chdir(directory.name)
        self.ref = OLD
        self.formal = NEW
        self.status = 'ahead'
        self.old = dict(id=1, prerelease=True, draft=False, tag_name='preview',
                        assets=[dict(id=3, name='portable.zip.signed')])
        self.new = {}
        self.faults = set()
        self.files = {}
        for mock in (patch.dict(os.environ, GITHUB_RUN_ID='123', GITHUB_RUN_ATTEMPT='1',
                                RELEASE_TITLE='fixture', BASE_VERSION='1.0.9',
                                ANDROID_SHA=NEW, ANDROID_RUN='123'),
                     patch.object(publisher, 'api', self.api), patch('builtins.print'),
                     patch.object(publisher, 'upload', self.upload),
                     patch.object(subprocess, 'check_output', side_effect=lambda args, **kw: OLD if args[1] == 'rev-list' else ''),
                     patch.object(subprocess, 'run', self.push), patch.object(publisher.time, 'sleep')):
            mock.start()
            self.addCleanup(mock.stop)
        Path('out').mkdir()
        for abi in ('arm64-v8a', 'armeabi-v7a'):
            name = f'app-{abi}-release.apk'
            self.files[name] = dict(size=42, sha256=hashlib.sha256(bytes(42)).hexdigest())
            Path('out', name).write_bytes(bytes(42))
            Path('android-code-' + abi).write_text('123')

    def upload(self, endpoint, name):
        self.assertEqual(endpoint, 'releases/2')
        digest = hashlib.sha256(bytes(42)).hexdigest()
        self.new['assets'].append(dict(name=name, state='uploaded', size=42,
                                  digest='sha256:' + ('b' * 64 if 'digest' in self.faults else digest)))

    def push(self, args, **kwargs):
        self.assertIn('--force-with-lease=refs/tags/preview:' + self.ref, args)
        target = args[-1].split(':')[0]
        if 'push' in self.faults or ('rollback' in self.faults and target == OLD):
            raise subprocess.CalledProcessError(1, 'git')
        self.ref = target

    def api(self, path, method='GET', data=None, *, optional=False):
        if 'api down' in self.faults or ('outage' in self.faults and self.old.get('draft')):
            raise subprocess.CalledProcessError(1, 'gh')
        if path.startswith('releases?'):
            return [r.copy() for r in (self.old, self.new) if r]
        if path == 'git/refs' and method == 'POST':
            self.assertIsNone(self.ref)
            self.ref = data['sha']
            return {}
        if path == 'git/ref/tags/preview':
            return dict(object=dict(type='commit', sha=self.ref)) if self.ref else None
        if path == 'releases/tags/preview':
            if 'lookup' in self.faults:
                raise subprocess.CalledProcessError(1, 'gh')
            return next((r for r in (self.old, self.new) if r and not r['draft']
                         and r['tag_name'] == 'preview'), None)
        if path.startswith('compare/'):
            return {'status': self.status}
        if path == 'releases/generate-notes':
            return {'body': '## Changes'}
        if path == 'releases':
            self.new.update(data, id=2, assets=[])
            return self.new
        if path.startswith('commits/'):
            return {'sha': self.formal}
        release = {'releases/2': self.new, 'releases/1': self.old}[path]
        if method == 'DELETE':
            release.clear()
        if method == 'PATCH':
            if release is self.new and 'publish' in self.faults:
                raise subprocess.CalledProcessError(1, 'gh')
            release.update(data)
            if release is self.new and not data['draft']:
                if 'moved at patch' in self.faults:
                    self.formal = OLD
                if 'missing after patch' in self.faults:
                    release['assets'].pop()
                if 'unreadable' in self.faults:
                    self.faults.add('api down')
            if not data['draft'] and data['tag_name'] == 'preview' and not self.ref:
                self.ref = data['target_commitish']
            if release is self.new and 'lost response' in self.faults:
                raise subprocess.CalledProcessError(1, 'gh')
        return release

    def stage(self, tag='preview'):
        if tag == 'preview':
            publisher.prepare(NEW)
        self.marker = publisher.generate('1.0.9', tag, NEW, '123')
        Path('notes.md').write_text(self.marker)
        Path('out/VALIDATION.md').write_text(self.marker)
        publisher.stage(tag, NEW, self.files, self.marker)
        self.assertTrue(self.new['draft'])

    def publish(self, tag='preview'):
        publisher.publish(tag, NEW, self.files, self.marker)

    def test_swap_and_windows_transfer_boundary(self):
        self.stage()
        self.publish()
        self.assertEqual(self.ref, NEW)
        self.assertFalse(self.new['draft'])
        self.assertEqual(self.old['assets'][0]['id'], 3)
        publisher.finish()
        self.assertFalse(self.old)

    def test_failed_upload_verification_preserves_preview(self):
        self.faults.add('digest')
        with self.assertRaises(ValueError):
            self.stage()
        self.assertFalse(self.old['draft'])
        self.assertFalse(self.new)

    def test_incomplete_metadata(self):
        self.stage()
        meta = json.loads(self.marker.split(' ', 2)[2][:-4])
        for key in ('tag', 'version', 'revision', 'run', 'parents', 'assets'):
            incomplete = {k: v for k, v in meta.items() if k != key}
            with self.assertRaisesRegex(ValueError, 'V2 metadata'):
                publisher.stage('preview', NEW, self.files,
                                '<!-- fqapp-android-v2 ' + json.dumps(incomplete) + ' -->')

    def test_stale_or_unrelated(self):
        for self.status in ('behind', 'diverged'):
            with self.assertRaises(ValueError):
                publisher.prepare(NEW)
        self.assertEqual(self.ref, OLD)

    def test_lookup_error_is_not_first_release(self):
        self.faults.add('lookup')
        with self.assertRaises(subprocess.CalledProcessError):
            publisher.prepare(NEW)
        self.assertEqual(self.ref, OLD)

    def test_first_publish_failure_does_not_push(self):
        self.ref = None
        self.old.clear()
        self.stage()
        self.faults.add('publish')
        with self.assertRaises(subprocess.CalledProcessError):
            self.publish()
        self.assertIsNone(self.ref)

    def test_changed_release(self):
        self.stage()
        self.old['id'] = 8
        with self.assertRaises(ValueError):
            self.publish()
        self.assertFalse(self.new)

    def test_failed_push_needs_no_second_push(self):
        self.stage()
        self.faults.add('push')
        with self.assertRaises(subprocess.CalledProcessError):
            self.publish()
        self.assertFalse(self.old['draft'])
        self.assertEqual(self.ref, OLD)

    def test_rollback_preserves_approval(self):
        self.stage()
        self.faults.add('publish')
        with self.assertRaises(subprocess.CalledProcessError):
            self.publish()
        self.assertFalse(self.old['draft'])
        self.assertEqual(self.ref, OLD)
        self.assertEqual(self.old['assets'][0]['id'], 3)

    def interrupted(self):
        with self.assertRaises(subprocess.CalledProcessError):
            self.publish()
        self.assertTrue(self.old['draft'])
        self.faults.clear()
        publisher.prepare(NEW)
        self.assertEqual(self.ref, OLD)
        self.assertFalse(self.old['draft'])
        self.assertFalse(self.new)

    def test_resume_after_outage(self):
        self.stage()
        self.faults.add('outage')
        self.interrupted()

    def test_resume_after_rollback_failure(self):
        self.stage()
        self.faults.update(('publish', 'rollback'))
        self.interrupted()

    def test_lost_publish_response(self):
        self.stage()
        self.faults.add('lost response')
        self.publish()
        self.assertFalse(self.new['draft'])
        self.assertEqual(self.ref, NEW)

    def test_unclaimed_stage_is_retained(self):
        self.stage()
        publisher.prepare(NEW)
        self.assertTrue(self.new['draft'])
        self.assertFalse(self.old['draft'])

    def test_interrupted_finish(self):
        self.stage()
        self.publish()
        publisher.prepare(NEW)
        self.assertFalse(self.old)
        self.assertFalse(self.new['draft'])

    def test_recovery_keeps_backup_if_asset_changed(self):
        self.stage()
        self.publish()
        self.new['assets'].pop()
        with self.assertRaises(ValueError):
            publisher.prepare(NEW)
        self.assertTrue(self.old['draft'])

    def test_windows_optional_assets_do_not_block_cleanup(self):
        self.stage()
        self.publish()
        self.new['assets'].append(dict(name='fqapp-windows-portable-v1.0.9.zip', size=12,
                                       state='uploaded'))
        publisher.finish()
        self.assertFalse(self.old)

    def test_partial_inventory(self):
        self.stage()
        self.new['assets'].pop()
        with self.assertRaises(ValueError):
            self.publish()
        self.assertFalse(self.old['draft'])

    def test_moved_formal_tag(self):
        self.stage('v1.0.9')
        self.formal = OLD
        with self.assertRaises(ValueError):
            self.publish('v1.0.9')
        self.assertFalse(self.new)

    def test_formal(self):
        self.stage('v1.0.9')
        self.publish('v1.0.9')
        self.assertFalse(self.new['draft'])
        self.assertFalse(self.new['prerelease'])
        self.assertIn('## Changes', self.new['body'])

    def test_apk_boundary(self):
        limit = 512 * 1024 * 1024
        for size in (limit, limit - 1):
            check_apk_size(size)
        for size in (0, limit + 1):
            with self.assertRaises(ValueError):
                check_apk_size(size)

    def test_non_apk_digest(self):
        self.files['windows.zip'] = dict(size=42, sha256='c' * 64)
        with self.assertRaises(ValueError):
            self.stage()
        self.assertFalse(self.old['draft'])

    def test_post_publish_formal_move(self):
        self.stage('v1.0.9')
        self.faults.add('moved at patch')
        with self.assertRaises(ValueError):
            self.publish('v1.0.9')
        self.assertTrue(self.new['draft'])

    def test_formal_asset_lost(self):
        self.stage('v1.0.9')
        self.faults.add('missing after patch')
        with self.assertRaises(ValueError):
            self.publish('v1.0.9')
        self.assertTrue(self.new['draft'])

    def test_formal_unknown_visibility(self):
        self.stage('v1.0.9')
        self.faults.add('unreadable')
        with self.assertRaises(subprocess.CalledProcessError):
            self.publish('v1.0.9')
        self.assertFalse(self.new['draft'])

    def test_restore_missing_tag_requires_confirmation(self):
        self.stage()
        self.faults.update(('publish', 'rollback'))
        with self.assertRaises(subprocess.CalledProcessError):
            self.publish()
        self.faults.clear()
        self.ref = None
        with self.assertRaisesRegex(ValueError, 'Missing preview tag'):
            publisher.recover_pending()
        self.assertIsNone(self.ref)
        publisher.recover_pending(allow_create=True)
        self.assertEqual(self.ref, OLD)
        self.assertFalse(self.old['draft'])

    def windows_swap(self):
        self.old['assets'] = [dict(name='fqapp-windows-portable-v1.0.9.zip' + ext,
                                  digest='sha256:' + 'a' * 64, state='uploaded', size=42)
                              for ext in ('', '.signed')]
        self.stage()
        self.publish()

    def test_windows_missing_on_recovery(self):
        self.windows_swap()
        publisher.recover_pending()
        self.assertTrue(self.old['tag_name'].startswith('fqapp-review-'))
        self.assertEqual(len(self.old['assets']), 2)

    def test_windows_feed_lost_after_claim(self):
        self.windows_swap()
        self.old['assets'].pop()
        self.new['assets'].extend(self.old['assets'])
        publisher.finish()
        self.assertTrue(self.old['tag_name'].startswith('fqapp-review-'))

    def test_windows_transfer_confirmed(self):
        self.windows_swap()
        self.new['assets'].extend(self.old['assets'])
        publisher.finish()
        self.assertFalse(self.old)
