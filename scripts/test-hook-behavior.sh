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

test_prepush_swift_keyword_arg_fp_allowed() {
    # Regression: intakeToken: TelemetryIntakeToken.value was a false positive (PR #1615).
    # Colon separator with an unquoted identifier is a Swift keyword arg, not a secret literal.
    setup_test_repo_with_remote "prepush-swift-kwarg-fp"
    echo "intakeToken: TelemetryIntakeToken.value" > Worker.swift
    git add Worker.swift
    git commit -m "feat: add swift worker with intake token reference" -q --no-verify
    if git push origin feat/test 2>&1; then
        pass "Swift keyword arg (intakeToken: Identifier.member) is not a false-positive"
    else
        fail "Swift keyword arg should not trigger generic secret scan"
    fi
}

test_prepush_function_call_result_fp_allowed() {
    # Regression: account_session_token = get_or_create_account_for_worker(...) was a FP (#1516).
    # Equals separator followed by a function call is not a secret literal.
    setup_test_repo_with_remote "prepush-fn-call-fp"
    echo "account_session_token = get_or_create_account_for_worker(req.worker_id, req.display_name)" > service.py
    git add service.py
    git commit -m "feat: add account session service module" -q --no-verify
    if git push origin feat/test 2>&1; then
        pass "Function call result (session_token = fn_name(...)) is not a false-positive"
    else
        fail "Function call result should not trigger generic secret scan"
    fi
}

test_prepush_unquoted_yaml_secret_still_blocks() {
    # Regression guard: unquoted colon-style YAML secret must still be detected.
    # The FP fix must not allow bare config-file key values to slip through.
    setup_test_repo_with_remote "prepush-yaml-secret"
    # Build from parts to avoid triggering repo's own pre-commit hook
    local kn="api_key" kv="sk-proj-abcdefghijklmnopqrstuvwx"
    printf '%s: %s\n' "$kn" "$kv" > config.yaml
    git add config.yaml
    git commit -m "feat: add yaml config with api key" -q --no-verify
    if git push origin feat/test 2>&1; then
        fail "Unquoted YAML colon secret should still be blocked by pre-push"
    else
        pass "Unquoted YAML colon secret (bare config key value) still blocked"
    fi
}

test_prepush_secret_beside_reference_still_blocks() {
    # The reference exemption must not hide a real secret on the same line, or a
    # dotted token. Values are built from parts to avoid tripping repo hooks.
    local kn="password" tn="token" value="Tr0ub4dor-Tr0ub4dor-9x" label line
    local jwt="eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0"
    for label in quoted dotted reference; do
        case "$label" in
            quoted) line="$kn = \"$value\"  # see rotate_credentials_for_worker(req)" ;;
            dotted) line="$tn = $jwt" ;;
            reference) line="f($tn: TelemetryIntakeToken.value, $kn: \"$value\")" ;;
        esac
        setup_test_repo_with_remote "prepush-secret-beside-ref-$label"
        printf '%s\n' "$line" > service.py
        git add service.py
        if git commit -m "feat: add service settings module" -q >/dev/null 2>&1; then
            fail "pre-commit should block a real secret beside a reference ($label)"
        else
            pass "pre-commit blocks a real secret beside a reference ($label)"
        fi
        git commit -m "feat: add service settings module" -q --no-verify
        if git push origin feat/test >/dev/null 2>&1; then
            fail "pre-push should block a real secret beside a reference ($label)"
        else
            pass "pre-push blocks a real secret beside a reference ($label)"
        fi
    done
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
test_prepush_swift_keyword_arg_fp_allowed
test_prepush_function_call_result_fp_allowed
test_prepush_unquoted_yaml_secret_still_blocks
test_prepush_secret_beside_reference_still_blocks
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
# Supply-chain gate: install text versus install commands (GIT-6494)
# ============================================================
echo "📦 Supply-chain gate"

run_supply_chain_gate() {
    # codex/ ships no gate of its own, so its suite checks the shared one.
    local gate="$CROSSCHECK_DIR/scripts/preuse-supply-chain-gate.sh"
    [ -f "$gate" ] || gate="$CROSSCHECK_DIR/../scripts/preuse-supply-chain-gate.sh"
    jq -cn --arg c "$1" '{tool_name:"Bash",tool_input:{command:$c}}' | "$BASH" "$gate" 2>&1
}

expect_supply_chain_gate() {
    local want="$1" command="$2" got=0
    run_supply_chain_gate "$command" >/dev/null || got=$?
    if [ "$got" -eq "$want" ]; then
        pass "Supply-chain gate exits $want: $(printf '%q' "$command")"
    else
        fail "Supply-chain gate exited $got, expected $want: $(printf '%q' "$command")"
    fi
}

test_supply_chain_gate_text_and_commands() {
    local i="pip install foo" msg="\"\$(cat <<'EOF'" command output
    # Text that only mentions an install.
    for command in \
        "git commit -m 'docs: run $i'" \
        "git add . && git commit -m \"run $i\" && git push origin HEAD 2>&1" \
        "gh pr comment 5 --body 'run $i' && echo ok" \
        "echo \"run $i\" >> README.md" \
        "echo ok # $i" \
        $'cat > n.md <<\'EOF\'\n$ '"$i"$' `x` $(y)\nEOF\ngit add n.md' \
        $'cat > n.md <<EOF\nrun '"$i"$'\nEOF' \
        "gh pr create --title \"fix: x y\" --body $msg"$'\nfix(gate): it\'s '"$i"$'\nEOF\n)"' \
        "git commit -m $msg"$'\ndocs: '"$i"$'\nEOF\n)" && git push'; do
        expect_supply_chain_gate 0 "$command"
    done
    # Commands that install, or hand the text to something that could run it.
    for command in \
        "$i" "echo x; $i" "npm install" "echo 'a b' && npx foo" \
        "bash -c 'x; $i'" "echo 'run $i' | bash" "eval ' $i'" \
        "echo \"\$($i)\"" "git -c alias.x='! $i' x" \
        "echo 'x; $i' > .git/hooks/pre-commit; git commit -m x" \
        "echo 'x; $i' | tee x.sh" "echo 'x; $i' >&1x.sh" \
        "echo 'x; $i' > a.md > b.sh" "echo 'x; $i' > a.md.sh" \
        "git push --receive-pack='x; $i' ." \
        $'bash <<\'E\'\n'"$i"$'\nE' $'cat <<E\nx\nE\n'"$i" \
        $'cat <<EOF2\nEOF\necho \'\nEOF2\n'"$i"$'\necho \'' \
        $'echo a\r#b; '"$i" $'echo \'a\'\001; '"$i" \
        "echo $msg"$'\n) "; '"$i"$'; echo "\nEOF\n)"' \
        "echo $msg"$'\nx\nEOF)"; '"$i"$'; echo "\nEOF\n)"' \
        "echo $msg"$'\nit\'s\nEOF\n)"; echo \')"; '"$i"$'; echo "x\''; do
        expect_supply_chain_gate 2 "$command"
    done
    output=$(run_supply_chain_gate "cd x && pip  install foo") || true
    if echo "$output" | grep -q "Install action found: pip install$"; then
        pass "Supply-chain gate names the install action it found"
    else
        fail "Supply-chain gate should name the install action it found"
    fi
}

test_supply_chain_gate_text_and_commands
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
