"""Exercise the source pin against local Git history, without network access."""
import pathlib
import subprocess
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parents[2] / 'scripts/prepare_idroid_source.sh'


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
