"""Exercise release policy without GitHub or release credentials."""
import unittest

from plan import choose


def release(tag, draft=False, prerelease=False):
    return {"tag_name": tag, "draft": draft, "prerelease": prerelease}


class ReleasePolicyTests(unittest.TestCase):
    def setUp(self):
        self.upstream = [release("v0.8.5"), release("v0.8.6")]
        self.fork = [release("v0.8.6-rev.1")]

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


if __name__ == "__main__":
    unittest.main()
