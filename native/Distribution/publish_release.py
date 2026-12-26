#!/usr/bin/env python3
"""Publish audited artifacts, then update the public GitHub sideload source."""
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import plistlib
import re
from shutil import copyfileobj
import subprocess
import sys
from tempfile import TemporaryDirectory
import time
from urllib.error import URLError
from urllib.request import urlopen

from update_source import (BUILD_PATTERN, REPO, REPO_ID, VERSION_PATTERN, asset_url,
                           digest, filename_for, require)

SOURCE = Path("native/Distribution/source.json")
FEED_TOOL = SOURCE.with_name("update_source.py")


def gh(*args):
    return subprocess.check_output(["gh", *args], text=True)


def git(*args, cwd=None):
    return subprocess.check_output(["git", *args], cwd=cwd, text=True).strip()


def find_release(tag):
    pages = json.loads(gh("api", "--paginate", "--slurp", "-H", "Cache-Control: no-cache",
                          f"repos/{REPO}/releases?per_page=100"))
    matches = [release for page in pages for release in page if release["tag_name"] == tag]
    require(len(matches) <= 1, f"Multiple Releases found for {tag}")
    return matches[0] if matches else None


def release_by_id(release_id):
    return json.loads(gh("api", "-H", "Cache-Control: no-cache", f"repos/{REPO}/releases/{release_id}"))


def wait_for_release(read, ready, error):
    for attempt in range(6):
        release = read()
        if release is not None and ready(release):
            return release
        if attempt < 5:
            time.sleep(2 ** attempt)
    raise ValueError(error)


def preview_release(release, build):
    # GitHub may assign untagged download URLs to draft assets.
    return release | {
        "draft": False,
        "html_url": f"https://github.com/{REPO}/releases/tag/build{build}",
        "published_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "assets": [asset | {"browser_download_url": asset_url(build, asset["name"])} for asset in release["assets"]],
    }


def verify_assets(release, files, build, allow_missing=False):
    assets = {asset["name"]: asset for asset in release["assets"]}
    require(len(assets) == len(release["assets"]), "Release has duplicate assets")
    require(set(assets) <= {path.name for path in files}, "Release contains unexpected assets")
    missing = []
    for path in files:
        if path.name not in assets:
            missing.append(path)
            continue
        asset = assets[path.name]
        require(asset["size"] == path.stat().st_size and asset["digest"] == "sha256:" + digest(path),
                f"Existing asset is different from the verified artifact: {path.name}")
        if not release["draft"]:
            require(asset["browser_download_url"] == asset_url(build, path.name), "Unexpected asset URL")
    require(allow_missing or not missing, "Release assets are incomplete")
    return missing


def verify_draft_downloads(release, files, out):
    assets = {asset["name"]: asset["id"] for asset in release["assets"]}
    for path in files:
        with (out / path.name).open("wb") as downloaded:
            subprocess.run(["gh", "api", "-H", "Accept: application/octet-stream",
                            f"repos/{REPO}/releases/assets/{assets[path.name]}"],
                           stdout=downloaded, check=True)
        require(digest(out / path.name) == digest(path), f"Draft download verification failed: {path.name}")


def verify_downloads(files, build, out):
    # Public URLs are used without credentials. Retry while the Release propagates.
    for path in files:
        url = asset_url(build, path.name)
        for attempt in range(5):
            try:
                with urlopen(url, timeout=60) as response, (out / path.name).open("wb") as downloaded:
                    copyfileobj(response, downloaded)
                break
            except URLError:
                if attempt == 4:
                    raise
                time.sleep(2 ** attempt)
        require((out / path.name).stat().st_size == path.stat().st_size and
                digest(out / path.name) == digest(path), f"Public download verification failed: {path.name}")


def current_main(commit):
    git("fetch", "--no-tags", "origin", "main")
    main = git("rev-parse", "FETCH_HEAD")
    git("merge-base", "--is-ancestor", commit, main)
    return main


def update_source(tree, metadata, files, write):
    updater = [sys.executable, "-B", str(FEED_TOOL.resolve()), "--source", str(tree / SOURCE),
               "--release", str(metadata), *(str(path) for path in files)]
    subprocess.run(updater + (["--write"] if write else []), check=True)


def push_source(commit, metadata, files, build, temp):
    for attempt in range(3):
        main = current_main(commit)
        tree = temp / f"main-{attempt}"
        git("worktree", "add", "--detach", str(tree), main)
        try:
            update_source(tree, metadata, files, write=True)
            update_source(tree, metadata, files, write=False)
            if not git("status", "--porcelain", "--", str(SOURCE), cwd=tree):
                return main
            git("add", "--", str(SOURCE), cwd=tree)
            next_commit = git(
                "-c", "user.name=github-actions[bot]",
                "-c", "user.email=41898282+github-actions[bot]@users.noreply.github.com",
                "commit", "-m", f"Update sideload source to Build{build}", cwd=tree,
            )
            print(next_commit, flush=True)
            try:
                git("-c", "credential.helper=",
                    "-c", "credential.https://github.com.helper=!gh auth git-credential",
                    "push", "origin", "HEAD:refs/heads/main", cwd=tree)
                return git("rev-parse", "HEAD", cwd=tree)
            except subprocess.CalledProcessError:
                if attempt == 2 or current_main(commit) == main:
                    raise
        finally:
            git("worktree", "remove", "--force", str(tree))
    raise RuntimeError("Could not update the sideload source after concurrent changes")


def main(artifact):
    version, build = os.environ["RELEASE_VERSION"], os.environ["RELEASE_BUILD"]
    require(re.fullmatch(VERSION_PATTERN, version) and re.fullmatch(BUILD_PATTERN, build), "Invalid release identity")
    tag = f"build{build}"
    require(os.environ.get("GITHUB_REPOSITORY_ID") == REPO_ID and os.environ.get("GITHUB_REPOSITORY") == REPO and
            os.environ.get("GITHUB_EVENT_NAME") == "push" and os.environ.get("GITHUB_REF") == f"refs/tags/{tag}",
            "Publishing requires the matching public Build tag")
    require(os.environ["RELEASE_IPA"] == filename_for(version, build), "Artifact filename and release identity disagree")
    publish(artifact, version, build, git("rev-parse", "HEAD"))


def resume(artifact, run_id):
    require(os.environ.get("GITHUB_REPOSITORY_ID") == REPO_ID and os.environ.get("GITHUB_REPOSITORY") == REPO
            and os.environ.get("GITHUB_EVENT_NAME") == "workflow_dispatch"
            and os.environ.get("GITHUB_REF") == "refs/heads/main" and re.fullmatch(BUILD_PATTERN, run_id),
            "Resuming requires an Actions run ID dispatched from public main")
    run = json.loads(gh("api", f"repos/{REPO}/actions/runs/{run_id}"))
    tag = run["head_branch"]
    require(run["status"] == "completed" and run["conclusion"] == "failure"
            and run["path"] == ".github/workflows/release.yml" and run["event"] == "push"
            and run["head_repository"]["full_name"] == REPO and str(run["head_repository"]["id"]) == REPO_ID
            and isinstance(tag, str) and re.fullmatch(rf"build{BUILD_PATTERN}", tag),
            "Run is not a failed public release tag workflow")
    git("fetch", "--no-tags", "origin", f"refs/tags/{tag}")
    commit = git("rev-parse", "FETCH_HEAD^{}")
    require(commit == run["head_sha"], "The tag must still point to the source of the original build")
    current_main(commit)
    info = plistlib.loads(git("show", f"{commit}:native/Configuration/Info.plist").encode())
    version, build = info["CFBundleShortVersionString"], info["CFBundleVersion"]
    require(re.fullmatch(VERSION_PATTERN, version) and re.fullmatch(BUILD_PATTERN, build)
            and tag == f"build{build}", "Tag and source version differ")

    artifact.mkdir(parents=True, exist_ok=True)
    gh("run", "download", run_id, "--repo", REPO, "--name", f"Build{build}-unsigned-ipa", "--dir", str(artifact))
    report = json.loads((artifact / "verification.json").read_text(encoding="utf-8"))
    require(report["status"] == "PASS" and report["build"] == build and report["version"] == version
            and report["sha256"] == digest(artifact / filename_for(version, build)),
            "The original Actions artifact did not pass build verification")
    publish(artifact, version, build, commit)


def publish(artifact, version, build, commit):
    tag, title = f"build{build}", f"{version} (Build{build})"
    name = filename_for(version, build)
    ipa, sums, notes = (artifact / path for path in [name, "SHA256SUMS", "release-notes.md"])
    files = (ipa, sums)
    require(sums.read_text(encoding="utf-8") == f"{digest(ipa)}  {name}\n", "Artifact checksum mismatch")
    notes_text = notes.read_text(encoding="utf-8").rstrip()
    require(notes_text.startswith("## 更新内容\n\n"), "Unexpected release notes")
    current_main(commit)

    release = find_release(tag)
    if release is None:
        gh("release", "create", tag, "--repo", REPO, "--verify-tag", "--draft",
           "--title", title, "--notes-file", str(notes))
        release = wait_for_release(lambda: find_release(tag), lambda _: True, "Created draft is not visible")
    require(release and release["name"] == title and not release["prerelease"] and
            (release["body"] or "").rstrip() == notes_text,
            "Existing Release metadata does not match the verified release")
    if release["draft"]:
        missing = verify_assets(release, files, build, allow_missing=True)
        if missing:
            gh("release", "upload", tag, *(str(path) for path in missing), "--repo", REPO)
            release_id = release["id"]
            expected_names = {path.name for path in files}
            release = wait_for_release(lambda: release_by_id(release_id),
                                       lambda item: expected_names <= {
                                           asset["name"] for asset in item["assets"] if asset["state"] == "uploaded"
                                       }, "Uploaded draft assets are not visible")
    verify_assets(release, files, build)

    with TemporaryDirectory(prefix="public-release-") as directory:
        temp = Path(directory)
        metadata = temp / "release.json"
        if release["draft"]:
            draft_download = temp / "draft"
            draft_download.mkdir()
            verify_draft_downloads(release, files, draft_download)
            # Use the current feed and the draft asset metadata to validate compatibility before publishing.
            main = current_main(commit)
            staged = temp / "preview"
            (staged / SOURCE).parent.mkdir(parents=True)
            (staged / SOURCE).write_text(git("show", f"{main}:{SOURCE.as_posix()}") + "\n", encoding="utf-8")
            preview = preview_release(release, build)
            metadata.write_text(json.dumps(preview), encoding="utf-8")
            update_source(staged, metadata, files, write=True)
            latest_build = json.loads((staged / SOURCE).read_text(encoding="utf-8"))["apps"][0]["versions"][0]["buildVersion"]
            gh("release", "edit", tag, "--repo", REPO, "--draft=false",
               "--latest" if latest_build == build else "--latest=false")
            release_id = release["id"]
            release = wait_for_release(
                lambda: release_by_id(release_id),
                lambda item: not item["draft"] and item["html_url"] == preview["html_url"] and
                all(asset["browser_download_url"] == asset_url(build, asset["name"]) for asset in item["assets"]),
                "Published release and its download addresses are not visible",
            )

        require(release and not release["draft"] and not release["prerelease"], "Release is not published")
        verify_assets(release, files, build)
        public = temp / "downloads"
        public.mkdir()
        verify_downloads(files, build, public)
        metadata.write_text(json.dumps(release), encoding="utf-8")
        source_commit = push_source(commit, metadata, tuple(public / path.name for path in files), build, temp)

    summary = (
        f"- [Release {title}]({release['html_url']})\n"
        f"- [Sideload source](https://github.com/{REPO}/blob/{source_commit}/{SOURCE.as_posix()})\n"
        f"- IPA SHA-256 `{digest(ipa)}`\n"
    )
    print(summary)
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with Path(os.environ["GITHUB_STEP_SUMMARY"]).open("a", encoding="utf-8") as stream:
            stream.write(summary)


if __name__ == "__main__":
    artifact = Path(sys.argv[1]).resolve()
    if run_id := os.environ.get("RELEASE_RESUME_RUN"):
        resume(artifact, run_id)
    else:
        main(artifact)
