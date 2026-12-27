"""Exercise release policy without GitHub or release credentials."""
import unittest
from unittest.mock import patch

from plan import build_version, choose, previous_fork_tag
from release_notes import render


def release(tag, draft=False, prerelease=False):
    return {"tag_name": tag, "draft": draft, "prerelease": prerelease}


class ReleasePolicyTests(unittest.TestCase):
    def setUp(self):
        self.upstream = [release("v0.8.5"), release("v0.8.6")]
        self.fork = [release("v0.8.6-rev.1")]

    def test_skip_signed_preview_build_for_sparkle(self):
        self.assertEqual(build_version("v0.8.6", 4), "0.8.6.30004")
        self.assertEqual(build_version("v0.8.6", 5), "0.8.6.30006")
        self.assertEqual(build_version("v0.8.6", 6), "0.8.6.30007")
        self.assertEqual(build_version("v0.8.7", 1), "0.8.7.30001")
        self.assertEqual(build_version("v0.8.7", 5), "0.8.7.30005")

    def test_first_revision(self):
        self.assertEqual(choose(self.upstream, [], set(), False), ("v0.8.6", 1, "v0.8.6-rev.1"))

    def test_automatic_and_manual_revision(self):
        self.assertIsNone(choose(self.upstream, self.fork, set(), False))
        self.assertEqual(choose(self.upstream, self.fork, set(), True), ("v0.8.6", 2, "v0.8.6-rev.2"))

    def test_upstream_release_resets_revision(self):
        self.upstream += [release("v0.8.7"), release("v0.9.0", prerelease=True)]
        self.assertEqual(choose(self.upstream, self.fork, set(), False), ("v0.8.7", 1, "v0.8.7-rev.1"))

    def test_older_unreleased_parent_is_not_skipped(self):
        self.upstream += [release("v0.8.8"), release("v0.8.7")]
        self.assertEqual(choose(self.upstream, self.fork, set(), False), ("v0.8.7", 1, "v0.8.7-rev.1"))

    def test_retry_draft_and_reject_orphaned_tag(self):
        self.upstream.append(release("v0.8.7"))
        tag = "v0.8.7-rev.1"
        self.assertEqual(choose(self.upstream, self.fork + [release(tag, draft=True)], {tag}, False), ("v0.8.7", 1, tag))
        with self.assertRaises(ValueError):
            choose(self.upstream, self.fork, {tag}, False)

    def test_preceding_published_fork_revision(self):
        fork = self.fork + [release("v0.8.6-rev.2"), release("v0.8.6-rev.3", draft=True),
                            release("v0.8.7-rev.1", prerelease=True), release("v0.8.8-rev.1")]
        self.assertEqual(previous_fork_tag(fork, "v0.8.6-rev.3"), "v0.8.6-rev.2")
        self.assertEqual(previous_fork_tag(fork, "v0.8.7-rev.1"), "v0.8.6-rev.2")
        self.assertEqual(previous_fork_tag(fork, "v0.8.6-rev.1"), "")

    def test_tagged_notes_only_include_that_release(self):
        notes = "<!-- release: v0.8.6-rev.2 -->\n\n- Revision two fix.\n"
        rendered = render("v0.8.6-rev.2", "v0.8.6", "commit", "v0.8.6-rev.1", "parent", notes)
        self.assertIn("Revision two fix.", rendered)
        self.assertIn("compare/v0.8.6-rev.1...v0.8.6-rev.2", rendered)
        self.assertNotIn("<!-- release:", rendered)

    def test_new_upstream_release_uses_only_commits_since_previous_tag(self):
        old_notes = "<!-- release: v0.8.6-rev.2 -->\n\n- Previously published fix.\n"
        with patch("release_notes.subprocess.run") as ancestry, \
                patch("release_notes.subprocess.check_output", return_value="- New upstream update (abc123)\n") as log:
            rendered = render("v0.8.7-rev.1", "v0.8.7", "commit", "v0.8.6-rev.2", "parent", old_notes)
        ancestry.assert_called_once_with(["git", "merge-base", "--is-ancestor", "v0.8.6-rev.2", "commit"], check=True)
        log.assert_called_once_with(["git", "log", "--first-parent", "--format=- %s (%h)",
                                     "v0.8.6-rev.2..commit"], text=True)
        self.assertIn("New upstream update", rendered)
        self.assertNotIn("Previously published fix", rendered)


if __name__ == "__main__":
    unittest.main()
