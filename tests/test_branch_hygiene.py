"""Regression tests for remote branch cleanup. No live remote is modified."""
import json
import unittest
from types import SimpleNamespace
from unittest.mock import call, patch

from scripts import report_branch_hygiene as hygiene


def pr(number, state, date):
    return hygiene.PullRequestInfo(
        number, "test", "url", "feature", "main", state,
        date if state == "MERGED" else None, date, False,
    )


def history_page(numbers, total, more=False):
    nodes = [
        {
            "number": n, "isCrossRepository": False, "title": "test", "url": "url",
            "headRefName": "feature" if n == 1 else f"other-{n}",
            "baseRefName": "main", "state": "CLOSED", "mergedAt": None,
            "closedAt": "2026-01-01T00:00:00Z", "isDraft": False,
        }
        for n in numbers
    ]
    return {"data": {"repository": {"pullRequests": {
        "totalCount": total, "nodes": nodes,
        "pageInfo": {"hasNextPage": more, "endCursor": "cursor" if more else None},
    }}}}


class BranchHygieneTests(unittest.TestCase):
    def classify(self, *prs):
        return hygiene.classify_branch(
            remote="origin", base="main", branch="feature", sha="abc123",
            committer_date="2026-01-01T00:00:00Z", stale_days=30,
            prs_by_head={"feature": list(prs)},
        )

    @patch.object(hygiene, "gh")
    def test_fork_merge_does_not_override_local_closed_pr(self, gh):
        page = history_page([1, 2], 2)
        fork = page["data"]["repository"]["pullRequests"]["nodes"][1]
        fork.update(isCrossRepository=True, headRefName="feature", state="MERGED",
                    mergedAt="2026-02-01T00:00:00Z", closedAt="2026-02-01T00:00:00Z")
        gh.return_value.stdout = json.dumps([page])
        prs = hygiene.fetch_pull_requests(repo="owner/repo")
        self.assertEqual([pr.number for pr in prs], [1])
        self.assertEqual(self.classify(*prs).classification, "review/closed-unmerged-pr")
        fork["isCrossRepository"] = None
        gh.return_value.stdout = json.dumps([page])
        with self.assertRaises(ValueError):
            hygiene.fetch_pull_requests(repo="owner/repo")

    @patch.object(hygiene, "fetch_remote_branches")
    @patch.object(hygiene, "gh")
    @patch.object(hygiene, "git")
    def test_closed_pr_older_than_latest_500_blocks_deletion(self, git, gh, branches):
        pages = [
            history_page(range(start, min(start + 100, 502)), 501, more=start < 501)
            for start in range(1, 502, 100)
        ]
        gh.side_effect = [
            SimpleNamespace(stdout=json.dumps(pages)),
            SimpleNamespace(stdout=""),
            SimpleNamespace(stdout="main\n"),
        ]
        branches.return_value = [("feature", "abc123", "2026-01-01T00:00:00Z")]
        git.return_value.returncode = 0  # Even a reachable tip must be retained.
        git.return_value.stdout = "git@github.com:owner/repo.git\n"
        report = hygiene.build_report(repo="owner/repo", remote="origin", base="main", stale_days=30)
        self.assertIn("--paginate", gh.call_args.args)
        self.assertEqual(report[0].classification, "review/closed-unmerged-pr")
        self.assertEqual(report[0].pr_number, 1)
        self.assertEqual(hygiene.delete_safe_branches(
            repo="owner/repo", remote="origin", statuses=report,
        ), [])
        git.assert_called_once_with("remote", "get-url", "--push", "--all", "origin")

    @patch.object(hygiene, "git")
    @patch.object(hygiene, "gh")
    @patch("sys.stderr")
    def test_incomplete_history_aborts_before_deletion(self, stderr, gh, git):
        for pages in (
            [],
            [history_page([2], 2)],
            [history_page([2], 1, more=True)],
            [history_page([2], 2, more=True), history_page([2], 2)],
            [history_page([1], 1, more=True), history_page([2], 2)],
            [dict(history_page([], 0), errors=[{"message": "partial data"}])],
            [{"data": {"repository": None}}],
        ):
            with self.subTest(pages=pages):
                gh.return_value.stdout = json.dumps(pages)
                self.assertEqual(hygiene.main(["--repo", "owner/repo", "--delete-merged"]), 1)
                git.assert_not_called()

    @patch.object(hygiene, "gh")
    def test_complete_empty_history_is_valid(self, gh):
        gh.return_value.stdout = json.dumps([history_page([], 0)])
        self.assertEqual(hygiene.fetch_pull_requests(repo="owner/repo"), [])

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

    @patch.object(hygiene, "gh")
    @patch.object(hygiene, "git")
    def test_missing_default_branch_aborts_before_push(self, git, gh):
        git.return_value.stdout = "git@github.com:owner/repo.git\n"
        gh.return_value.stdout = ""
        status = SimpleNamespace(action="delete", branch="feature", sha="abc123")
        with self.assertRaisesRegex(ValueError, "Missing default branch"):
            hygiene.delete_safe_branches(repo="owner/repo", remote="origin", statuses=[status])
        git.assert_called_once_with("remote", "get-url", "--push", "--all", "origin")

    @patch.object(hygiene, "git")
    def test_mismatched_remote_rejected(self, git):
        git.return_value.stdout = "https://github.com/other/repo.git\n"
        with self.assertRaises(ValueError):
            hygiene.delete_safe_branches(repo="owner/repo", remote="origin", statuses=[])


if __name__ == "__main__":
    unittest.main()
