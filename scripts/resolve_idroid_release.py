"""Resolve the official iDroid release tag, never its moving target_commitish."""
import json
import os
import re
import subprocess


def api(path):
    response = subprocess.check_output(
        ["gh", "api", f"repos/tiann/iDroid/{path}"], timeout=30
    )
    return json.loads(response)


def latest_release():
    release = api("releases/latest")
    if release["draft"] is not False or release["prerelease"] is not False:
        raise ValueError("not a stable release")
    tag = release["tag_name"]
    if not re.fullmatch(r"v?[0-9]+\.[0-9]+(?:\.[0-9]+)?", tag):
        raise ValueError("unexpected release tag")
    # Resolve even annotated tags to a commit. The release's target may be main.
    revision = api(f"commits/refs/tags/{tag}")["sha"]
    if not re.fullmatch("[0-9a-f]{40}", revision):
        raise ValueError("invalid release commit")
    return tag, revision


def main():
    try:
        tag, revision = latest_release()
    except (subprocess.SubprocessError, OSError, KeyError, TypeError, ValueError) as exc:
        print(f"::warning::iDroid release lookup failed ({type(exc).__name__}), using the verified pin")
        return
    print(f"iDroid release {tag} at {revision}")
    with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
        print(f"tag={tag}", f"revision={revision}", sep="\n", file=output)


if __name__ == "__main__":
    main()
