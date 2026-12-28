import importlib.util
from pathlib import Path
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[2] / "scripts/ci_changes.py"
SPEC = importlib.util.spec_from_file_location("ci_changes", SCRIPT)
ci = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(ci)


class ScopeTest(unittest.TestCase):
    def test_docs_and_bundled_files(self):
        self.assertEqual(ci.plan(["README.md", "docs/help.md"]), {"format"})
        self.assertIn("linux", ci.plan(["LINUX.md"]))
        for path in ("LICENSE", "assets/config/config.json", "assets/licenses/wenku8/PORTING.md",
                     "assets/shaders/page.frag", "pubspec.lock", "lib/main.dart",
                     "lib/services/shelf_store.dart", "native/core.rs",
                     ".github/workflows/ios.yml", "unknown"):
            self.assertEqual(ci.plan([path]), ci.FULL, path)
        self.assertEqual(ci.plan([]), ci.FULL)

    def test_unbundled_docs(self):
        for path in ("DEVELOPMENT.md", ".github/PR-CI.md", ".github/issue-521-validation.md",
                     "lib/widgets/reader/PORTING.md"):
            self.assertEqual(ci.plan([path]), {"format"}, path)

    def test_windows_image_widgets(self):
        for name in ("reader/heif_illustration_provider", "reader/reader_illustration",
                     "reader/reader_downloaded_illustration", "reader/reader_ideas_sheet",
                     "shelf/shelf_cover_image"):
            self.assertEqual(ci.plan([f"lib/widgets/{name}.dart"]),
                             {"format", "dart", "android", "simulator", "windows"}, name)
        for name in ("new_bridge", "desktop_new_bridge", "new_channel", "new_ffi"):
            self.assertEqual(ci.plan([f"lib/widgets/reader/{name}.dart"]), ci.FULL)

    def test_base_edits_and_concurrency(self):
        workflow = (SCRIPT.parents[1] / ".github/workflows/pr-ci.yml").read_text()
        self.assertIn("edited", workflow.split("merge_group:")[0])
        self.assertIn("github.event.action != 'edited' || github.event.changes.base.ref.from", workflow)
        self.assertIn("github.event.action == 'edited' && !github.event.changes.base.ref.from", workflow)
        self.assertIn("github.run_id || github.event.pull_request.number", workflow)

    def test_ui_and_mixed_paths(self):
        ui = [
            "lib/pages/library_shelf_folders.dart", "lib/widgets/shelf/cover.dart",
            "test/library_shelf_groups_test.dart", "test/settings_player_layout_test.dart",
        ]
        self.assertEqual(ci.plan(ui), {"format", "dart", "android", "simulator"})
        self.assertEqual(ci.plan(ui + ["windows/runner/main.cpp"]),
                         ci.plan(ui) | {"windows"})
        self.assertEqual(ci.plan(ui + ["pubspec.yaml"]), ci.FULL)
        self.assertEqual(ci.plan(["lib/widgets/desktop_video_chrome.dart"]),
                         {"format", "dart", "windows", "linux", "macos"})
        self.assertEqual(ci.plan(["test/shelf_grid_test.dart"]), {"format", "dart"})

    def test_nested_widget_exceptions(self):
        self.assertEqual(ci.plan(["lib/widgets/reader/desktop_reader_top_bar.dart"]),
                         {"format", "dart", "windows", "linux", "macos"})
        self.assertEqual(ci.plan(["lib/widgets/reader/reader_epub_surface.dart"]), ci.FULL)
        self.assertEqual(ci.plan(["lib/widgets/audio/audio_subtitle_scroller.dart",
                                  "test/audio_inline_subtitle_test.dart"]),
                         {"format", "dart", "android", "simulator"})

    def test_platform_labels_are_additive(self):
        for platform in ci.PLATFORMS:
            paths = [platform + "/src/file"]
            expected = {"format", "dart", platform}
            if platform == "ios":
                expected.add("simulator")
            self.assertEqual(ci.plan(paths), expected)
            self.assertEqual(ci.plan(["README.md"], ["ci:" + platform]), expected)
            self.assertEqual(ci.plan(paths, ["ci:skip", "ci:android"]), expected | {"android"})
        self.assertEqual(ci.plan(["README.md"], ["ci:full"]), ci.FULL)
        self.assertEqual(ci.plan(["README.md"], ["CI:Full"]), ci.FULL)

    @patch.object(ci.subprocess, "check_output")
    def test_renames_both_sides_and_unverified_merge(self, run):
        pr = {"base": {"sha": "a"}, "head": {"sha": "b"}}
        run.side_effect = ["a b\n", b"ios/old\0docs/new\nname\0", "a c\n"]
        self.assertEqual(ci.changed_paths(pr), ["ios/old", "docs/new\nname"])
        self.assertIn("--no-renames", run.call_args.args[0])
        self.assertEqual(ci.plan(ci.changed_paths(pr)), ci.FULL)
