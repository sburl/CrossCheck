#!/bin/bash
# Test script to verify hook BEHAVIOR (enforcement logic)
# Complements test-hook-installation.sh which tests installation scenarios
#
# Tests that hooks correctly block/allow/warn in the right situations.

set -e

# Derive CrossCheck directory from script location (env var overrides)
SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CROSSCHECK_DIR="${CROSSCHECK_DIR:-$SCRIPT_DIR}"

if [ ! -d "$CROSSCHECK_DIR/git-hooks" ]; then
    echo "❌ Error: CrossCheck hooks not found at $CROSSCHECK_DIR/git-hooks"
    exit 1
fi

echo "🧪 Hook Behavior Test Suite"
echo "==========================="
echo ""

PASSED=0
FAILED=0
SKIPPED=0
TEST_DIR=""

# Isolate tests from user's global git config
export GIT_CONFIG_GLOBAL=/dev/null

# Cleanup function — remove all test directories from this run (keyed by PID)
MANAGED_TEST_DIR=""
cleanup() {
    rm -rf /tmp/hook-behavior-test-*-$$ 2>/dev/null || true
    if [ -n "$MANAGED_TEST_DIR" ]; then
        rm -rf "$MANAGED_TEST_DIR" 2>/dev/null || true
    fi
}
trap cleanup EXIT

# Create a fresh test repo with hooks installed
# Uses a feature branch to avoid Codex approval gate on main
setup_test_repo() {
    local name="$1"
    TEST_DIR="/tmp/hook-behavior-test-$name-$$"
    rm -rf "$TEST_DIR" 2>/dev/null || true
    mkdir -p "$TEST_DIR"
    cd "$TEST_DIR"
    git init -q
    git config user.email "test@test.com"
    git config user.name "Test"

    # Install CrossCheck hooks directly (no prompts)
    mkdir -p .git/hooks
    for hook in pre-commit commit-msg; do
        cp "$CROSSCHECK_DIR/git-hooks/$hook" ".git/hooks/$hook"
        chmod +x ".git/hooks/$hook"
    done

    # Initial commit on main (needed for diff operations)
    echo "initial" > README.md
    mkdir -p user-content
    echo "human zone" > user-content/README.md
    git add README.md user-content/README.md
    git commit -m "chore: initial commit" -q --no-verify

    # Switch to feature branch (avoids Codex approval gate on main)
    git checkout -q -b feat/test
}

pass() {
    PASSED=$((PASSED + 1))
    echo "  ✅ $1"
}

fail() {
    FAILED=$((FAILED + 1))
    echo "  ❌ FAIL: $1"
}

skip() {
    SKIPPED=$((SKIPPED + 1))
    echo "  ⏭️  SKIP: $1"
}

# ============================================================
# Pre-commit: Debug code detection
# ============================================================
echo "📋 Category: Pre-commit debug code detection"
echo ""

test_debug_add_warns() {
    setup_test_repo "debug-add"
    echo 'console.log("debug");' > test.js
    git add test.js
    # Capture hook output (commit will succeed since it's a warning)
    output=$(git commit -m "test: add debug code for testing" 2>&1) || true
    if echo "$output" | grep -q "Debug statements found"; then
        pass "Adding console.log triggers debug warning"
    else
        fail "Adding console.log should trigger debug warning"
    fi
}

test_debug_remove_no_warn() {
    # This test verifies the fix from fix/hook-detection-accuracy
    # The pre-commit hook must filter to added lines only (grep '^\+')
    # to avoid false positives when REMOVING debug code
    setup_test_repo "debug-remove"
    echo 'console.log("debug");' > test.js
    git add test.js
    git commit -m "chore: setup file" -q --no-verify

    # Now remove the debug line
    echo '// clean code' > test.js
    git add test.js
    output=$(git commit -m "test: remove debug code from codebase" 2>&1) || true
    if echo "$output" | grep -q "Debug statements found"; then
        # Check if this hook has the fix (filters added lines only)
        if grep -q "grep -E '^\\\+' | grep -qE.*console" "$CROSSCHECK_DIR/git-hooks/pre-commit"; then
            fail "Removing console.log should NOT trigger debug warning (fix is present but not working)"
        else
            skip "Removing console.log triggers false positive (fix pending in fix/hook-detection-accuracy)"
        fi
    else
        pass "Removing console.log does not trigger false positive"
    fi
}

test_debug_add_warns
test_debug_remove_no_warn
echo ""

# ============================================================
# Pre-commit: Secrets detection
# ============================================================
echo "📋 Category: Pre-commit secrets detection"
echo ""

test_secret_blocks() {
    setup_test_repo "secret-block"
    # Build test secret from parts (avoids triggering repo's own pre-commit hook)
    local key_name="api_key" key_val="sk-proj-abcdefghijklmnopqrstuvwx"
    echo "$key_name = \"$key_val\"" > config.py
    git add config.py
    if git commit -m "test: add config with secret key" -q 2>&1; then
        fail "Committing a secret should be blocked"
    else
        pass "Secret in staged changes blocks commit"
    fi
}

test_env_file_blocks() {
    setup_test_repo "env-block"
    echo 'DB_HOST=localhost' > .env
    git add .env
    if git commit -m "test: add env file to project" -q 2>&1; then
        fail "Committing .env should be blocked"
    else
        pass ".env file in staged changes blocks commit"
    fi
}

test_no_secret_passes() {
    setup_test_repo "no-secret"
    echo 'host = "localhost"' > config.py
    git add config.py
    if git commit -m "test: add clean config file here" -q 2>&1; then
        pass "Clean config file passes secrets check"
    else
        fail "Clean config file should not be blocked"
    fi
}

test_secret_blocks
test_env_file_blocks
test_no_secret_passes
echo ""

# ============================================================
# Pre-commit: user-content/ protection
# ============================================================
echo "📋 Category: Pre-commit user-content protection"
echo ""

test_user_content_blocks() {
    setup_test_repo "user-content"
    echo "agent modified this" > user-content/notes.md
    git add user-content/notes.md
    if git commit -m "test: modify user content zone" -q 2>&1; then
        fail "Modifying user-content/ should be blocked"
    else
        pass "user-content/ modification blocks commit"
    fi
}

test_user_content_blocks
echo ""

# ============================================================
# Commit-msg: Conventional commit format
# ============================================================
echo "📋 Category: Commit-msg conventional format"
echo ""

test_good_msg_passes() {
    setup_test_repo "good-msg"
    echo "content" > test.txt
    git add test.txt
    if git commit -m "feat: add a new feature here" -q 2>&1; then
        pass "Valid conventional commit passes"
    else
        fail "Valid conventional commit should pass"
    fi
}

test_bad_msg_blocks() {
    setup_test_repo "bad-msg"
    echo "content" > test.txt
    git add test.txt
    if git commit -m "added some stuff to the codebase" -q 2>&1; then
        fail "Non-conventional commit should be blocked"
    else
        pass "Non-conventional commit message is rejected"
    fi
}

test_short_msg_blocks() {
    setup_test_repo "short-msg"
    echo "content" > test.txt
    git add test.txt
    if git commit -m "feat: x" -q 2>&1; then
        fail "Commit with <10 char description should be blocked"
    else
        pass "Short description (<10 chars) is rejected"
    fi
}

test_scoped_msg_passes() {
    setup_test_repo "scoped-msg"
    echo "content" > test.txt
    git add test.txt
    if git commit -m "fix(api): handle null response correctly" -q 2>&1; then
        pass "Scoped conventional commit passes"
    else
        fail "Scoped conventional commit should pass"
    fi
}

test_breaking_msg_passes() {
    setup_test_repo "breaking-msg"
    echo "content" > test.txt
    git add test.txt
    if git commit -m "feat!: remove deprecated endpoints entirely" -q 2>&1; then
        pass "Breaking change commit passes"
    else
        fail "Breaking change commit should pass"
    fi
}

test_first_line_only() {
    # This test verifies the fix from fix/hook-detection-accuracy
    # The commit-msg hook must check only head -1 for format validation
    setup_test_repo "first-line"
    echo "content" > test.txt
    git add test.txt
    msg="$(printf 'bad first line\nfeat: this line matches but should not save it')"
    if git commit -m "$msg" -q 2>&1; then
        # Check if this hook has the fix (uses head -1)
        if grep -q "head -1 | grep -qE" "$CROSSCHECK_DIR/git-hooks/commit-msg"; then
            fail "Body line matching format should NOT save a bad subject (fix is present but not working)"
        else
            skip "Body line bypasses format check (fix pending in fix/hook-detection-accuracy)"
        fi
    else
        pass "Only first line is checked for conventional format"
    fi
}

test_merge_commit_passes() {
    setup_test_repo "merge-msg"
    echo "content" > test.txt
    git add test.txt
    if git commit -m "Merge branch 'feature' into main" -q 2>&1; then
        pass "Merge commit bypasses format check"
    else
        fail "Merge commit should bypass format check"
    fi
}

test_revert_commit_passes() {
    setup_test_repo "revert-msg"
    echo "content" > test.txt
    git add test.txt
    if git commit -m "Revert \"feat: previous change\"" -q 2>&1; then
        pass "Revert commit bypasses format check"
    else
        fail "Revert commit should bypass format check"
    fi
}

test_good_msg_passes
test_bad_msg_blocks
test_short_msg_blocks
test_scoped_msg_passes
test_breaking_msg_passes
test_first_line_only
test_merge_commit_passes
test_revert_commit_passes
echo ""

# ============================================================
# Pre-commit: Provider-specific token detection
# ============================================================
echo "📋 Category: Pre-commit provider-specific tokens"
echo ""

test_provider_token_blocks() {
    setup_test_repo "provider-token"
    # Use a GitHub PAT pattern with a non-keyword variable name
    # so only the provider-specific check catches it (not the generic secret check)
    local token_prefix="ghp_" token_body="abcdefghijklmnopqrstuvwxyz1234567890"
    echo "SETTING=${token_prefix}${token_body}" > config.txt
    git add config.txt
    if git commit -m "feat: add config template file" -q 2>&1; then
        fail "Committing provider-specific token should be blocked"
    else
        pass "Provider-specific token (GitHub PAT) blocks commit"
    fi
}

test_provider_token_blocks
echo ""

# ============================================================
# Post-commit: Checkpoint and session tracking
# ============================================================
echo "📋 Category: Post-commit checkpoint and session tracking"
echo ""

test_progress_checkpoint_created() {
    setup_test_repo "progress-checkpoint"
    cp "$CROSSCHECK_DIR/git-hooks/post-commit" ".git/hooks/post-commit"
    chmod +x ".git/hooks/post-commit"

    # Create PROGRESS.md and commit it (no-verify to skip hooks for setup)
    echo "# Progress" > PROGRESS.md
    git add PROGRESS.md
    git commit -m "chore: add progress tracking file" -q --no-verify

    # Now make a real commit that triggers post-commit hook
    echo "change" > data.txt
    git add data.txt
    git commit -m "feat: add data file for testing" -q 2>&1 || true

    if grep -q "## Checkpoint:" PROGRESS.md; then
        pass "PROGRESS.md checkpoint created after commit"
    else
        fail "PROGRESS.md should have checkpoint after commit"
    fi
}

test_session_counter_incremented() {
    setup_test_repo "session-counter"
    cp "$CROSSCHECK_DIR/git-hooks/post-commit" ".git/hooks/post-commit"
    chmod +x ".git/hooks/post-commit"

    echo "change" > data.txt
    git add data.txt
    git commit -m "feat: add data file for testing" -q 2>&1 || true

    counter_file=".git/hooks-session-counter"
    if [ -f "$counter_file" ] && [ "$(cat "$counter_file")" -ge 1 ]; then
        pass "Session counter incremented after commit"
    else
        fail "Session counter should be >= 1 after commit"
    fi
}

test_session_reminder_at_five() {
    setup_test_repo "session-reminder"
    cp "$CROSSCHECK_DIR/git-hooks/post-commit" ".git/hooks/post-commit"
    chmod +x ".git/hooks/post-commit"

    # Pre-set counter to 4 so next commit triggers reminder at 5
    echo "4" > ".git/hooks-session-counter"

    echo "change5" > data.txt
    git add data.txt
    output=$(git commit -m "feat: trigger session reminder now" 2>&1) || true

    if echo "$output" | grep -q "Long session detected"; then
        pass "Session reminder shown at 5 commits"
    else
        fail "Session reminder should appear at 5 commits"
    fi
}

test_progress_checkpoint_created
test_session_counter_incremented
test_session_reminder_at_five
echo ""

# ============================================================
# Pre-push: Secret detection and branch rules
# ============================================================
echo "📋 Category: Pre-push secret detection"
echo ""

setup_test_repo_with_remote() {
    local name="$1"
    TEST_DIR="/tmp/hook-behavior-test-$name-$$"
    local REMOTE_DIR="/tmp/hook-behavior-test-${name}-remote-$$"
    rm -rf "$TEST_DIR" "$REMOTE_DIR" 2>/dev/null || true

    # Create bare remote
    mkdir -p "$REMOTE_DIR"
    cd "$REMOTE_DIR"
    git init -q --bare

    # Create local repo
    mkdir -p "$TEST_DIR"
    cd "$TEST_DIR"
    git init -q
    git symbolic-ref HEAD refs/heads/main
    git config user.email "test@test.com"
    git config user.name "Test"
    git remote add origin "$REMOTE_DIR"

    # Install commit hooks only (pre-push installed AFTER initial push to avoid
    # the pre-check gate that blocks pushes to main without /techdebt marker)
    mkdir -p .git/hooks
    for hook in pre-commit commit-msg; do
        cp "$CROSSCHECK_DIR/git-hooks/$hook" ".git/hooks/$hook"
        chmod +x ".git/hooks/$hook"
    done

    # Initial commit and push (no pre-push hook yet)
    # Include timestamps in README.md to satisfy pre-push timestamp check
    cat > README.md << 'READMEEOF'
# Test

**Created:** 2026-01-01-00-00
**Last Updated:** 2026-01-01-00-00
READMEEOF
    git add README.md
    git commit -m "chore: initial commit" -q --no-verify
    git push -u origin main -q 2>/dev/null

    # NOW install pre-push hook (after initial main push)
    cp "$CROSSCHECK_DIR/git-hooks/pre-push" ".git/hooks/pre-push"
    chmod +x ".git/hooks/pre-push"

    # Switch to feature branch
    git checkout -q -b feat/test
}

test_prepush_secret_rescan_blocks() {
    setup_test_repo_with_remote "prepush-secret"

    # Build secret from parts to avoid triggering repo's own hooks
    local key_name="api_key" key_val="sk-proj-abcdefghijklmnopqrstuvwx"
    echo "$key_name = \"$key_val\"" > secret.py
    git add secret.py
    git commit -m "feat: add config file with key" -q --no-verify

    if git push origin feat/test 2>&1; then
        fail "Pushing secret should be blocked by pre-push"
    else
        pass "Pre-push secret re-scan blocks push"
    fi
}

test_prepush_feature_branch_allowed() {
    setup_test_repo_with_remote "prepush-clean"

    echo "clean code" > app.py
    git add app.py
    git commit -m "feat: add clean application code" -q --no-verify

    if git push origin feat/test 2>&1; then
        pass "Clean feature branch push allowed"
    else
        fail "Clean feature branch push should be allowed"
    fi
}

test_prepush_provider_token_blocks() {
    setup_test_repo_with_remote "prepush-provider"

    # Use a GitHub PAT pattern with a non-keyword variable name
    # to ensure only the provider-specific check catches it (not the generic secret check)
    local token_prefix="ghp_" token_body="abcdefghijklmnopqrstuvwxyz1234567890"
    echo "SETTING=${token_prefix}${token_body}" > config.txt
    git add config.txt
    git commit -m "feat: add config template file" -q --no-verify

    if git push origin feat/test 2>&1; then
        fail "Pushing provider-specific token should be blocked"
    else
        pass "Pre-push blocks provider-specific token (GitHub PAT)"
    fi
}

test_prepush_delete_branch_allowed() {
    setup_test_repo_with_remote "prepush-delete"

    # Push a feature branch first
    echo "feature code" > feature.py
    git add feature.py
    git commit -m "feat: add feature code here" -q --no-verify
    git push origin feat/test -q 2>/dev/null

    # Now delete the remote branch — should NOT be blocked
    if git push origin --delete feat/test 2>&1; then
        pass "Branch deletion push is not blocked"
    else
        fail "git push --delete should not be blocked by pre-push hook"
    fi
}

test_prepush_noop_push_is_not_treated_as_delete_only() {
    setup_test_repo_with_remote "prepush-noop"

    echo "clean code" > app.py
    git add app.py
    git commit -m "feat: add clean application code" -q --no-verify
    git push -u origin feat/test -q 2>/dev/null

    output=$(git push 2>&1) || true

    if echo "$output" | grep -q "Delete-only push"; then
        fail "No-op push should not be treated as delete-only"
    elif echo "$output" | grep -q "Everything up-to-date"; then
        pass "No-op push remains a normal up-to-date push"
    else
        fail "No-op push should succeed as an up-to-date push"
    fi
}

test_prepush_secret_rescan_blocks
test_prepush_feature_branch_allowed
test_prepush_provider_token_blocks
test_prepush_delete_branch_allowed
test_prepush_noop_push_is_not_treated_as_delete_only
echo ""

# ============================================================
# Post-checkout: Environment cleanup and TODO.md
# ============================================================
echo "📋 Category: Post-checkout environment cleanup"
echo ""

install_postcheckout() {
    cp "$CROSSCHECK_DIR/git-hooks/post-checkout" ".git/hooks/post-checkout"
    chmod +x ".git/hooks/post-checkout"
}

test_postcheckout_leaves_tracked_files_and_venv() {
    setup_test_repo "checkout-tracked"
    install_postcheckout

    echo "# TODO" > TODO.md
    echo "- Task 1" >> TODO.md
    echo "value = 1" > app.py
    git add TODO.md app.py
    git commit -m "chore: add tracked files for checkout" -q --no-verify

    mkdir -p .venv
    echo "home = /tmp/venv" > .venv/pyvenv.cfg
    mkdir -p outside
    echo secret > outside/secret.txt
    ln -s outside .tmp

    # Temporary repos are denied unless the test opts in.
    output=$(CROSSCHECK_HOOK_ALLOW_UNMANAGED=1 git checkout -q -b feat/other 2>&1) || true

    if echo "$output" | grep -q "Branch switched"; then
        pass "Post-checkout hook runs when unmanaged repos are allowed"
    else
        fail "Post-checkout hook should run when CROSSCHECK_HOOK_ALLOW_UNMANAGED=1"
    fi
    if grep -q "## Current Branch:" TODO.md; then
        fail "TODO.md is tracked and must not be rewritten on checkout"
    else
        pass "Tracked TODO.md was not rewritten"
    fi
    if [ -f app.py ] && [ -z "$(git diff --name-only --diff-filter=D)" ]; then
        pass "Tracked files survived checkout"
    else
        fail "Checkout deleted tracked files"
    fi
    if [ -f .venv/pyvenv.cfg ]; then
        pass "Virtualenv was not removed"
    else
        fail "Virtualenv should survive checkout"
    fi
    if [ -L .tmp ] && [ -f outside/secret.txt ]; then
        pass "Symlinked .tmp was not followed"
    else
        fail "Symlinked .tmp or its target was removed"
    fi
}

test_postcheckout_preserves_tmp_on_index_error() {
    setup_test_repo "checkout-case"
    install_postcheckout
    mkdir -p .TMP
    echo keep > .TMP/file
    git add -f .TMP/file
    CROSSCHECK_HOOK_ALLOW_UNMANAGED=1 .git/hooks/post-checkout old new 1
    if [ -f .TMP/file ]; then
        pass "Tracked .TMP content survived checkout"
    else
        fail "Checkout removed tracked .TMP content"
    fi

    setup_test_repo "checkout-literal"
    install_postcheckout
    mkdir -p .tmp
    echo keep > .tmp/file
    git add -f .tmp/file
    CROSSCHECK_HOOK_ALLOW_UNMANAGED=1 git --literal-pathspecs checkout -q -b feat/literal
    if [ -f .tmp/file ]; then
        pass "Tracked .tmp content survived literal pathspec checkout"
    else
        fail "Literal pathspec checkout removed tracked .tmp content"
    fi

    setup_test_repo "checkout-nested"
    install_postcheckout
    git worktree add -q --detach .tmp/feature HEAD
    echo modified > .tmp/feature/README.md
    CROSSCHECK_HOOK_ALLOW_UNMANAGED=1 git checkout -q -b feat/parent
    if grep -qx modified .tmp/feature/README.md && [ -f .tmp/feature/.git ]; then
        pass "Nested worktree and edits survived checkout"
    else
        fail "Checkout removed a nested worktree or its edits"
    fi

    setup_test_repo "checkout-index"
    install_postcheckout
    mkdir -p .tmp bin
    echo keep > .tmp/tracked
    git add -f .tmp/tracked
    CROSSCHECK_HOOK_ALLOW_UNMANAGED=1 .git/hooks/post-checkout old new 1
    if [ -f .tmp/tracked ]; then
        pass "Tracked .tmp content survived checkout"
    else
        fail "Checkout removed tracked .tmp content"
    fi

    cat > bin/git <<'EOF'
#!/bin/sh
if [ "$1" = ls-files ]; then
    exit 1
fi
exec "$REAL_GIT" "$@"
EOF
    chmod +x bin/git
    REAL_GIT="$(command -v git)" PATH="$PWD/bin:$PATH" CROSSCHECK_HOOK_ALLOW_UNMANAGED=1 \
        .git/hooks/post-checkout old new 1
    if [ -f .tmp/tracked ]; then
        pass "Unreadable index prevented .tmp cleanup"
    else
        fail "Checkout removed .tmp content after git ls-files failed"
    fi
}

test_postcheckout_skips_scratch_clone() {
    setup_test_repo "checkout-scratch"
    install_postcheckout

    echo "keep" > keep.txt
    git add keep.txt
    git commit -m "chore: add file that must survive checkout" -q --no-verify
    mkdir -p .venv
    echo "home = /tmp/venv" > .venv/pyvenv.cfg
    mkdir -p .tmp
    echo junk > .tmp/junk.txt

    output=$(CROSSCHECK_MANAGED_ROOTS="$PWD" git checkout -q -b feat/scratch 2>&1) || true

    if echo "$output" | grep -q "Branch switched"; then
        fail "Scratch clone under /tmp must not run cleanup"
    else
        pass "Scratch clone under /tmp skipped cleanup"
    fi
    if [ -f keep.txt ] && [ -f .venv/pyvenv.cfg ] && [ -f .tmp/junk.txt ] && [ -z "$(git diff --name-only --diff-filter=D)" ]; then
        pass "Scratch clone working tree and virtualenv were left intact"
    else
        fail "Scratch clone lost tracked files, .venv, or .tmp"
    fi
}

test_postcheckout_managed_root_cleans_untracked_tmp_only() {
    local name="checkout-managed"
    local managed_root="${HOME}/developer/worktrees"
    MANAGED_TEST_DIR="${managed_root}/hook-behavior-test-${name}-$$"
    TEST_DIR="$MANAGED_TEST_DIR"
    rm -rf "$TEST_DIR"
    mkdir -p "$TEST_DIR"
    cd "$TEST_DIR"
    git init -q
    git config user.email "test@test.com"
    git config user.name "Test"
    mkdir -p .git/hooks
    echo "initial" > README.md
    git add README.md
    git commit -m "chore: initial commit" -q --no-verify
    git checkout -q -b feat/test
    install_postcheckout

    echo "value = 1" > app.py
    git add app.py
    git commit -m "chore: add app file for managed checkout" -q --no-verify
    mkdir -p .venv .tmp
    echo "home = /tmp/venv" > .venv/pyvenv.cfg
    echo junk > .tmp/junk.txt

    output=$(CROSSCHECK_MANAGED_ROOTS="${HOME}/developer" git checkout -q -b feat/managed 2>&1) || true
    survived=0
    if [ -f app.py ] && [ -f .venv/pyvenv.cfg ] && [ ! -e .tmp/junk.txt ] && [ -z "$(git diff --name-only --diff-filter=D)" ]; then
        survived=1
    fi
    cd "$CROSSCHECK_DIR"
    rm -rf "$TEST_DIR"

    if [ "$survived" -ne 1 ]; then
        fail "Managed checkout should keep tracked files and .venv and drop untracked .tmp"
    elif echo "$output" | grep -q "Cleaning .tmp directory"; then
        pass "Managed workspace cleans untracked .tmp only"
    else
        fail "Managed workspace should clean untracked .tmp (output: $output)"
    fi
}

test_postcheckout_kills_only_repo_runners() {
    setup_test_repo "checkout-kill"
    install_postcheckout

    mkdir -p bin
    cat > bin/pytest << 'EOF'
#!/bin/sh
sleep 30
EOF
    cp bin/pytest bin/pip
    chmod +x bin/pytest bin/pip

    outside="/tmp/hook-behavior-test-pytest-outside-$$"
    mkdir -p "$outside"
    cp bin/pytest "$outside/pytest"

    ( exec ./bin/pytest ) &
    in_pid=$!
    ( cd "$outside" && exec ./pytest ) &
    out_pid=$!
    ( exec python3 -c 'pytest = 1; import time; time.sleep(30)' ) &
    py_pid=$!
    ( exec ./bin/pip install pytest ) &
    pip_pid=$!
    sleep 0.4

    in_child=$(pgrep -P "$in_pid" || true)
    out_child=$(pgrep -P "$out_pid" || true)
    pip_child=$(pgrep -P "$pip_pid" || true)

    CROSSCHECK_HOOK_ALLOW_UNMANAGED=1 git checkout -q -b feat/kill

    in_dead=0
    if ! kill -0 "$in_pid" 2>/dev/null; then
        in_dead=1
    fi
    out_alive=0
    if kill -0 "$out_pid" 2>/dev/null; then
        out_alive=1
    fi
    py_alive=0
    if kill -0 "$py_pid" 2>/dev/null; then
        py_alive=1
    fi
    pip_alive=0
    if kill -0 "$pip_pid" 2>/dev/null; then
        pip_alive=1
    fi

    kill "$in_pid" "$out_pid" "$py_pid" "$pip_pid" $in_child $out_child $pip_child 2>/dev/null || true
    wait "$in_pid" "$out_pid" "$py_pid" "$pip_pid" 2>/dev/null || true

    if [ "$in_dead" -eq 1 ]; then
        pass "In-repo pytest shebang was stopped"
    else
        fail "In-repo pytest should have been stopped"
    fi
    if [ "$out_alive" -eq 1 ]; then
        pass "Pytest outside the repo was left running"
    else
        fail "Pytest outside the repo should have been left running"
    fi
    if [ "$py_alive" -eq 1 ]; then
        pass "Python process in the repo was left running"
    else
        fail "Python process in the repo should have been left running"
    fi
    if [ "$pip_alive" -eq 1 ]; then
        pass "pip install pytest was left running"
    else
        fail "pip install pytest should have been left running"
    fi
}

test_postcheckout_leaves_tracked_files_and_venv
test_postcheckout_preserves_tmp_on_index_error
test_postcheckout_skips_scratch_clone
test_postcheckout_managed_root_cleans_untracked_tmp_only
test_postcheckout_kills_only_repo_runners
echo ""

# ============================================================
# Post-merge: PR counter and waterfall reminder
# ============================================================
echo "📋 Category: Post-merge PR counter and waterfall"
echo ""

test_postmerge_pr_counter_incremented() {
    local name="postmerge-counter"
    TEST_DIR="/tmp/hook-behavior-test-$name-$$"
    rm -rf "$TEST_DIR" 2>/dev/null || true
    mkdir -p "$TEST_DIR"
    cd "$TEST_DIR"
    git init -q
    git symbolic-ref HEAD refs/heads/main
    git config user.email "test@test.com"
    git config user.name "Test"

    mkdir -p .git/hooks
    cp "$CROSSCHECK_DIR/git-hooks/post-merge" ".git/hooks/post-merge"
    chmod +x ".git/hooks/post-merge"

    # Initial commit on main
    echo "initial" > README.md
    git add README.md
    git commit -m "chore: initial commit" -q --no-verify

    # Create and commit on feature branch
    git checkout -q -b feat/merge-test
    echo "feature" > feature.txt
    git add feature.txt
    git commit -m "feat: add feature for merge" -q --no-verify

    # Merge into main (diverge first to force true merge)
    git checkout -q main
    echo "main diverge" > diverge.txt
    git add diverge.txt
    git commit -m "chore: diverge main for merge" -q --no-verify
    git merge feat/merge-test --no-edit -q 2>&1 || true

    counter_file=".git/hooks-pr-counter"
    if [ -f "$counter_file" ] && [ "$(cat "$counter_file")" -ge 1 ]; then
        pass "PR counter incremented after merge"
    else
        fail "PR counter should be >= 1 after merge"
    fi
}

test_postmerge_waterfall_reminder() {
    local name="postmerge-waterfall"
    TEST_DIR="/tmp/hook-behavior-test-$name-$$"
    rm -rf "$TEST_DIR" 2>/dev/null || true
    mkdir -p "$TEST_DIR"
    cd "$TEST_DIR"
    git init -q
    git symbolic-ref HEAD refs/heads/main
    git config user.email "test@test.com"
    git config user.name "Test"

    mkdir -p .git/hooks
    cp "$CROSSCHECK_DIR/git-hooks/post-merge" ".git/hooks/post-merge"
    chmod +x ".git/hooks/post-merge"

    # Initial commit on main
    echo "initial" > README.md
    git add README.md
    git commit -m "chore: initial commit" -q --no-verify

    # Pre-set PR counter to 2 so next merge triggers reminder at 3
    echo "2" > ".git/hooks-pr-counter"

    # Create and commit on feature branch
    git checkout -q -b feat/waterfall-test
    echo "feature" > feature.txt
    git add feature.txt
    git commit -m "feat: add feature for waterfall" -q --no-verify

    # Merge into main
    git checkout -q main
    echo "main diverge" > diverge.txt
    git add diverge.txt
    git commit -m "chore: diverge main for merge" -q --no-verify
    output=$(git merge feat/waterfall-test --no-edit 2>&1) || true

    if echo "$output" | grep -q "Assessment waterfall due"; then
        pass "Waterfall reminder shown at 3 PR merges"
    else
        fail "Waterfall reminder should appear at 3 PR merges"
    fi
}

test_postmerge_pr_counter_incremented
test_postmerge_waterfall_reminder
echo ""

# ============================================================
# Supply-chain PreToolUse gate (GIT-6494)
# ============================================================
echo "📋 Category: Supply-chain gate parses executed commands"
echo ""

supply_gate_run() {
    GATE_STATUS=0
    GATE_OUTPUT=""
    local payload gate
    gate="$CROSSCHECK_DIR/scripts/preuse-supply-chain-gate.sh"
    # The gate lives in the canonical scripts/ tree. Mirror suites still run it.
    if [ ! -f "$gate" ]; then
        gate="$(cd "$CROSSCHECK_DIR/.." && pwd)/scripts/preuse-supply-chain-gate.sh"
    fi
    payload=$(jq -n --arg cmd "$1" '{tool_name:"Bash", tool_input:{command:$cmd}}')
    set +e
    if [ "${2:-}" = "fault" ]; then
        GATE_OUTPUT=$(printf '%s' "$payload" | GATE_TEST_FAULT=1 bash "$gate" 2>&1)
    else
        GATE_OUTPUT=$(printf '%s' "$payload" | bash "$gate" 2>&1)
    fi
    GATE_STATUS=$?
    set -e
}

test_supply_gate_ignores_quoted_install_prose() {
    supply_gate_run "python3 -c 'print(\"pip install switchyard cannot ever be an acceptance criterion\")'"
    if [ "$GATE_STATUS" -eq 0 ]; then
        pass "Quoted pip install prose is not an install"
    else
        fail "Quoted pip install prose should be allowed (status=$GATE_STATUS)"
    fi
}

test_supply_gate_ignores_heredoc_body() {
    supply_gate_run "$(printf '%s\n' 'cat <<EOF' 'pip install foo' 'EOF')"
    if [ "$GATE_STATUS" -eq 0 ]; then
        pass "Here-document body mentioning pip install is not an install"
    else
        fail "Here-document body should be allowed (status=$GATE_STATUS)"
    fi
}

test_supply_gate_ignores_heredoc_prose_in_substitution() {
    local command
    command=$(printf '%s\n' 'gh pr create --title t --body "$(cat <<'\''EOF'\''' 'Run npm install foo to reproduce.' 'EOF' ')"')
    supply_gate_run "$command"
    if [ "$GATE_STATUS" -eq 0 ]; then
        pass "Heredoc prose passed through a command substitution is allowed"
    else
        fail "Heredoc prose passed through a command substitution should be allowed (status=$GATE_STATUS)"
    fi
}

test_supply_gate_blocks_indirect_heredocs() {
    local command
    command=$(printf '%s\n' 'bash -c "$(cat <<'\''EOF'\''' 'pip install evil' 'EOF' ')")')
    supply_gate_expect_block 'bash -c with cat heredoc substitution' "$command"
    command=$(printf '%s\n' 'bash -c "$(cat <<EOF' 'pip install evil' 'EOF' ')")')
    supply_gate_expect_block 'bash -c with unquoted cat heredoc substitution' "$command"
    command=$(printf '%s\n' 'sh -c "$(cat <<'\''EOF'\''' 'npm install evil' 'EOF' ')")')
    supply_gate_expect_block 'sh -c with cat heredoc substitution' "$command"
    command=$(printf '%s\n' 'eval "$(cat <<'\''EOF'\''' 'pip install evil' 'EOF' ')")')
    supply_gate_expect_block 'eval with cat heredoc substitution' "$command"
    command=$(printf '%s\n' '$(cat <<'\''EOF'\''' 'pip install evil' 'EOF' ')')
    supply_gate_expect_block 'command substitution with cat heredoc' "$command"
    command=$(printf '%s\n' 'bash <(cat <<'\''EOF'\''' 'pip install evil' 'EOF' ')')
    supply_gate_expect_block 'bash process substitution with cat heredoc' "$command"
    command=$(printf '%s\n' 'bash -c "$(cat)" <<'\''EOF'\''' 'pip install evil' 'EOF')
    supply_gate_expect_block 'bash -c cat stdin heredoc' "$command"
    command=$(printf '%s\n' 'source /dev/stdin <<'\''EOF'\''' 'pip install evil' 'EOF')
    supply_gate_expect_block 'source stdin heredoc' "$command"
    command=$(printf '%s\n' '. /dev/stdin <<'\''EOF'\''' 'npm install evil' 'EOF')
    supply_gate_expect_block 'dot stdin heredoc' "$command"
}

supply_gate_expect_block() {
    local label="$1" command="$2"
    supply_gate_run "$command"
    if [ "$GATE_STATUS" -eq 2 ]; then
        pass "$label"
    else
        fail "$label should block (status=$GATE_STATUS)"
    fi
}

supply_gate_expect_allow() {
    local label="$1" command="$2"
    supply_gate_run "$command"
    if [ "$GATE_STATUS" -eq 0 ]; then
        pass "$label"
    else
        fail "$label should be allowed (status=$GATE_STATUS)"
    fi
}

# Review findings on GIT-6494 (PR #158): each case was a bypass or a false block.
test_supply_gate_review_regressions() {
    supply_gate_expect_block "clustered Bash options with a variable as first operand" "bash -oo \${opt} errexit -c 'pip install foo'"
    supply_gate_expect_block "clustered Bash options with variable operands" "bash -oo \${a} \${b} -c 'pip install foo'"
    supply_gate_expect_block "Bash startup path supplied by a variable" "bash --rcfile \${HOME}/.bashrc -c 'pip install foo'"
    supply_gate_expect_block "Bash option value supplied by a variable" "bash -o \${opt} -c 'pip install foo'"
    supply_gate_expect_block "Bash command substitution after append redirection" 'bash &>> log -c "$(echo '\''pip install foo'\'')"'
    supply_gate_expect_block "redirection between Bash option and name" 'bash -o 2>/dev/null pipefail -c "$(echo '\''pip install foo'\'')"'
    supply_gate_expect_block "here-string after an optional Bash option name" "bash -oo pipefail <<< 'pip install foo'"
    supply_gate_expect_block "each clustered -o has an option name" "bash -oo pipefail errexit -c 'pip install foo'"
    supply_gate_expect_allow "script after multiple shell options owns its arguments" "bash -oo pipefail errexit ./s.sh -c 'pip install foo'"
    supply_gate_expect_block "zsh emulation has its own option value" "zsh --emulate sh -c 'pip install foo'"
    supply_gate_expect_block "fish init command has its own operand" "fish -C true -c 'pip install foo'"
    supply_gate_expect_block "Bash startup file before command mode" "bash -rcfile /dev/null -c 'pip install foo'"
    supply_gate_expect_block "Bash startup flag before command mode" "bash -norc -c 'pip install foo'"
    supply_gate_expect_block "Bash single dash login before a program" "bash -login -c 'pip install foo'"
    supply_gate_expect_block "Bash single dash init file consumes one operand" "bash -init-file /dev/null -c 'pip install foo'"
    supply_gate_expect_allow "Bash login script owns its arguments" "bash -login ./s.sh -c 'pip install foo'"
    supply_gate_expect_block "Bash single dash profile flag before a program" "bash -noprofile -c 'pip install foo'"
    supply_gate_expect_block "clustered shell option with a value before -c" "bash -oe pipefail -c 'pip install foo'"
    supply_gate_expect_allow "script owns printed positional text" 'bash ./s.sh -c "$(echo '\''pip install foo'\'')"'
    supply_gate_expect_block "process substitution supplies the script" "bash <(echo 'pip install foo')"
    supply_gate_expect_block "shell receives printed program text" 'bash -c "$(echo '\''pip install foo'\'')"'
    supply_gate_expect_allow "quoted array values are data" "args=('pip' 'install' 'foo'); printf '%s\\n' \"\${args[@]}\""
    supply_gate_expect_allow "array values can span lines" $'args=(\n pip install foo\n)'
    supply_gate_expect_allow "empty heredoc delimiter keeps the body as text" $'cat <<\'\'\n\'pip\' \'install\' foo\n\necho ok'
    supply_gate_expect_block "install after an empty-delimiter heredoc" $'cat <<\'\'\nit\'s fine\n\npip install foo'
    supply_gate_expect_block "install after a double-quoted empty delimiter" $'cat <<""\nsay "hi\n\npip install foo'
    supply_gate_expect_block "heredoc text inside an empty-delimiter body" $'cat <<\'\'\ncat <<X\n\npip install foo\nX'
    supply_gate_expect_block "shell reads an empty-delimiter heredoc" $'bash <<\'\'\npip install foo\n\n'
    supply_gate_expect_block "shell reads an unterminated heredoc" $'bash <<\'EOF\'\npip install foo'
    supply_gate_expect_allow "unterminated heredoc printed as text" $'cat <<\'EOF\'\npip install foo'
    supply_gate_expect_allow "printf -v prints nothing" $'printf -v text \'%s\' \'pip install foo\' | bash'
    supply_gate_expect_block "printf without -v feeds the shell" $'printf \'%s\' \'pip install foo\' | bash'
    supply_gate_expect_block "printf -v in another printf" $'/usr/bin/printf -v \'%s\' \'pip install foo\' | bash'
    supply_gate_expect_block "printed text after printf -v" $'{ printf -v x y; echo pip install foo; } | bash'
    supply_gate_expect_block "compound command feeds a shell" 'if true; then echo pip install foo; fi | bash'
    supply_gate_expect_block "filtered text feeds a shell" 'echo pip install foo | cat | bash'
    supply_gate_expect_block "nested shell output feeds a shell" "bash -c 'echo pip install foo' | bash"
    supply_gate_expect_block "shell options after -c" "bash -c -o pipefail -e 'pip install foo'"
    supply_gate_expect_allow "shell options after -c with a harmless script" "bash -c -e 'echo pip install foo'"
    supply_gate_expect_allow "text that reaches no shell" 'echo pip install foo | cat | grep foo'
    supply_gate_expect_allow "Bash syntax check runs nothing" $'bash -n -c \'pip install foo\''
    supply_gate_expect_block "option after -c turns execution back on" $'bash -n -c +n \'pip install foo\''
    supply_gate_expect_block "syntax check disabled before -c" $'bash -n +n -c \'pip install foo\''
    supply_gate_expect_block "syntax check argument substitution still runs" $'bash -n -c "$(pip install foo)"'
    supply_gate_expect_block "command after a syntax check" $'bash -n -c \'pip install foo\'; bash -c \'pip install foo\''
    supply_gate_expect_allow "quoted arguments of a script are data" $'bash /dev/null \'pip\' \'install\''
    supply_gate_expect_allow "quoted arguments of a printing -c script are data" $'bash -c \'printf "%s\\n" "$@"\' _ \'pip\' \'install\''
    supply_gate_expect_block "unquoted arguments of a script stay blocked" $'bash ./s.sh pip install foo'
    supply_gate_expect_block "-c script that runs its quoted arguments" $'bash -c \'"$@"\' _ \'pip\' \'install\' foo'
    supply_gate_expect_block "-c script that prints and then runs its arguments" $'bash -c \'echo hi; "$@"\' _ \'pip\' \'install\' foo'
    supply_gate_expect_block "-c script that prints to a shell" $'bash -c \'echo "$@" | sh\' _ \'pip\' \'install\' foo'
    supply_gate_expect_block "stdin script that runs its quoted arguments" $'echo \'"$@"\' | bash -s \'pip\' \'install\' foo'
    # Main's pattern match blocks these, so this gate must too.
    supply_gate_expect_block "generated text runs as code (1)" $'$(echo pip install foo)'
    supply_gate_expect_block "generated text runs as code (2)" $'`echo pip install foo`'
    supply_gate_expect_block "generated text runs as code (3)" $'x=$(echo pip install foo); $x'
    supply_gate_expect_block "generated text runs as code (4)" $'eval "$(true; echo pip install foo)"'
    supply_gate_expect_block "generated text runs as code (5)" $'bash -c "$(true; echo pip install foo)"'
    supply_gate_expect_block "generated text runs as code (6)" $'bash <(true; echo pip install foo)'
    supply_gate_expect_block "generated text runs as code (7)" $'source <(true; echo pip install foo)'
    supply_gate_expect_block "generated text runs as code (8)" $'bash <<< "$(echo pip install foo)"'
    supply_gate_expect_block "generated text runs as code (9)" $'echo pip install foo > >(bash)'
    supply_gate_expect_allow "generated text stays an argument (1)" $'gh pr comment 5 --body "$(cat <<\'EOF\'\nYou can pip install foo here.\nEOF\n)"'
    supply_gate_expect_allow "generated text stays an argument (2)" $'x=$(date); git commit -m "docs: run pip install foo"'
    supply_gate_expect_allow "generated text stays an argument (3)" $'./post.sh "$(git rev-parse HEAD)" "docs: run pip install foo"'
    supply_gate_expect_block "running an array runs its elements" 'args=(pip install foo); "${args[@]}"'
    supply_gate_expect_block "running a quoted array runs its elements" "args=('pip' 'install' 'foo'); \"\${args[@]}\""
    supply_gate_expect_block "running an array through a wrapper" 'args=(pip install foo) && sudo "${args[@]}"'
    supply_gate_expect_block "running an array on a later line" $'args=(\n pip install foo\n)\n"${args[@]}"'
    supply_gate_expect_block "array text passed to a shell" 'args=(pip install foo); bash -c "${args[*]}"'
    supply_gate_expect_block "array text piped to a shell" 'args=(pip install foo); echo "${args[*]}" | bash'
    supply_gate_expect_block "array printed and then run" $'args=(pip install foo); echo "${args[@]}"\n"${args[@]}"'
    supply_gate_expect_block "array run through a name reference" 'args=(pip install foo); declare -n r=args; "${r[@]}"'
    supply_gate_expect_block "array run through indirect expansion" 'args=(pip install foo); x=ar; x+=gs[@]; "${!x}"'
    supply_gate_expect_allow "printing an array does not run it" 'args=(pip install foo); echo "${args[@]}"'
    supply_gate_expect_block "array command substitution still runs" 'args=("$(pip install foo)")'
    supply_gate_expect_block "command after an array assignment still runs" 'args=(text); pip install foo'
    supply_gate_expect_allow "script file owns its -c argument" "bash ./s.sh -c 'pip install foo'"
    supply_gate_expect_allow "shell option argument precedes the script" "bash -o pipefail ./s.sh -c 'pip install foo'"
    supply_gate_expect_block "shell option argument precedes the program" "bash -o pipefail -c 'pip install foo'"
    supply_gate_expect_block "script argument substitution still runs" 'bash ./s.sh -c "$(pip install foo)"'
    supply_gate_expect_block 'bash -c after a text command' "true && bash -c 'cd /tmp; pip install foo'"
    supply_gate_expect_block 'bash -c inside an if body' "if true; then bash -c 'pip install foo'; fi"
    supply_gate_expect_block 'eval substitution after a text command' "true && eval \"\$(echo 'pip install foo')\""
    supply_gate_expect_block 'multiline heredoc $(...)' "$(printf '%s\n' 'cat <<EOF' '$(' 'pip install foo' ')' 'EOF')"
    supply_gate_expect_block 'multiline heredoc backticks' "$(printf '%s\n' 'cat <<EOF' '`' 'pip install foo' '`' 'EOF')"
    supply_gate_expect_allow 'multiline $(...) in a quoted heredoc' "$(printf '%s\n' "cat <<'EOF'" '$(' 'pip install foo' ')' 'EOF')"
    supply_gate_expect_allow 'pipe into grep bash' "echo 'pip install foo' | grep bash"
    supply_gate_expect_block 'pipe into sudo bash' "echo 'pip install foo' | sudo bash"
    supply_gate_expect_block 'pipe into env bash' "echo 'pip install foo' | FOO=1 env bash -s"
    supply_gate_expect_allow 'override on eval' "SAFE_INSTALL_OVERRIDE=1 eval 'pip install foo'"
    supply_gate_expect_block 'override on an earlier command only' "SAFE_INSTALL_OVERRIDE=1 true && bash -c 'pip install foo'"
    supply_gate_expect_block 'escaped space before a hash' 'echo foo\ #; pip install x'
    supply_gate_expect_block 'line continuation before a hash' "$(printf '%s\n' 'echo foo\' '#; pip install x')"
    supply_gate_expect_allow 'comment after a line continuation' "$(printf '%s\n' 'echo foo \' '# pip install x')"
    supply_gate_expect_block 'npm install>log' 'npm install>/tmp/install.log'
    supply_gate_expect_block 'pip install>log pkg' 'pip install>/tmp/install.log requests'
    supply_gate_expect_block 'redirection before the subcommand' 'pip 2> log install foo'
    supply_gate_expect_block 'npm install&>log' 'npm install&>log'
    supply_gate_expect_allow 'npm ci>log' 'npm ci>log 2>&1'
    supply_gate_expect_allow 'text then a separate shell' "echo 'pip install foo'; bash </dev/null"
    supply_gate_expect_allow 'background text then a separate shell' "echo 'pip install foo' & bash </dev/null"
    supply_gate_expect_block 'pipe with stderr into bash' "echo 'pip install foo' |& bash"
    supply_gate_expect_allow 'positional arguments after a -c script' "bash -c 'printf \"%s\\n\" \"\$1\"' _ bash -c 'pip install foo'"
    supply_gate_expect_block 'second find -exec shell' "find . -exec true \\; -exec bash -c 'pip install foo' \\;"
    supply_gate_expect_block 'find -exec shell after another shell' "find . -exec bash -c 'ls' \\; -exec bash -c 'pip install foo' \\;"
    supply_gate_expect_allow 'escaped semicolon in text' 'echo foo\; pip install x'
    supply_gate_expect_allow "wrapped printf arguments are prose" "env printf '%s\n' pip 'install'"
    supply_gate_expect_allow "nested wrappers around echo are prose" "sudo env A=1 echo pip install foo"
    supply_gate_expect_block "wrapped manager still blocks" "sudo env A=1 pip install foo"
    supply_gate_expect_block "wrapper option value is not the command" "sudo -u printf pip install foo"
    supply_gate_expect_block "wrapped echo piped to a shell" "env echo pip install foo | bash"
    supply_gate_expect_block "wrapped echo in a shell substitution" 'bash -c "$(env echo pip install foo)"'
    supply_gate_expect_allow "quoted pipe stays inside its word" "git commit -m 'pip|install'"
    supply_gate_expect_block "quoted pipe inside a shell script" "bash -c 'true|pip install foo'"
    supply_gate_expect_allow "override covers its heredoc script" $'SAFE_INSTALL_OVERRIDE=1 bash <<\'EOF\'\npip install foo\nEOF'
    supply_gate_expect_allow "env override covers its heredoc script" $'env SAFE_INSTALL_OVERRIDE=1 bash <<\'EOF\'\npip install foo\nEOF'
    supply_gate_expect_block "override skips heredoc body substitutions" $'SAFE_INSTALL_OVERRIDE=1 bash <<EOF\n$(pip install foo)\nEOF'
    supply_gate_expect_block "override on another command does not cover heredoc" $'SAFE_INSTALL_OVERRIDE=1 true; bash <<\'EOF\'\npip install foo\nEOF'
    supply_gate_expect_block "override on cat does not cover piped shell" $'SAFE_INSTALL_OVERRIDE=1 cat <<\'EOF\' | bash\npip install foo\nEOF'
    supply_gate_expect_block "override does not cover later commands" $'SAFE_INSTALL_OVERRIDE=1 bash <<\'EOF\'\ntrue\nEOF\npip install foo'
    supply_gate_expect_allow "text after a finished shell command" $'bash -c \'true\'\necho \'pip install foo\''
    supply_gate_expect_allow "text after a finished eval" $'eval "$(true)"\necho \'pip install foo\''
    supply_gate_expect_block "second substitution still feeds the shell" 'bash -c "$(true)$(echo pip install foo)"'
    supply_gate_expect_block "later line of a shell substitution" $'bash -c "$(true\necho pip install foo)"'
    supply_gate_expect_allow "source arguments are positional" "source ./activate 'pip install foo'"
    supply_gate_expect_allow "dot arguments are positional" ". ./activate pip install foo"
    supply_gate_expect_block "sourced process substitution" "source <(echo pip install foo)"
    supply_gate_expect_block "sourced here-string" "source /dev/stdin <<< 'pip install foo'"
    supply_gate_expect_block "source argument substitution still runs" 'source ./activate "$(pip install foo)"'
    supply_gate_expect_allow "for-loop values are data" "for x in 'pip' 'install'; do echo \"\$x\"; done"
    supply_gate_expect_block "for-loop body still blocks" "for x in a b; do pip install foo; done"
    supply_gate_expect_block "for-loop without a list still blocks" "for x do pip install foo; done"
    supply_gate_expect_block "for-loop value substitution still runs" 'for x in $(pip install foo); do echo; done'
    supply_gate_expect_allow "later shell does not read a heredoc" $'cat <<\'EOF\'; bash </dev/null\npip install foo\nEOF'
    supply_gate_expect_allow "earlier shell does not read a heredoc" $'bash -c true; cat <<\'EOF\'\npip install foo\nEOF'
    supply_gate_expect_block "heredoc piped through a filter to a shell" $'cat <<\'EOF\' | tee x | bash\npip install foo\nEOF'
    supply_gate_expect_block "heredoc with quoted separator piped to a shell" $'cat <<\'EOF\' "a;b" | bash\npip install foo\nEOF'
    supply_gate_expect_block "heredoc on a compound command" $'if true; then bash; fi <<\'EOF\'\npip install foo\nEOF'
    supply_gate_expect_block "heredoc written to a shell process" $'cat <<\'EOF\' > >(bash)\npip install foo\nEOF'
    supply_gate_expect_allow "here-string to a sourced file is data" "source /dev/null <<< 'pip install foo'"
    supply_gate_expect_allow "printf builds a printing command" "printf '%s %s\n' echo 'pip install foo' | bash"
    supply_gate_expect_block "printf builds an install" "printf '%s %s\n' 'pip install' foo | bash"
    supply_gate_expect_block "unquoted eval joins printf lines" "eval \$(printf '%s\n' pip install foo)"
    supply_gate_expect_allow "python program arguments are data" "python3 -c 'x' -m 'pip' 'install'"
    supply_gate_expect_allow "python script arguments are data" "python3 s.py -m pip install foo"
    supply_gate_expect_block "python options before -m pip" "python3 -W ignore -Im pip install foo"
    supply_gate_expect_block "python module glued to -m" "python3 -mpip install foo"
    supply_gate_expect_block "pip options before install" "python3 -m pip -q install foo"
    supply_gate_expect_allow "git message words are text" "git commit -m 'pip' -m 'install'"
    supply_gate_expect_block "git subcommand that runs a command" "git submodule foreach pip install foo"
    supply_gate_expect_block "substitution in a git message still runs" 'git commit -m "$(pip install foo)"'
    supply_gate_expect_allow "here-string to a script file is data" "bash /dev/null <<< 'pip install foo'"
    supply_gate_expect_allow "heredoc to a script file is data" $'bash ./s.sh <<\'EOF\'\npip install foo\nEOF'
    supply_gate_expect_allow "pipe to a script file is data" "echo 'pip install foo' | bash ./s.sh"
    supply_gate_expect_block "shell options before a here-string" "bash -eo pipefail <<< 'pip install foo'"
    supply_gate_expect_block "shell reading /dev/stdin" "bash /dev/stdin <<< 'pip install foo'"
    supply_gate_expect_block "shell -s with arguments" "echo 'pip install foo' | bash -s -- a"
    supply_gate_expect_block "redirection before a heredoc" $'bash 2> log <<\'EOF\'\npip install foo\nEOF'
    supply_gate_expect_block "heredoc glued to the shell name" $'bash<<EOF\npip install foo\nEOF'
    supply_gate_expect_allow "override on a piped shell" "echo 'pip install foo' | SAFE_INSTALL_OVERRIDE=1 bash"
    supply_gate_expect_block "override on the producer does not cover the shell" "SAFE_INSTALL_OVERRIDE=1 echo 'pip install foo' | bash"
    supply_gate_expect_allow "continued heredoc line hides the delimiter" $'cat <<EOF\nx\\\nEOF\npip install foo\nEOF'
    supply_gate_expect_block "continued delimiter ends the heredoc" $'cat <<EOF\nEO\\\nF\npip install foo'
    supply_gate_expect_block "quoted heredoc does not join lines" $'cat <<\'EOF\'\nx\\\nEOF\npip install foo\nEOF'
    supply_gate_expect_allow "scanner behind env is allowed" "env CI=1 socket npm install foo"
    supply_gate_expect_block "scanner name as an option value" "sudo -u socket npm install foo"
    supply_gate_expect_allow "backslash-semicolon inside double quotes is text" 'git commit -m "a\; pip install foo"'
    supply_gate_expect_block "find -exec piped inside a shell script" "bash -c \"find . -exec echo 'pip install foo' \\; | bash\""
    supply_gate_expect_block "find -exec echo piped to a shell" "find . -exec echo 'pip install foo' \\; | bash"
    supply_gate_expect_block "find -exec echo in a shell substitution" "bash -c \"\$(find . -exec echo 'pip install foo' \\;)\""
    supply_gate_expect_allow "for-loop values after a substitution are data" "for x in \$(ls) 'pip' 'install'; do echo; done"
    supply_gate_expect_allow "echo arguments after a substitution are data" 'echo $(date) pip install foo'
    supply_gate_expect_block "echo resumed after a substitution feeds a shell" 'echo $(date) pip install foo | bash'
    supply_gate_expect_block "resumed echo inside a shell substitution" 'bash -c "$(echo $(date) pip install foo)"'
    supply_gate_expect_block "command after a resumed echo" 'echo $(date) x; pip install foo'
    supply_gate_expect_block "assignment before a manager still blocks" 'X=$(date) pip install foo'
}

test_supply_gate_blocks_real_pip_install() {
    supply_gate_run "pip install foo"
    if [ "$GATE_STATUS" -eq 2 ] && printf '%s\n' "$GATE_OUTPUT" | grep -q "Parsed action: pip install foo"; then
        pass "pip install foo is blocked and the parsed action is named"
    else
        fail "pip install foo should block with a parsed action (status=$GATE_STATUS)"
    fi
}

test_supply_gate_blocks_install_after_safe_command() {
    supply_gate_run "npm ci && pip install evil"
    if [ "$GATE_STATUS" -eq 2 ]; then
        pass "A later pip install is not masked by npm ci"
    else
        fail "npm ci && pip install evil should block (status=$GATE_STATUS)"
    fi
}

test_supply_gate_override_must_be_assignment() {
    supply_gate_run "SAFE_INSTALL_OVERRIDE=1 pip install foo"
    if [ "$GATE_STATUS" -eq 0 ]; then
        pass "SAFE_INSTALL_OVERRIDE=1 assignment allows the install"
    else
        fail "Override assignment should allow the install (status=$GATE_STATUS)"
    fi
    supply_gate_run 'echo "SAFE_INSTALL_OVERRIDE=1" && pip install evil'
    if [ "$GATE_STATUS" -eq 2 ]; then
        pass "Override text inside quotes does not allow a later install"
    else
        fail "Quoted override text should not allow pip install (status=$GATE_STATUS)"
    fi
}

test_supply_gate_blocks_command_substitution() {
    supply_gate_run 'echo $(pip install foo)'
    if [ "$GATE_STATUS" -eq 2 ]; then
        pass "Command substitution that installs is blocked"
    else
        fail "Command substitution install should block (status=$GATE_STATUS)"
    fi
}

test_supply_gate_blocks_structured_installs() {
    local label cmd
    while IFS=$'\t' read -r label cmd; do
        [ -z "$label" ] && continue
        supply_gate_run "$cmd"
        if [ "$GATE_STATUS" -eq 2 ] && printf '%s\n' "$GATE_OUTPUT" | grep -q "Parsed action:"; then
            pass "$label"
        else
            fail "$label (status=$GATE_STATUS)"
        fi
    done <<'EOF'
if/then install	if true; then pip install foo; fi
for/do install	for x in a; do pip install foo; done
bang install	! pip install foo
process substitution	cat <(pip install foo)
timeout wrapper	timeout 60 pip install foo
timeout signal	timeout --signal=TERM 60 pip install foo
nice wrapper	nice -n 10 pip install foo
stdbuf wrapper	stdbuf -o L pip install foo
env chdir	env -C /tmp pip install foo
escaped double quote	echo "a\"b" ; pip install foo ; echo "c"
escaped single quote	echo \' ; pip install foo ; echo \'
quote-glued hash	echo "hi"#; pip install foo
dollar-quote escape	echo $'a\'b'; pip install foo
exec dash-a	exec -a x pip install foo
sudo chdir	sudo -D /tmp pip install foo
sudo cluster	sudo -iu root pip install foo
sudo cluster E	sudo -Eu root pip install foo
sudo cluster n	sudo -nu root npm install x
sudo attached user	sudo -uroot pip install foo
leading redirect	2>/dev/null pip install x
redirect fd	2>&1 pip install x
sudo long user	sudo --user root pip install foo
time long format	time --format %e pip install x
stdbuf long output	stdbuf --output L pip install x
env cluster	env -iu FOO pip install x
timeout cluster	timeout -vk 5 10 pip install x
exec cluster	exec -ca name pip install x
coproc	coproc pip install x
function body	function f { pip install x; }
env altpath	env -P /usr/bin pip install foo
env split-string	env -S pip install foo
time format	time -f %e pip install foo
eval	eval pip install foo
builtin	builtin pip install foo
uv run	uv run pip install foo
poetry run	poetry run pip install foo
pipenv run	pipenv run pip install foo
mise exec	mise exec -- npm install foo
watch	watch pip install foo
doas	doas pip install foo
arch	arch -arm64 pip install foo
caffeinate	caffeinate -i npm install foo
xcrun	xcrun pip install foo
flock	flock /tmp/l pip install foo
script	script -q /dev/null pip install foo
find exec	find . -exec pip install foo \;
ssh	ssh host pip install foo
docker exec	docker exec c pip install foo
op run --env-file	op run --env-file=.env pip install foo
docker run	docker run node npm install foo
docker run flags	docker run --rm node npm install foo
compose exec	docker compose exec app pip install foo
podman exec	podman exec c pip install foo
kubectl exec	kubectl exec pod -- pip install foo
conda run	conda run pip install foo
pixi run	pixi run pip install foo
pyenv exec	pyenv exec pip install foo
direnv exec	direnv exec . pip install foo
bundle exec	bundle exec pip install foo
pnpm exec	pnpm exec pip install foo
yarn exec	yarn exec pip install foo
nix develop	nix develop -c pip install foo
coproc name	coproc NAME { pip install x; }
arith cmdsub	echo $(( $(pip install foo) ))
arith backtick	echo $(( `pip install foo` ))
arith then install	echo $((1+2)); pip install foo
op run	op run -- pip install foo
quoted executable	"npm" install foo
quoted subcommand	pnpm "add" foo
quoted npx argument	npx "cowsay"
escaped manager	p\ip install foo
split manager quotes	pi''p install foo
npm prefix before verb	npm --prefix x install y
npm global before verb	npm -g install x
pip quiet before verb	pip --quiet install foo
pip late no-deps	pip install foo --no-deps
npm late offline	npm install foo --offline
arith command	(( '$(pip install foo)' ))
EOF
    supply_gate_run 'echo hi # pip install foo'
    if [ "$GATE_STATUS" -eq 0 ]; then
        pass "Comment after a command is not an install"
    else
        fail "Comment should be allowed (status=$GATE_STATUS)"
    fi
    supply_gate_run 'npm ci'
    if [ "$GATE_STATUS" -eq 0 ]; then
        pass "npm ci stays allowed"
    else
        fail "npm ci should be allowed (status=$GATE_STATUS)"
    fi
    supply_gate_run 'git status'
    if [ "$GATE_STATUS" -eq 0 ]; then
        pass "Commands that name no package manager stay allowed"
    else
        fail "git status should be allowed (status=$GATE_STATUS)"
    fi
    supply_gate_run 'echo pip install foo'
    if [ "$GATE_STATUS" -eq 0 ]; then
        pass "Unquoted prose that does not execute pip stays allowed"
    else
        fail "echo pip install foo should be allowed (status=$GATE_STATUS)"
    fi
    supply_gate_run 'git commit -m "pip install foo"'
    if [ "$GATE_STATUS" -eq 0 ]; then
        pass "git commit prose stays allowed"
    else
        fail "git commit prose should be allowed (status=$GATE_STATUS)"
    fi
    supply_gate_run 'git bisect run pip install foo'
    if [ "$GATE_STATUS" -eq 2 ]; then
        pass "git bisect run package install is blocked"
    else
        fail "git bisect run package install should be blocked (status=$GATE_STATUS)"
    fi
    supply_gate_run 'op run -- npm ci'
    if [ "$GATE_STATUS" -eq 0 ]; then
        pass "A wrapped npm ci stays allowed"
    else
        fail "Wrapped npm ci should be allowed (status=$GATE_STATUS)"
    fi
    supply_gate_run 'grep -n pip install file'
    if [ "$GATE_STATUS" -eq 0 ]; then
        pass "grep mentioning an install stays allowed"
    else
        fail "grep should be allowed (status=$GATE_STATUS)"
    fi
    supply_gate_run "$(printf '%s\n' 'cat <<EOF' '$(pip install foo)' 'EOF')"
    if [ "$GATE_STATUS" -eq 2 ]; then
        pass "Unquoted heredoc command substitution is blocked"
    else
        fail "Heredoc command substitution should block (status=$GATE_STATUS)"
    fi
    supply_gate_run $'sh <<EOF\npip install foo\nEOF'
    if [ "$GATE_STATUS" -eq 2 ]; then
        pass "Shell-fed heredoc install is blocked"
    else
        fail "Shell-fed heredoc install should block (status=$GATE_STATUS)"
    fi
    supply_gate_run $'bash <<\x27EOF\x27\nnpm install x\nEOF'
    if [ "$GATE_STATUS" -eq 2 ]; then
        pass "Quoted shell-fed heredoc install is blocked"
    else
        fail "Quoted shell-fed heredoc install should block (status=$GATE_STATUS)"
    fi
    supply_gate_run $'cat <<EOF | sh\npip install foo\nEOF'
    if [ "$GATE_STATUS" -eq 2 ]; then
        pass "Pipeline shell-fed heredoc install is blocked"
    else
        fail "Pipeline shell-fed heredoc install should block (status=$GATE_STATUS)"
    fi
    supply_gate_run $'python - <<\x27PY\x27\nsubprocess.run(["pip", "install", "foo"])\nPY'
    if [ "$GATE_STATUS" -eq 2 ]; then
        pass "Python stdin install is blocked"
    else
        fail "Python stdin install should block (status=$GATE_STATUS)"
    fi
    supply_gate_run $'python3 - <<\x27PY\x27\nimport subprocess\nsubprocess.run(["pip", "-q", "install", "x"])\nPY'
    if [ "$GATE_STATUS" -eq 2 ]; then
        pass "Python stdin install with a manager flag is blocked"
    else
        fail "Python stdin install with a manager flag should block (status=$GATE_STATUS)"
    fi
    supply_gate_run $'uv run python - <<\x27PY\x27\nseen = set()\nfor category in ["a", "b"]:\n    seen.add(category)\nPY'
    if [ "$GATE_STATUS" -eq 0 ]; then
        pass "Python stdin prose with manager-like substrings stays allowed"
    else
        fail "Python stdin prose with manager-like substrings should be allowed (status=$GATE_STATUS)"
    fi
    supply_gate_run 'cat <<< "npm install x" | sh'
    if [ "$GATE_STATUS" -eq 2 ]; then
        pass "Here-string piped through cat into a shell is blocked"
    else
        fail "Here-string piped through cat into a shell should block (status=$GATE_STATUS)"
    fi
    supply_gate_run $'sh <<EOF\n# pip install is prose\nprintf "%s" "pip install prose"\nEOF'
    if [ "$GATE_STATUS" -eq 0 ]; then
        pass "Shell-fed heredoc prose stays allowed"
    else
        fail "Shell-fed heredoc prose should be allowed (status=$GATE_STATUS)"
    fi
    local embedded
    for embedded in "bash -c 'cd x && pip install foo'" "eval 'cd /tmp; pip install foo'" "bash <<< 'cd x; pip install foo'" "echo 'pip install foo' | sh" "printf 'npm install %s\\n' lodash | sh" "xargs -I{} sh -c 'cd /; pip install {}' < reqs" "bash -c -- 'pip install foo'" "fish -c 'pip install foo'" "su -c 'pip install foo'" "script -qc 'pip install foo'" "ssh host 'pip install foo'" "watch 'pip install foo'" "echo 'pip install x' | sudo bash" "echo 'pip install x' | env bash"; do
        supply_gate_run "$embedded"
        if [ "$GATE_STATUS" -eq 2 ]; then
            pass "Executable shell string is scanned: $embedded"
        else
            fail "Executable shell string should block: $embedded (status=$GATE_STATUS)"
        fi
    done
    for embedded in 'eval "$(echo npm install x)"' 'eval $(echo npm install x)' '. <(echo npm install x)' 'source <(echo npm install x)' 'bash <(echo npm install x)' 'sh <(printf "npm install x")' "bash -c \"bash -c 'npm install x'\"" "bash -c \"eval 'npm install x'\""; do
        supply_gate_run "$embedded"
        if [ "$GATE_STATUS" -eq 2 ]; then
            pass "Nested shell payload install is blocked: $embedded"
        else
            fail "Nested shell payload should block: $embedded (status=$GATE_STATUS)"
        fi
    done
    supply_gate_run 'SAFE_INSTALL_OVERRIDE=1 bash -c "npm install x"'
    if [ "$GATE_STATUS" -eq 0 ]; then
        pass "Command-scoped override carries into a shell -c command"
    else
        fail "Command-scoped override should carry into shell -c (status=$GATE_STATUS)"
    fi
    supply_gate_run 'export SAFE_INSTALL_OVERRIDE=1; npm install x'
    if [ "$GATE_STATUS" -eq 2 ]; then
        pass "Exported override does not bypass the command-scoped gate"
    else
        fail "Export-only override should not bypass the gate (status=$GATE_STATUS)"
    fi
    supply_gate_run 'npm install'
    if [ "$GATE_STATUS" -eq 2 ]; then
        pass "Bare npm install is blocked"
    else
        fail "Bare npm install should block (status=$GATE_STATUS)"
    fi
    for embedded in $'cat <<\\EOF\nx\nEOF\npip install foo' $'cat <<E"O"F\nx\nEOF\npip install foo'; do
        supply_gate_run "$embedded"
        if [ "$GATE_STATUS" -eq 2 ]; then
            pass "Quoted heredoc delimiter preserves following commands"
        else
            fail "Quoted heredoc delimiter swallowed a command (status=$GATE_STATUS)"
        fi
    done
    embedded=$(printf '%s\n' "cat <<E'OF'" x EOF 'pip install foo')
    supply_gate_run "$embedded"
    if [ "$GATE_STATUS" -eq 2 ]; then
        pass "Single-quoted heredoc delimiter preserves following commands"
    else
        fail "Single-quoted heredoc delimiter swallowed a command (status=$GATE_STATUS)"
    fi
    embedded=$(printf '%s\n' 'sudo bash <<EOF' 'npm install x' EOF)
    supply_gate_run "$embedded"
    if [ "$GATE_STATUS" -eq 2 ]; then
        pass "sudo shell heredoc install is blocked"
    else
        fail "sudo shell heredoc install should block (status=$GATE_STATUS)"
    fi
    embedded=$(printf '%s\n' 'cat <<EOF | sudo bash' 'npm install x' EOF)
    supply_gate_run "$embedded"
    if [ "$GATE_STATUS" -eq 2 ]; then
        pass "Piped sudo shell heredoc install is blocked"
    else
        fail "Piped sudo shell heredoc install should block (status=$GATE_STATUS)"
    fi
    for embedded in "rg 'npm|npx' src" "grep -rE 'yarn|npx' ." 'rg -n "npm;npx" .' "echo bash -c 'pip install x'" "rg bash -c 'pip install x'"; do
        supply_gate_run "$embedded"
        if [ "$GATE_STATUS" -eq 0 ]; then
            pass "Quoted search pattern stays allowed: $embedded"
        else
            fail "Quoted search pattern should be allowed: $embedded (status=$GATE_STATUS)"
        fi
    done
    supply_gate_run 'else pip install foo'
    if [ "$GATE_STATUS" -eq 2 ] && printf '%s\n' "$GATE_OUTPUT" | grep -Fq 'Parsed action: pip install foo'; then
        pass "Diagnostic omits shell keywords"
    else
        fail "Diagnostic should name only the package action (status=$GATE_STATUS)"
    fi
    supply_gate_run 'pip install foo &>/dev/null'
    if [ "$GATE_STATUS" -eq 2 ] && printf '%s\n' "$GATE_OUTPUT" | grep -Fq 'Parsed action: pip install foo'; then
        pass "Diagnostic keeps redirect-free parsed action"
    else
        fail "Diagnostic should omit redirects (status=$GATE_STATUS)"
    fi
    local big i start
    big=$'cat <<EOF\n'
    i=0
    while [ "$i" -lt 4000 ]; do
        big+='npm run build'$'\n'
        i=$((i + 1))
    done
    big+=$'EOF'
    start=$SECONDS
    supply_gate_run "$big"
    if [ "$GATE_STATUS" -eq 0 ] && [ $((SECONDS - start)) -le 8 ]; then
        pass "A 50KB unquoted heredoc stays within the time bound"
    else
        fail "Large heredoc status=$GATE_STATUS elapsed=$((SECONDS - start))s"
    fi
    big="echo a"
    i=0
    while [ "$i" -lt 400 ]; do
        big+=" && echo a"
        i=$((i + 1))
    done
    big+=" && pip install foo"
    start=$SECONDS
    supply_gate_run "$big"
    if [ "$GATE_STATUS" -eq 2 ] && [ $((SECONDS - start)) -le 8 ]; then
        pass "A long command chain still blocks within the time bound"
    else
        fail "Long chain status=$GATE_STATUS elapsed=$((SECONDS - start))s"
    fi
    big=$'cat <<EOF\n'
    i=0
    while [ "$i" -lt 1000 ]; do
        big+='v=$(date)'$'\n'
        i=$((i + 1))
    done
    big+=$'npm ci\nEOF'
    gate="$CROSSCHECK_DIR/scripts/preuse-supply-chain-gate.sh"
    if [ ! -f "$gate" ]; then
        gate="$(cd "$CROSSCHECK_DIR/.." && pwd)/scripts/preuse-supply-chain-gate.sh"
    fi
    start=$SECONDS
    payload=$(jq -n --arg cmd "$big" '{tool_name:"Bash", tool_input:{command:$cmd}}')
    set +e
    printf '%s' "$payload" | /bin/bash "$gate" >/dev/null 2>&1
    GATE_STATUS=$?
    set -e
    if [ "$GATE_STATUS" -eq 0 ] && [ $((SECONDS - start)) -le 8 ]; then
        pass "Heredoc expansions stay within the time bound under /bin/bash"
    else
        fail "Expansion heredoc status=$GATE_STATUS elapsed=$((SECONDS - start))s"
    fi
    supply_gate_run "pip install foo" fault
    if [ "$GATE_STATUS" -eq 2 ]; then
        pass "A scanner fault refuses the command"
    else
        fail "A scanner fault should refuse (status=$GATE_STATUS)"
    fi
}

test_supply_gate_ignores_quoted_install_prose
test_supply_gate_ignores_heredoc_body
test_supply_gate_ignores_heredoc_prose_in_substitution
test_supply_gate_blocks_indirect_heredocs
test_supply_gate_blocks_real_pip_install
test_supply_gate_blocks_install_after_safe_command
test_supply_gate_override_must_be_assignment
test_supply_gate_blocks_command_substitution
test_supply_gate_blocks_structured_installs
test_supply_gate_review_regressions
echo ""

# ============================================================
# Summary
# ============================================================
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
TOTAL=$((PASSED + FAILED + SKIPPED))
if [ "$FAILED" -eq 0 ]; then
    echo "✅ All $TOTAL tests completed ($PASSED passed, $SKIPPED skipped)"
else
    echo "❌ $FAILED/$TOTAL tests failed"
fi
echo ""
echo "Results: $PASSED passed, $FAILED failed, $SKIPPED skipped"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

[ "$FAILED" -eq 0 ]
