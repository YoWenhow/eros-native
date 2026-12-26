"""Exercise release jobs with synthetic runner metadata, without network writes."""
import json
import os
from pathlib import Path
import tempfile
from unittest import TestCase, mock

import prepare_release as builder
import publish_release as publisher
import update_source as feed


class RepositoryIdentityTests(TestCase):
    def setUp(self):
        self.version, self.build, _ = builder.release_identity()
        self.tag = "build" + self.build
        self.filename = feed.filename_for(self.version, self.build)
        self.env = dict(GITHUB_ACTIONS="true", GITHUB_REPOSITORY_ID="1450887509",
                        GITHUB_REPOSITORY="YoWenhow/Ehako", GITHUB_EVENT_NAME="push",
                        GITHUB_REF="refs/tags/" + self.tag, RELEASE_BUILD=self.build,
                        RELEASE_VERSION=self.version, RELEASE_IPA=self.filename)
        self.dispatch = self.env | dict(GITHUB_EVENT_NAME="workflow_dispatch", GITHUB_REF="refs/heads/main")
        self.run = dict(status="completed", conclusion="failure", head_branch=self.tag, event="push",
                        path=".github/workflows/release.yml", head_sha="a" * 40,
                        head_repository={"full_name": "YoWenhow/Ehako", "id": 1450887509})

    def test_public_artifacts_must_not_include_development_identifiers(self):
        for value in (b"com.example.ehako", b"com.example.erosnative", b"XTL-01234567"):
            self.assertIsNotNone(builder.PRIVATE_DATA.search(value))
        self.assertIsNone(builder.PRIVATE_DATA.search(b"org.ehako.app"))

    def test_tag_build_and_publish(self):
        with mock.patch.dict(os.environ, self.env, clear=True), \
                mock.patch.object(publisher, "git", return_value=self.run["head_sha"]), \
                mock.patch.object(publisher, "publish") as publish:
            self.assertEqual(builder.release_identity()[:2], (self.version, self.build))
            publisher.main("fixture")
            publish.assert_called_once_with("fixture", self.version, self.build, self.run["head_sha"])
        self.assertEqual(feed.REPOSITORY, "https://github.com/YoWenhow/Ehako")
        self.assertEqual(feed.SOURCE_URL, "https://raw.githubusercontent.com/YoWenhow/Ehako/main/native/Distribution/source.json")

    def test_reject_invalid_runner_identity_before_side_effects(self):
        for key, value in [("GITHUB_REPOSITORY_ID", "5"), ("GITHUB_REPOSITORY", "other/Ehako"),
                           ("GITHUB_REPOSITORY", "YoWenhow/eros-native"), ("GITHUB_REF", "refs/tags/" + self.tag + "0")]:
            with self.subTest(key=key, value=value), mock.patch.object(publisher, "git") as git, \
                    mock.patch.object(publisher, "gh") as gh:
                with mock.patch.dict(os.environ, self.env | {key: value}, clear=True):
                    with self.assertRaises(ValueError):
                        builder.release_identity()
                    with self.assertRaises(ValueError):
                        publisher.main("fixture")
                with mock.patch.dict(os.environ, self.dispatch | {key: value}, clear=True):
                    with self.assertRaises(ValueError):
                        publisher.resume("fixture", "50")
                git.assert_not_called()
                gh.assert_not_called()

    def test_resume_rejects_unrelated_or_successful_run_before_fetch(self):
        for changes in [
            {"head_repository": {"id": 5, "full_name": "YoWenhow/Ehako"}},
            {"head_repository": {"id": 1450887509, "full_name": "other/Ehako"}},
            {"path": ".github/workflows/other.yml"}, {"conclusion": "success"}, {"event": "pull_request"},
        ]:
            with self.subTest(changes=changes), mock.patch.dict(os.environ, self.dispatch, clear=True), \
                    mock.patch.object(publisher, "gh", return_value=json.dumps(self.run | changes)), \
                    mock.patch.object(publisher, "git") as git:
                with self.assertRaises(ValueError):
                    publisher.resume("fixture", "50")
                git.assert_not_called()

    def test_resume_verified_artifact_from_new_repository(self):
        with tempfile.TemporaryDirectory() as temp, mock.patch.dict(os.environ, self.dispatch, clear=True), \
                mock.patch.object(publisher, "gh", return_value=json.dumps(self.run)) as gh, \
                mock.patch.object(publisher, "git") as git, mock.patch.object(publisher, "current_main"), \
                mock.patch.object(publisher, "publish") as publish:
            artifact = Path(temp)
            ipa = artifact / self.filename
            ipa.write_bytes(b"fixture")
            report = dict(status="PASS", build=self.build, version=self.version, sha256=feed.digest(ipa))
            (artifact / "verification.json").write_text(json.dumps(report))
            info = (builder.NATIVE / "Configuration/Info.plist").read_text()
            git.side_effect = [None, self.run["head_sha"], info] * 2
            publisher.resume(artifact, "50")
            self.assertEqual(gh.call_args_list, [
                mock.call("api", "repos/YoWenhow/Ehako/actions/runs/50"),
                mock.call("run", "download", "50", "--repo", "YoWenhow/Ehako",
                          "--name", f"Build{self.build}-unsigned-ipa", "--dir", str(artifact)),
            ])
            publish.assert_called_once_with(artifact, self.version, self.build, self.run["head_sha"])
            ipa.write_bytes(b"changed")
            with self.assertRaisesRegex(ValueError, "verification"):
                publisher.resume(artifact, "50")
            self.assertEqual(publish.call_count, 1)
