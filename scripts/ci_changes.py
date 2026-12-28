#!/usr/bin/env python3
"""Plan PR jobs from the actual merge tree. Never used to select release artifacts."""

import json
import os
from pathlib import Path
import subprocess


PLATFORMS = {"android", "ios", "windows", "macos", "linux"}
FULL = PLATFORMS | {"format", "dart", "simulator"}
UI = {"android", "simulator"}
# Deliberately narrow. In particular, a Dart file may implement a native
# bridge or a database migration. Unknown paths need all platform checks.
UI_DIRS = (
    "lib/widgets/shelf/", "lib/widgets/home/", "lib/widgets/rank/",
    "lib/widgets/category/", "lib/widgets/search/", "lib/widgets/reader/",
)
UI_FILES = {
    "lib/widgets/audio/audio_subtitle_scroller.dart",
    "lib/widgets/audio/audio_subtitle_lines.dart",
    "lib/pages/reader/reader_page_selection_overlay.dart",
    "lib/pages/reader/reader_page_content.dart",
    "lib/pages/reader/reader_page_toc.dart",
    "lib/widgets/bookshelf_card.dart", "lib/pages/library_page.dart",
    "lib/pages/settings_page.dart", "lib/widgets/settings/settings_presentation.dart",
    "lib/models/shelf_view_state.dart", "lib/services/shelf_view_store.dart",
    "lib/services/classic_shelf_layout.dart", "lib/services/shelf_projection.dart",
}
# These widgets also exercise the Windows-only HEIF decoder.
WINDOWS_IMAGE_UI = {
    "lib/widgets/reader/heif_illustration_provider.dart",
    "lib/widgets/reader/reader_downloaded_illustration.dart",
    "lib/widgets/reader/reader_ideas_sheet.dart",
    "lib/widgets/reader/reader_illustration.dart",
    "lib/widgets/shelf/shelf_cover_image.dart",
}
DOC_DIRS = ("docs/", ".github/ISSUE_TEMPLATE/", ".github/pr-assets/", ".github/screenshots/")


def targets_for(path):
    if path.startswith(DOC_DIRS) or path in {"README.md", "CONTRIBUTING.md", "DEVELOPMENT.md"}:
        return set()
    if path.endswith(".md") and (path.startswith("lib/") or Path(path).parent == Path(".github")):
        return set()
    # Every code change retains analysis and the complete Flutter test suite.
    common = {"dart"}
    root, _, name = path.partition("/")
    if root in PLATFORMS and name:
        return common | {root}
    if path.startswith("packaging/arch/") or path == "LINUX.md":
        return common | {"linux"}
    if path.startswith("test/") and path.endswith(".dart"):
        # Real platform regressions (including Windows portable mode) need
        # their original runners. Only trim well-known widget/unit tests.
        if name in {
            "settings_player_layout_test.dart", "audio_inline_subtitle_test.dart",
            "reader_chapter_layout_test.dart", "reader_first_page_preview_test.dart",
            "reader_selection_overlay_test.dart", "reader_toc_test.dart",
        } or name.startswith(
            ("library_shelf_", "shelf_", "bookshelf_", "home_")
        ):
            return common
    if path.endswith(".dart"):
        if path.endswith(("_bridge.dart", "_channel.dart", "_ffi.dart")):
            return FULL
        if path.startswith((
            "lib/widgets/desktop_", "lib/pages/desktop_", "lib/widgets/reader/desktop_",
            "lib/pages/reader/reader_page_desktop",
        )):
            return common | {"windows", "macos", "linux"}
        if path == "lib/widgets/reader/reader_epub_surface.dart":
            return FULL
        if path in WINDOWS_IMAGE_UI:
            return common | UI | {"windows"}
        if path in UI_FILES or path.startswith(UI_DIRS + (
            "lib/pages/library_shelf_", "lib/pages/library_classic_",
        )):
            return common | UI
    return FULL


def plan(paths, labels=()):
    targets = {"format"}
    if not paths:
        return FULL.copy()
    for path in paths:
        targets.update(targets_for(path))
    for label in labels:
        label = label.casefold()
        if label == "ci:full":
            return FULL.copy()
        if label in {"ci:" + platform for platform in PLATFORMS}:
            targets.update(("dart", label[3:]))
    if "ios" in targets:
        targets.add("simulator")
    return targets


def changed_paths(pr):
    # HEAD is GitHub's synthetic merge. Both parents are in a depth-2
    # checkout. Comparing trees avoids path-filter limits and API pagination.
    base, head = pr["base"]["sha"], pr["head"]["sha"]
    parents = subprocess.check_output(
        ["git", "show", "-s", "--format=%P", "HEAD"], text=True
    ).split()
    if parents != [base, head]:
        return []
    raw = subprocess.check_output([
        "git", "diff", "--name-only", "--no-renames", "-z", base, "HEAD", "--"
    ])
    return [os.fsdecode(p) for p in raw.split(b"\0") if p]


def main():
    event = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text())
    pr = event.get("pull_request")
    paths = []
    if pr:
        try:
            paths = changed_paths(pr)
        except (KeyError, OSError, subprocess.CalledProcessError):
            print("::warning::Cannot verify merge diff. Selecting every platform.")
    labels = [item["name"] for item in pr["labels"]] if pr else []
    selected = plan(paths, labels)
    with open(os.environ["GITHUB_OUTPUT"], "a") as out:
        print("targets=" + json.dumps(sorted(selected)), file=out)
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as out:
        print("## PR 检查范围", file=out)
        print(os.environ["SCOPE_MODE"], file=out)
        print(f"\n比较路径数：{len(paths)}" if paths else "\n未取得可靠差异，执行全量检查。", file=out)
        print("\n| 检查 | 计划 |\n|---|---|", file=out)
        for target in sorted(FULL):
            print(f"| {target} | {'运行' if target in selected else '跳过'} |", file=out)


if __name__ == "__main__":
    main()
