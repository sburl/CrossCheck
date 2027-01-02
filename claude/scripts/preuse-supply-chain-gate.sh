#!/usr/bin/env bash
# preuse-supply-chain-gate.sh — Claude Code PreToolUse hook.
#
# Reads a JSON tool-call payload on stdin. For Bash tool calls, blocks
# install verbs that would fetch arbitrary packages from public registries
# unless they're routed through the supply-chain-safe wrapper (socket / npm-safe-install)
# or explicitly overridden with SAFE_INSTALL_OVERRIDE=1.
#
# Exit codes (Claude Code contract):
#   0 = allow
#   2 = block, surface stderr back to the model so it self-corrects
#
# The deny list in settings.json is a coarse first filter ("ask" before this hook runs).
# This hook is the smart filter: it understands command structure and lets through:
#   - npm run / npm test / npm exec --offline
#   - npm install --offline / --prefer-offline (still uses lockfile, no fresh fetch)
#   - npm ci  (lockfile-only, no new resolution)
#   - uv sync (lockfile-only)
#   - pip install -r requirements.txt --no-deps   (with deliberate flag)
#   - any command prefixed by `socket ` or `npm-safe-install`
#   - any command with env SAFE_INSTALL_OVERRIDE=1
#
# It blocks (with explanation):
#   npm install, npm i <pkg>, npm add, npx <untrusted>, pnpm add/install,
#   yarn add/install, pip install <pkg>, pipx install, uv add, uv pip install,
#   cargo install, gem install, go install <url>

set -u

input=$(cat)

if ! command -v jq >/dev/null 2>&1; then
    echo "🛡️  Supply-chain gate: jq is unavailable; blocking because the tool call cannot be inspected." >&2
    exit 2
fi

if ! printf '%s' "$input" | jq -e -s 'length == 1 and (.[0] | type == "object" and (.tool_name | type == "string"))' >/dev/null 2>&1; then
    echo "🛡️  Supply-chain gate: invalid Claude hook payload; blocking because the tool call cannot be inspected." >&2
    exit 2
fi

# Only gate Bash calls — let other valid tool calls pass.
tool=$(printf '%s' "$input" | jq -r '.tool_name')
[ "$tool" != "Bash" ] && exit 0

if ! printf '%s' "$input" | jq -e '.tool_input | type == "object" and (.command | type == "string")' >/dev/null 2>&1; then
    echo "🛡️  Supply-chain gate: invalid Bash tool payload; blocking because the command cannot be inspected." >&2
    exit 2
fi

cmd=$(printf '%s' "$input" | jq -r '.tool_input.command')
[ -z "$cmd" ] && exit 0

# Allow override via env var. The model can request this in its tool input but it
# will be visible in the transcript — by design.
case "$cmd" in
    *SAFE_INSTALL_OVERRIDE=1*) exit 0 ;;
    socket\ *|*\ socket\ *) exit 0 ;;
    npm-safe-install*|*npm-safe-install*) exit 0 ;;
esac

# Lockfile-only / offline-friendly commands are fine — no fresh fetch.
case "$cmd" in
    *"npm ci"*|*"npm i --offline"*|*"npm install --offline"*|*"npm install --prefer-offline"*|*"npm i --prefer-offline"*) exit 0 ;;
    *"pnpm install --frozen-lockfile"*|*"yarn install --frozen-lockfile"*) exit 0 ;;
    *"uv sync"*|*"poetry install"*|*"pipenv install --deploy"*) exit 0 ;;
    *"pip install --no-deps"*) exit 0 ;;
esac

# Pattern set for unsafe installs. Boundary-anchored to avoid matching inside strings.
# We accept word boundaries before the verb (start, ;, &&, ||, |, $(, `, newline, space).
unsafe='(^|[[:space:];&|`(])(npm[[:space:]]+(install|i|add|create)([[:space:];&|<>)]|$)|npm[[:space:]]+exec[[:space:]]|npx[[:space:]]+[^-]|pnpm[[:space:]]+(add|install)([[:space:];&|<>)]|$)|yarn[[:space:]]+(add|install)([[:space:];&|<>)]|$)|pip[[:space:]]+install([[:space:];&|<>)]|$)|pipx[[:space:]]+install([[:space:];&|<>)]|$)|uv[[:space:]]+add([[:space:];&|<>)]|$)|uv[[:space:]]+pip[[:space:]]+install([[:space:];&|<>)]|$)|cargo[[:space:]]+install([[:space:];&|<>)]|$)|gem[[:space:]]+install([[:space:];&|<>)]|$)|go[[:space:]]+install[[:space:]]+[a-zA-Z])'

# GIT-6494: quoted text, comments and heredoc bodies only mention an install when
# every command in the line treats them as text. Print the command without them,
# or fail so the caller matches the whole command. Anything not understood fails.
without_quoted_text() {
    printf '%s' "$1" | awk '
    BEGIN { RS = "\001"; SQ = sprintf("%c", 39) }
    function no() { bad = 1; exit 1 }
    # Return the position of the newline (or end) after the delimiter line.
    function skip_body(p,    e, line) {
        body = ""
        while (p <= n) {
            e = index(substr(s, p), "\n"); if (!e) e = n - p + 2
            line = substr(s, p, e - 1); p += e
            if (line == delim) { delim = ""; return p - 1 }
            # Bash also ends a heredoc inside $( ) at a line such as "EOF)".
            if (index(line, delim) == 1) no()
            if (!literal && line ~ /[$`\\]/) no()
            body = body line "\n"
        }
        no()
    }
    NR > 1 { no() }
    {
        s = $0; n = length(s)
        if (s ~ /[\r\v\f]/) no()
        for (i = 1; i <= n; i++) {
            c = substr(s, i, 1); rest = (c == "\"" || c == "<") ? substr(s, i) : ""
            if (match(rest, "^\"[$][(]cat <<" SQ "[A-Za-z_]+" SQ "\n")) {
                # A message built by cat from a literal heredoc is one argument.
                delim = substr(rest, 11, RLENGTH - 12); literal = 1
                i = skip_body(i + RLENGTH)
                if (substr(s, i, 3) !~ /^\n?[)]"/) no()
                i += (substr(s, i, 1) == "\n") ? 2 : 1; out = out "Q"
                # Bash 3.2 pairs quotes and parentheses inside the body, so it
                # can find the end of the argument in a different place.
                if (body ~ /[)]/ && body ~ /"/) no()
                if (body ~ /["`\\({]/ || index(body, SQ)) if (substr(s, i + 1) ~ "[\"" SQ "]") no()
            } else if (c == SQ || c == "\"") {
                for (j = i + 1; j <= n && substr(s, j, 1) != c; j++) {
                    if (c == "\"" && substr(s, j, 1) == "\\") j++
                    else if (c == "\"" && substr(s, j, 1) ~ /[$`]/) no()
                }
                if (j > n) no()
                q = substr(s, i + 1, j - i - 1)
                # A quoted word can still be a command name, option or file.
                out = out (q ~ /[ \t\n]/ ? "Q" : q); i = j
            } else if (delim == "" && match(rest, "^<<([A-Za-z_]+|" SQ "[A-Za-z_]+" SQ ")[ \t\n;&|>]")) {
                delim = substr(rest, 3, RLENGTH - 3)
                literal = gsub(SQ, "", delim); out = out " "; i += RLENGTH - 2
            } else if (c == "\n" && delim != "") {
                i = skip_body(i + 1); out = out "\n"
            } else if (c == "#" && (i == 1 || substr(s, i - 1, 1) ~ /[ \t\n;]/)) {
                while (i < n && substr(s, i + 1, 1) != "\n") i++
            } else if (c ~ /[$`\\(){}<]/) no()
            else out = out c
        }
        if (delim != "") no()
        text = out
        if (text ~ />&[0-9]*[^0-9;&| \t\n]/) no()
        gsub(/[0-9]?>&[0-9]+/, " ", text); gsub(/&>/, ">", text)
        m = split(text, part, /[;&|\n]+/)
        for (k = 1; k <= m; k++) {
            p = part[k]; sub(/^[ \t]+/, "", p); if (p == "") continue
            # Text written to a file is prose only if the file is not code.
            gsub(/>>?[ \t]*([^ \t>]+[.](md|markdown|txt|rst)|\/dev\/null)([ \t]|$)/, " ", p)
            if (p ~ />/) no()
            if (p !~ /^(echo|printf|cat|grep|cd|git (add|commit|tag|push)|gh (pr|issue|release)|(bin\/)?switchyard linear)([ \t]|$)/) no()
            # git push takes commands to run, such as --receive-pack.
            if (p ~ /^git push/ && p ~ /Q/) no()
        }
        printf "%s", out
    }
    END { exit bad }'
}

[[ "$cmd" =~ $unsafe ]] || exit 0
text=$(without_quoted_text "$cmd") || text=$cmd

if [[ "$text" =~ $unsafe ]]; then
    action=$(printf '%s' "${BASH_REMATCH[2]}" | tr -s '[:space:]' ' ' | sed -E 's/^(npx|go install) .*/\1/; s/[^a-z]+$//')
    cat >&2 <<EOF
🛡️  Supply-chain gate: direct package install blocked.

  Install action found: $action
  Command: $cmd

Use one of these instead:
  socket npm install <pkg>            # malware/typosquat scan via socket.dev
  npm-safe-install <pkg>              # install version released ≥7 days ago
  npm ci                              # lockfile-only, no fresh resolution
  npm install --offline               # use cache only

For pip/uv:
  socket pip install <pkg>
  uv sync                             # lockfile-only

If this is a known-safe installation (internal package, lockfile sync, etc),
prefix the command with:  SAFE_INSTALL_OVERRIDE=1

If the command only mentions an install, this gate could not prove that. Put the
text in a Markdown file with your editor and pass the file, e.g. --body-file notes.md.

Policy: CrossCheck/docs/rules/trust-model.md § Supply Chain
EOF
    exit 2
fi

exit 0
