"""Regression tests for remote branch cleanup. No live remote is modified."""
import unittest
from types import SimpleNamespace
from unittest.mock import call, patch

from scripts import report_branch_hygiene as hygiene


def pr(number, state, date):
    return hygiene.PullRequestInfo(
        number, "test", "url", "feature", "main", state,
        date if state == "MERGED" else None, date, False,
    )


class BranchHygieneTests(unittest.TestCase):
    def classify(self, *prs):
        return hygiene.classify_branch(
            remote="origin", base="main", branch="feature", sha="abc123",
            committer_date="2026-01-01T00:00:00Z", stale_days=30,
            prs_by_head={"feature": list(prs)},
        )

    @patch.object(hygiene, "git")
    def test_old_merge_does_not_authorize_new_tip(self, git):
        git.return_value.returncode = 1
        status = self.classify(pr(1, "MERGED", "2026-01-01"))
        self.assertEqual(status.action, "review")
        git.assert_called_once_with(
            "merge-base", "--is-ancestor", "abc123", "refs/remotes/origin/main", check=False,
        )

    def test_later_closed_pr_overrides_old_merge(self):
        status = self.classify(pr(1, "MERGED", "2026-01-01"), pr(2, "CLOSED", "2026-02-01"))
        self.assertEqual(status.action, "review")

    @patch.object(hygiene, "gh")
    @patch.object(hygiene, "git")
    def test_only_audited_tip_can_be_deleted(self, git, gh):
        git.return_value.returncode = 0
        git.return_value.stdout = "git@github.com:owner/repo.git\n"
        gh.side_effect = [SimpleNamespace(stdout="stack-base\nold-pr\n"), SimpleNamespace(stdout="trunk\n")]
        status = self.classify(pr(1, "MERGED", "2026-01-01"))
        protected = [SimpleNamespace(branch=b, action="delete") for b in ("stack-base", "old-pr", "trunk")]
        deleted = hygiene.delete_safe_branches(repo="owner/repo", remote="origin", statuses=[status, *protected])
        self.assertEqual(deleted, ["feature"])
        self.assertEqual(git.call_args, call(
            "push", "--force-with-lease=refs/heads/feature:abc123", "--", "origin", ":refs/heads/feature",
        ))

    @patch.object(hygiene, "git")
    def test_mismatched_remote_rejected(self, git):
        git.return_value.stdout = "https://github.com/other/repo.git\n"
        with self.assertRaises(ValueError):
            hygiene.delete_safe_branches(repo="owner/repo", remote="origin", statuses=[])


if __name__ == "__main__":
    unittest.main()
