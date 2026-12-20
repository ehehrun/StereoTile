"""Resolve the selected Git tag and validate StereoTile's Xcode release metadata."""

import os
import re
import subprocess
import uuid


def git(*args):
    return subprocess.check_output(["git", *args], encoding="utf-8")


def version_changes(changelog, version):
    lines = changelog.splitlines()
    heading = f"## {version}"
    if lines.count(heading) != 1:
        raise SystemExit(f"CHANGELOG.md must contain exactly one '{heading}' section.")
    start = lines.index(heading) + 1
    end = next((i for i in range(start, len(lines)) if lines[i].startswith("## ")), len(lines))
    changes = "\n".join(lines[start:end]).strip()
    if not re.search(r"^- \S", changes, flags=re.MULTILINE):
        raise SystemExit(f"CHANGELOG.md must list at least one change for {version}.")
    return changes


def main():
    manual = os.environ["GITHUB_EVENT_NAME"] == "workflow_dispatch"
    tag = os.environ["INPUT_TAG"] if manual else os.environ["GITHUB_REF_NAME"]
    channel = os.environ["INPUT_CHANNEL"] if manual else "stable"
    if channel not in ("stable", "nightly"):
        raise SystemExit("Select stable or nightly.")

    number = r"(?:0|[1-9][0-9]*)"
    version_pattern = rf"{number}\.{number}\.{number}"
    if tag:
        match = re.fullmatch(rf"v{version_pattern}(?:-nightly\.([1-9][0-9]*))?", tag)
        if not match:
            raise SystemExit("Expected vMAJOR.MINOR.PATCH or vMAJOR.MINOR.PATCH-nightly.BUILD.")
        tag_channel = "nightly" if match[1] else "stable"
        if manual and channel != tag_channel:
            raise SystemExit(f"{tag} does not match the selected channel {channel}.")
        channel = tag_channel

    ref = f"refs/tags/{tag}" if tag else "HEAD"
    sha = git("rev-parse", "--verify", f"{ref}^{{commit}}").strip()
    if not manual and sha != git("rev-parse", "HEAD").strip():
        raise SystemExit("The pushed tag no longer points to the checked-out commit.")

    project = git("show", f"{sha}:StereoTile.xcodeproj/project.pbxproj")

    def setting(name, pattern):
        values = set(re.findall(rf"^\s*{name}\s*=\s*([^;]+);", project, re.MULTILINE))
        if len(values) != 1:
            raise SystemExit(f"Expected a single {name} value across Xcode configurations.")
        value = values.pop()
        if not re.fullmatch(pattern, value):
            raise SystemExit(f"Invalid {name} in the Xcode project.")
        return value

    version = setting("MARKETING_VERSION", version_pattern)
    build = setting("CURRENT_PROJECT_VERSION", r"[1-9][0-9]*")
    expected = f"v{version}-nightly.{build}" if channel == "nightly" else f"v{version}"
    if tag and tag != expected:
        raise SystemExit(f"Tag {tag} does not match the Xcode project. Expected {expected}.")

    local_release = False
    if not manual and git("cat-file", "-t", ref).strip() == "tag":
        annotation = git("cat-file", "tag", ref).partition("\n\n")[2]
        local_release = f"StereoTile-Local-Build: {sha}" in annotation.splitlines()

    changes = version_changes(git("show", f"{sha}:CHANGELOG.md"), version) if tag else ""
    with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
        output.write(f"sha={sha}\nversion={version}\nbuild={build}\ntag={tag}\nchannel={channel}\n")
        output.write(f"local_release={str(local_release).lower()}\n")
        delimiter = uuid.uuid4().hex
        output.write(f"changes<<{delimiter}\n{changes}\n{delimiter}\n")
    print(f"StereoTile {version} ({build}) · {channel.title()} · {sha}")
    if local_release:
        print("Local release tag detected. Skipping cloud builds and publishing.")


if __name__ == "__main__":
    main()
