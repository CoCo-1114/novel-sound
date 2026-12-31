"""Exercise release selection, boot fallback and source pins without network access."""
import importlib.util
import os
import pathlib
import subprocess
import tempfile
import textwrap
import unittest
from unittest.mock import patch

SCRIPT = pathlib.Path(__file__).resolve().parents[2] / 'scripts/prepare_idroid_source.sh'
WORKFLOWS = SCRIPT.parents[1] / '.github/workflows'
SELECTOR = (WORKFLOWS / 'ios-idroid-version.yml').read_text()
SPEC = importlib.util.spec_from_file_location('resolve_idroid_release', SCRIPT.with_name('resolve_idroid_release.py'))
resolver = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(resolver)


class IdroidReleaseTests(unittest.TestCase):
    release = {'tag_name': 'v0.14.1', 'draft': False, 'prerelease': False, 'target_commitish': 'main'}

    def resolve(self, responses):
        with tempfile.TemporaryDirectory() as folder:
            output = pathlib.Path(folder) / 'output'
            output.touch()
            # Do not publish simulated failures as Actions workflow warnings.
            with (patch.dict(os.environ, GITHUB_OUTPUT=str(output)),
                  patch.object(resolver, 'api', side_effect=responses) as api,
                  patch('sys.stdout')):
                resolver.main()
            return output.read_text(), [call.args[0] for call in api.call_args_list]

    def test_resolve_release_tag_not_moving_target(self):
        revision = '1' * 40
        output, requests = self.resolve([self.release, {'sha': revision}])
        self.assertEqual(requests, ['releases/latest', 'commits/refs/tags/v0.14.1'])
        self.assertEqual(output, f'tag=v0.14.1\nrevision={revision}\n')

    def test_unavailable_or_untrusted_release_leaves_no_candidate(self):
        for responses in (
            [subprocess.TimeoutExpired('gh', 30)],
            [dict(self.release, draft=True)],
            [dict(self.release, prerelease=True)],
            [dict(self.release, tag_name='v0.14.1\nrevision=main')],
            [self.release, subprocess.CalledProcessError(1, 'gh')],
            [self.release, {'sha': 'main'}],
        ):
            with self.subTest(responses=responses):
                output, requests = self.resolve(responses)
                self.assertEqual(output, '')
                self.assertEqual(len(requests), len(responses))

    def test_actual_selection_step_after_boot_or_failure(self):
        script = textwrap.dedent(SELECTOR.split('id: select\n')[1].split('run: |\n')[1])
        fallback = 'f' * 40
        release = '1' * 40
        for candidate, outcome, expected in (
            (release, 'success', release),
            (release, 'failure', fallback),
            (release, 'skipped', fallback),
            ('', 'skipped', fallback),
            (fallback, 'skipped', fallback),
        ):
            with self.subTest(candidate=candidate, outcome=outcome), tempfile.TemporaryDirectory() as folder:
                env = dict(os.environ, VERIFIED_REVISION=fallback, RELEASE_REVISION=candidate,
                           RELEASE_TAG='v0.14.1', BOOT_RESULT=outcome,
                           GITHUB_OUTPUT='output', GITHUB_STEP_SUMMARY='summary')
                subprocess.run(['bash', '-c', script], env=env, cwd=folder, check=True, capture_output=True)
                self.assertEqual((pathlib.Path(folder) / 'output').read_text(), f'revision={expected}\n')
                self.assertIn(expected, (pathlib.Path(folder) / 'summary').read_text())

    def test_both_sdks_use_one_boot_decision_and_standalone_resolves_its_own(self):
        ios = (WORKFLOWS / 'ios.yml').read_text()
        builder = (WORKFLOWS / 'ios-idroid.yml').read_text()
        self.assertEqual(ios.count('uses: ./.github/workflows/ios-idroid-version.yml'), 1)
        for job in ('build-device', 'build-simulator'):
            section = ios.split(f'\n  {job}:\n')[1].split('\n\n')[0]
            self.assertIn('needs: idroid', section)
            self.assertIn('idroid_revision: ${{ needs.idroid.outputs.revision }}', section)
        self.assertIn("if: inputs.source_sha == ''", builder)
        self.assertIn('inputs.idroid_revision || needs.standalone-version.outputs.revision', builder)
        self.assertNotIn('continue-on-error', builder)
        self.assertIn('BOOT_RESULT: ${{ steps.boot.outcome }}', SELECTOR)
        self.assertNotIn('secrets.', SELECTOR)
        action = 'uses: owngoal-dev/xcodebuild-linux-action-arm64@'
        self.assertEqual(SELECTOR.split(action)[1].splitlines()[0], builder.split(action)[1].splitlines()[0])


class IdroidSourceTests(unittest.TestCase):
    def test_workflow_preseeds_the_same_directory_without_job_runner_context(self):
        workflow = SCRIPT.parents[1] / '.github/workflows/ios-idroid.yml'
        text = workflow.read_text()
        self.assertIn('IDROID_WORK_DIR: /tmp/idroid-work', text)
        self.assertIn('work-dir: ${{ env.IDROID_WORK_DIR }}', text)
        self.assertIn('prepare_idroid_source.sh "$IDROID_WORK_DIR" "$IDROID_REVISION"', text)
        self.assertLess(text.index('Pin iDroid kernel'), text.index('uses: owngoal-dev/'))

    def test_pin_survives_branch_movement_and_refuses_stale_worktree(self):
        with tempfile.TemporaryDirectory() as folder:
            root = pathlib.Path(folder)
            repo = root / 'upstream'
            repo.mkdir()
            def git(*args):
                return subprocess.check_output(['git', '-C', str(repo), *args], text=True).strip()
            git('init', '--quiet')
            git('config', 'user.name', 'Test')
            git('config', 'user.email', 'test@example.invalid')
            (repo / 'version').write_text('working')
            git('add', '.')
            git('commit', '--quiet', '-m', 'working')
            pinned = git('rev-parse', 'HEAD')
            (repo / 'version').write_text('moving-head')
            git('commit', '--quiet', '-am', 'move upstream')
            work = root / 'work'
            command = ['bash', str(SCRIPT), str(work), pinned, str(repo)]
            subprocess.run(command, check=True, capture_output=True)
            self.assertEqual((work / 'iDroid/version').read_text(), 'working')
            head = subprocess.check_output(['git', '-C', str(work / 'iDroid'), 'rev-parse', 'HEAD'], text=True).strip()
            self.assertEqual(head, pinned)
            self.assertNotEqual(subprocess.run(command, capture_output=True).returncode, 0)

    def test_unknown_commit_fails_instead_of_using_default_branch(self):
        with tempfile.TemporaryDirectory() as folder:
            root = pathlib.Path(folder)
            repo = root / 'upstream'
            subprocess.run(['git', 'init', '--quiet', str(repo)], check=True)
            result = subprocess.run(['bash', str(SCRIPT), str(root / 'work'), '0' * 40, str(repo)], capture_output=True)
            self.assertNotEqual(result.returncode, 0)

    def test_branch_names_are_not_accepted_as_pins(self):
        with tempfile.TemporaryDirectory() as folder:
            result = subprocess.run(['bash', str(SCRIPT), folder, 'main'], capture_output=True)
            self.assertEqual(result.returncode, 2)
            self.assertFalse((pathlib.Path(folder) / 'iDroid').exists())


if __name__ == '__main__':
    unittest.main()
