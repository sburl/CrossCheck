#!/usr/bin/env bash
# preuse-supply-chain-gate.sh — Claude Code PreToolUse hook.
#
# Reads a JSON tool-call payload on stdin. For Bash tool calls, blocks
# install verbs that would fetch arbitrary packages from public registries
# unless they're routed through the supply-chain-safe wrapper (socket / npm-safe-install)
# or explicitly overridden with SAFE_INSTALL_OVERRIDE=1 on that command.
#
# The match is on the shell command that will actually execute. Literal quoted
# payloads, comments, and here-document bodies are not installs.
# Shell-fed here-documents are inspected as scripts. Command substitutions and
# process substitutions are checked because the shell runs them.
# Echo, printf, and other text commands may mention an install. Any
# other command is blocked when its arguments run a package manager, so
# wrappers do not need their own flag lists. Quoted code passed to a shell
# interpreter is scanned when the shell executes it.
#
# Exit codes (Claude Code contract):
#   0 = allow
#   2 = block, surface stderr back to the model so it self-corrects
set -u
shopt -s extglob
# Keep replacement text literal on Bash versions that enable this newer option.
shopt -u patsub_replacement 2>/dev/null || :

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

SCAN_CHARS=()
SCAN_N=0
SCAN_I=0
SCAN_OUT=""
SCAN_BUF=()
SCAN_DEPTH=0
SCAN_WORD_GLUE=-1
SCAN_SUBSTITUTION_SINK=0
H_DELIM=()
H_QUOTED=()
H_TABS=()
H_LEVEL=()
EXP_SNIPS=()
EXP_LEVELS=()
EXP_CURRENT_LEVEL=0

scan_add_expansion() {
    EXP_SNIPS+=("$1")
    EXP_LEVELS+=("$EXP_CURRENT_LEVEL")
}

scan_add_embedded_script() {
    if [ "$EXP_CURRENT_LEVEL" -ge 4 ]; then
        EXP_SNIPS+=("pip install <shell nesting limit>")
        EXP_LEVELS+=(0)
    else
        EXP_SNIPS+=("$1")
        EXP_LEVELS+=("$((EXP_CURRENT_LEVEL + 1))")
    fi
}

scan_emit() {
    SCAN_BUF+=("$1")
}

scan_flush() {
    if [ "${#SCAN_BUF[@]}" -eq 0 ]; then
        return 0
    fi
    local chunk
    # printf -v keeps trailing newlines. Command substitution would strip them.
    printf -v chunk '%s' "${SCAN_BUF[@]}"
    SCAN_OUT+="$chunk"
    SCAN_BUF=()
}

scan_reset_out() {
    SCAN_OUT=""
    SCAN_BUF=()
}

scan_append_literal_gap() {
    scan_emit " "
}

scan_load() {
    local s="$1"
    SCAN_CHARS=()
    SCAN_WORD_GLUE=-1
    local n=${#s}
    if [ "$n" -gt 0 ]; then
        if [ "$n" -lt 2000 ]; then
            local i=0
            while [ "$i" -lt "$n" ]; do
                SCAN_CHARS[i]="${s:$i:1}"
                i=$((i + 1))
            done
        else
            local c
            while IFS= read -r -n1 c || [ -n "$c" ]; do
                if [ -z "$c" ]; then
                    SCAN_CHARS+=($'\n')
                else
                    SCAN_CHARS+=("$c")
                fi
            done < <(printf '%s' "$s")
        fi
    fi
    SCAN_N=$n
    # Past-the-end peeks must exist under set -u.
    SCAN_CHARS+=("" "" "")
}

scan_peek_heredoc() {
    local i
    HD_INDEX=-1
    for i in "${!H_LEVEL[@]}"; do
        if [ "${H_LEVEL[$i]}" -eq "$SCAN_DEPTH" ]; then
            HD_INDEX=$i
            HD_DELIM="${H_DELIM[$i]}"
            HD_QUOTED="${H_QUOTED[$i]}"
            HD_TABS="${H_TABS[$i]}"
            return 0
        fi
    done
    return 1
}

scan_drop_peeked_heredoc() {
    local idx=$HD_INDEX
    unset "H_DELIM[$idx]" "H_QUOTED[$idx]" "H_TABS[$idx]" "H_LEVEL[$idx]"
    H_DELIM=("${H_DELIM[@]+"${H_DELIM[@]}"}")
    H_QUOTED=("${H_QUOTED[@]+"${H_QUOTED[@]}"}")
    H_TABS=("${H_TABS[@]+"${H_TABS[@]}"}")
    H_LEVEL=("${H_LEVEL[@]+"${H_LEVEL[@]}"}")
}

scan_has_heredoc() {
    scan_peek_heredoc
}

scan_skip_single() {
    while [ "$SCAN_I" -lt "$SCAN_N" ]; do
        if [ "${SCAN_CHARS[$SCAN_I]}" = "'" ]; then
            SCAN_I=$((SCAN_I + 1))
            scan_emit $'\x06'
            return 0
        fi
        local c="${SCAN_CHARS[$SCAN_I]}"
        case "$c" in
            ' '|$'\t') scan_emit $'\x07' ;;
            ';') scan_emit $'\x08' ;;
            '|') scan_emit $'\x10' ;;
            '&') scan_emit $'\x0b' ;;
            $'\n') scan_emit $'\x0c' ;;
            *) scan_emit "$c" ;;
        esac
        SCAN_I=$((SCAN_I + 1))
    done
    scan_emit $'\x06'
}

# $'...' treats \' as a literal quote. A plain quote walk would swallow the rest.
scan_skip_dollar_single() {
    while [ "$SCAN_I" -lt "$SCAN_N" ]; do
        if [ "${SCAN_CHARS[$SCAN_I]}" = $'\\' ]; then
            SCAN_I=$((SCAN_I + 2))
            continue
        fi
        if [ "${SCAN_CHARS[$SCAN_I]}" = "'" ]; then
            SCAN_I=$((SCAN_I + 1))
            scan_emit $'\x06'
            return 0
        fi
        local c="${SCAN_CHARS[$SCAN_I]}"
        case "$c" in
            ' '|$'\t') scan_emit $'\x07' ;;
            ';') scan_emit $'\x08' ;;
            '|') scan_emit $'\x10' ;;
            '&') scan_emit $'\x0b' ;;
            $'\n') scan_emit $'\x0c' ;;
            *) scan_emit "$c" ;;
        esac
        SCAN_I=$((SCAN_I + 1))
    done
    scan_emit $'\x06'
}

scan_double() {
    while [ "$SCAN_I" -lt "$SCAN_N" ]; do
        local c="${SCAN_CHARS[$SCAN_I]}"
        local next="${SCAN_CHARS[$((SCAN_I + 1))]}"
        if [ "$c" = '"' ]; then
            SCAN_I=$((SCAN_I + 1))
            scan_emit $'\x06'
            return 0
        fi
        if [ "$c" = $'\\' ]; then
            if [ "$next" = $'\n' ]; then
                SCAN_I=$((SCAN_I + 2))
                continue
            fi
            # Keep the value of an escaped character in the same shell word.
            # Before any other character the backslash is literal, and that
            # character still needs its own encoding, as in "a\; b".
            case "$next" in
                '$'|'`'|'"'|'\\') scan_emit "$next"; SCAN_I=$((SCAN_I + 2)) ;;
                *) scan_emit '\'; SCAN_I=$((SCAN_I + 1)) ;;
            esac
            continue
        fi
        if [ "$c" = '$' ] && [ "$next" = '(' ]; then
            scan_dollar_paren
            continue
        fi
        if [ "$c" = '`' ]; then
            SCAN_I=$((SCAN_I + 1))
            scan_substitution_body btick
            continue
        fi
        case "$c" in
            ' '|$'\t') scan_emit $'\x07' ;;
            ';') scan_emit $'\x08' ;;
            '|') scan_emit $'\x10' ;;
            '&') scan_emit $'\x0b' ;;
            $'\n') scan_emit $'\x0c' ;;
            *) scan_emit "$c" ;;
        esac
        SCAN_I=$((SCAN_I + 1))
    done
}

# Put a substitution's commands on their own lines. The markers let
# collect_embedded_shell_scripts tell them from the commands around them.
scan_substitution_body() {
    scan_emit $'\x11'
    scan_emit $'\n'
    scan_code "$1"
    scan_emit $'\n'
    scan_emit $'\x12'
}

scan_dollar_paren() {
    local third="${SCAN_CHARS[$((SCAN_I + 2))]}"
    local previous_sink=$SCAN_SUBSTITUTION_SINK
    scan_context_expects_code && SCAN_SUBSTITUTION_SINK=1
    if [ "$third" = '(' ]; then
        # $(( arithmetic )). Command substitutions inside it still run.
        SCAN_I=$((SCAN_I + 3))
        scan_arith
        SCAN_SUBSTITUTION_SINK=$previous_sink
        return 0
    fi
    SCAN_I=$((SCAN_I + 2))
    scan_substitution_body paren
    SCAN_SUBSTITUTION_SINK=$previous_sink
}

# depth starts at 2 because the caller already consumed "$((".
# Quotes do not hide expansions here: bash runs them before evaluating.
scan_arith() {
    local depth=2
    while [ "$SCAN_I" -lt "$SCAN_N" ] && [ "$depth" -gt 0 ]; do
        local c="${SCAN_CHARS[$SCAN_I]}"
        local next="${SCAN_CHARS[$((SCAN_I + 1))]}"
        if [ "$c" = $'\\' ]; then
            local escaped="${SCAN_CHARS[$((SCAN_I + 1))]}"
            if [ "$escaped" != $'\n' ]; then
                case "$escaped" in
                    ' '|$'\t') scan_emit $'\x07' ;;
                    *) scan_emit "$escaped" ;;
                esac
            fi
            SCAN_I=$((SCAN_I + 2))
            continue
        fi
        if [ "$c" = '$' ] && [ "$next" = '(' ]; then
            scan_dollar_paren
            continue
        fi
        if [ "$c" = '`' ]; then
            SCAN_I=$((SCAN_I + 1))
            scan_substitution_body btick
            continue
        fi
        if [ "$c" = '(' ]; then
            depth=$((depth + 1))
        elif [ "$c" = ')' ]; then
            depth=$((depth - 1))
        fi
        SCAN_I=$((SCAN_I + 1))
    done
}

scan_parse_heredoc_op() {
    # SCAN_I points at the first '<'.
    SCAN_I=$((SCAN_I + 2))
    local tabs=0
    if [ "${SCAN_CHARS[$SCAN_I]}" = '-' ]; then
        tabs=1
        SCAN_I=$((SCAN_I + 1))
    fi
    while [ "$SCAN_I" -lt "$SCAN_N" ]; do
        local c="${SCAN_CHARS[$SCAN_I]}"
        case "$c" in
            ' '|$'\t') SCAN_I=$((SCAN_I + 1)) ;;
            *) break ;;
        esac
    done
    local quoted=0 delim="" c q
    while [ "$SCAN_I" -lt "$SCAN_N" ]; do
        c="${SCAN_CHARS[$SCAN_I]}"
        case "$c" in
            ' '|$'\t'|$'\n'|'|'|'&'|';'|'<'|'>'|'('|')') break ;;
            "'"|'"')
                quoted=1
                q="$c"
                SCAN_I=$((SCAN_I + 1))
                while [ "$SCAN_I" -lt "$SCAN_N" ] && [ "${SCAN_CHARS[$SCAN_I]}" != "$q" ]; do
                    delim+="${SCAN_CHARS[$SCAN_I]}"
                    SCAN_I=$((SCAN_I + 1))
                done
                [ "${SCAN_CHARS[$SCAN_I]}" = "$q" ] && SCAN_I=$((SCAN_I + 1))
                ;;
            $'\\')
                quoted=1
                SCAN_I=$((SCAN_I + 1))
                [ "$SCAN_I" -lt "$SCAN_N" ] && delim+="${SCAN_CHARS[$SCAN_I]}"
                SCAN_I=$((SCAN_I + 1))
                ;;
            *) delim+="$c"; SCAN_I=$((SCAN_I + 1)) ;;
        esac
    done
    # An explicitly empty delimiter (<<'') is valid. A blank line ends it.
    if [ -n "$delim" ] || [ "$quoted" -eq 1 ]; then
        H_DELIM+=("$delim")
        H_QUOTED+=("$quoted")
        H_TABS+=("$tabs")
        H_LEVEL+=("$SCAN_DEPTH")
    fi
    scan_append_literal_gap
}

# True when $1 ends in an odd number of backslashes.
line_continues() {
    case "$1" in *'\') ;; *) return 1 ;; esac
    local tail="${1##*[!\\]}"
    [ $((${#tail} % 2)) -eq 1 ]
}

scan_read_line() {
    SCAN_LINE=""
    if [ "$SCAN_I" -ge "$SCAN_N" ]; then
        return 1
    fi
    while [ "$SCAN_I" -lt "$SCAN_N" ] && [ "${SCAN_CHARS[$SCAN_I]}" != $'\n' ]; do
        SCAN_LINE+="${SCAN_CHARS[$SCAN_I]}"
        SCAN_I=$((SCAN_I + 1))
    done
    if [ "$SCAN_I" -lt "$SCAN_N" ] && [ "${SCAN_CHARS[$SCAN_I]}" = $'\n' ]; then
        SCAN_I=$((SCAN_I + 1))
    fi
    return 0
}

# Keep only the pipelines of a header line that own a heredoc, from the command
# that owns it onwards: in `cat <<EOF; bash` the shell does not read the body.
# Quotes, groups and compound commands can hide where a pipeline ends, so a
# header with any of those is kept whole. Sets HEREDOC_HEADER.
heredoc_pipelines() {
    local rest="$1" bare part
    local re="<<-?[[:space:]]*(\"[A-Za-z0-9_.-]+\"|'[A-Za-z0-9_.-]+'|\\\\[A-Za-z0-9_.-]+)"
    local compound='(^|[[:space:];|&])(if|then|else|elif|for|while|until|case|select|do|done|fi|esac)([[:space:];|&]|$)'
    HEREDOC_HEADER="$1"
    while [[ "$rest" =~ $re ]]; do
        rest=${rest/"${BASH_REMATCH[0]}"/<<EOF}
    done
    case "$rest" in
        *[\"\'\`\\\(\)\{\}#]*|*'<<<'*) return 0 ;;
    esac
    [[ "$rest" =~ $compound ]] && return 0
    bare=$rest
    bare=${bare//&>/>}
    bare=${bare//>&/>}
    bare=${bare//<&/<}
    bare=${bare//|&/|}
    bare=${bare//||/;}
    bare=${bare//&/;}
    HEREDOC_HEADER=""
    while [ -n "$bare" ]; do
        part=${bare%%;*}
        case "$bare" in *';'*) bare=${bare#*;} ;; *) bare="" ;; esac
        while [[ "$part" = *'<<'* ]] && [[ "${part%%|*}" != *'<<'* ]]; do
            part=${part#*|}
        done
        [[ "$part" = *'<<'* ]] && HEREDOC_HEADER+="$part;"
    done
}

heredoc_receiver() {
    local header="$1" seg i n word base first python_index override
    HEREDOC_SHELL=0
    HEREDOC_PYTHON=0
    # Set when an interpreter without SAFE_INSTALL_OVERRIDE=1 reads the body.
    HEREDOC_UNAUTHORIZED=0
    # `bash<<EOF` and `python3 -<<EOF` are two words. Every shell name ends in sh.
    header=${header//sh<</sh <<}
    header=${header//-<</- <<}
    if [ "$SCAN_SUBSTITUTION_SINK" -eq 1 ] && [[ "$header" = *"cat <<"* ]]; then
        HEREDOC_SHELL=1
        HEREDOC_UNAUTHORIZED=1
    fi
    # The commands in >(...) read what this line writes, like a pipe.
    if [[ "$header" = *'>('* ]]; then
        header=${header//\>\(/|}
        header=${header//\)/ }
    fi
    heredoc_pipelines "$header"
    split_segments "$HEREDOC_HEADER"
    for seg in "${SEGMENTS[@]}"; do
        segment_command_words "$seg"
        n=${#WORDS[@]}
        [ "$n" -eq 0 ] && continue
        word_unquote "${WORDS[0]}"
        first=${WORD_VALUE##*/}
        if [ "$first" = "source" ] || [ "$first" = "." ]; then
            word_unquote "${WORDS[1]:-}"
            if [ "$WORD_VALUE" = "/dev/stdin" ] || [ "$WORD_VALUE" = "-" ]; then
                HEREDOC_SHELL=1
                HEREDOC_UNAUTHORIZED=1
            fi
        fi
        if [ "$first" = "cat" ] && [ "$SCAN_SUBSTITUTION_SINK" -eq 1 ]; then
            HEREDOC_SHELL=1
            HEREDOC_UNAUTHORIZED=1
        fi
        if prose_command "$first"; then
            [ "$HEREDOC_SHELL" -eq 1 ] || continue
        fi
        override=0
        for ((i = 0; i < n; i++)); do
            word_unquote "${WORDS[$i]}"
            word=$WORD_VALUE
            if [ "$word" = "SAFE_INSTALL_OVERRIDE=1" ]; then
                override=1
                continue
            fi
            base=${word##*/}
            case "$base" in
                sh|bash|dash|zsh|ksh|ash|fish)
                shell_reads_stdin "$i" || break
                HEREDOC_SHELL=1
                [ "$override" -eq 1 ] || HEREDOC_UNAUTHORIZED=1
                break
                ;;
                cat)
                if [ "$SCAN_SUBSTITUTION_SINK" -eq 1 ]; then
                    HEREDOC_SHELL=1
                    HEREDOC_UNAUTHORIZED=1
                    break
                fi
                ;;
                python|python[0-9]*|pypy|pypy[0-9]*)
                python_index=$((i + 1))
                while [ "$python_index" -lt "$n" ]; do
                    word_unquote "${WORDS[$python_index]}"
                    word=$WORD_VALUE
                    if [ "$word" = "-" ]; then
                        HEREDOC_PYTHON=1
                        [ "$override" -eq 1 ] || HEREDOC_UNAUTHORIZED=1
                        break
                    fi
                    python_index=$((python_index + 1))
                done
                ;;
            esac
        done
    done
}

# Index of the matching close paren. Quotes hide parens; the full scan
# still sees command substitutions inside those quotes.
end_of_parens() {
    local s="$1" j="$2" depth=0 c
    local n=${#s}
    END_POS=$n
    while [ "$j" -lt "$n" ]; do
        c=${s:j:1}
        if [ "$c" = '\' ]; then
            j=$((j + 2))
            continue
        fi
        if [ "$c" = "'" ]; then
            j=$((j + 1))
            while [ "$j" -lt "$n" ] && [ "${s:j:1}" != "'" ]; do
                j=$((j + 1))
            done
            j=$((j + 1))
            continue
        fi
        if [ "$c" = '"' ]; then
            j=$((j + 1))
            while [ "$j" -lt "$n" ] && [ "${s:j:1}" != '"' ]; do
                if [ "${s:j:1}" = '\' ]; then
                    j=$((j + 2))
                    continue
                fi
                j=$((j + 1))
            done
            j=$((j + 1))
            continue
        fi
        if [ "$c" = '(' ]; then
            depth=$((depth + 1))
        elif [ "$c" = ')' ]; then
            depth=$((depth - 1))
            if [ "$depth" -eq 0 ]; then
                END_POS=$j
                return 0
            fi
        fi
        j=$((j + 1))
    done
}

# Queue each $(...) and `...` in heredoc text. With "partial", text that ends
# inside a substitution is left in COLLECT_REST so later lines can close it.
collect_body_commands() {
    local line="$1" partial="${2:-}" i=0 c nxt j len rest plain
    local n=${#line}
    COLLECT_REST=""
    while [ "$i" -lt "$n" ]; do
        # Jump over literal text. Walking long bodies one character is slow.
        rest=${line:i}
        plain=${rest%%[\\\$\`]*}
        i=$((i + ${#plain}))
        [ "$i" -lt "$n" ] || break
        c=${line:i:1}
        if [ "$c" = '\' ]; then
            i=$((i + 2))
            continue
        fi
        nxt=${line:i+1:1}
        if [ "$c" = '$' ] && [ "$nxt" = '(' ]; then
            end_of_parens "$line" $((i + 1))
            if [ -n "$partial" ] && [ "$END_POS" -ge "$n" ]; then
                COLLECT_REST=${line:i}
                return 0
            fi
            len=$((END_POS - i + 1))
            scan_add_expansion "${line:i:len}"
            i=$((END_POS + 1))
            continue
        fi
        if [ "$c" = '`' ]; then
            j=$((i + 1))
            while [ "$j" -lt "$n" ]; do
                if [ "${line:j:1}" = '\' ]; then
                    j=$((j + 2))
                    continue
                fi
                if [ "${line:j:1}" = '`' ]; then
                    break
                fi
                j=$((j + 1))
            done
            if [ -n "$partial" ] && [ "$j" -ge "$n" ]; then
                COLLECT_REST=${line:i}
                return 0
            fi
            len=$((j - i - 1))
            scan_add_expansion "${line:i+1:len}"
            i=$((j + 1))
            continue
        fi
        i=$((i + 1))
    done
}

flush_pending_expansions() {
    local snip idx=0 out_start new_text
    while [ "$idx" -lt "${#EXP_SNIPS[@]}" ]; do
        snip=${EXP_SNIPS[$idx]}
        EXP_CURRENT_LEVEL=${EXP_LEVELS[$idx]:-0}
        idx=$((idx + 1))
        out_start=${#SCAN_OUT}
        scan_flush
        scan_load "$snip"
        SCAN_I=0
        SCAN_DEPTH=0
        H_DELIM=()
        H_QUOTED=()
        H_TABS=()
        H_LEVEL=()
        scan_emit $'\n'
        scan_code eof
        if scan_has_heredoc; then
            scan_consume_heredocs
        fi
        scan_emit $'\n'
        scan_flush
        new_text=${SCAN_OUT:out_start}
        collect_embedded_shell_scripts "$new_text"
    done
    EXP_CURRENT_LEVEL=0
}

scan_consume_heredocs() {
    local header body receiver
    if scan_peek_heredoc; then
        scan_flush
        local header_end=$((SCAN_I - 2)) header_start=$((SCAN_I - 2))
        while [ "$header_start" -ge 0 ] && [ "${SCAN_CHARS[$header_start]}" != $'\n' ]; do
            header_start=$((header_start - 1))
        done
        header_start=$((header_start + 1))
        header=""
        while [ "$header_start" -le "$header_end" ]; do
            header+="${SCAN_CHARS[$header_start]}"
            header_start=$((header_start + 1))
        done
        heredoc_receiver "$header"
        receiver=none
        [ "$HEREDOC_SHELL" -eq 1 ] && receiver=shell
        [ "$HEREDOC_PYTHON" -eq 1 ] && receiver=python
        # The override covers the interpreter it is set on, so its script is not
        # inspected. Substitutions in an unquoted body run in the outer shell
        # and are still collected below.
        [ "$HEREDOC_UNAUTHORIZED" -eq 1 ] || receiver=none
    fi
    while scan_peek_heredoc; do
        local delim="$HD_DELIM"
        local quoted="$HD_QUOTED"
        local tabs="$HD_TABS"
        local closed=0 open_text=""
        body=""
        while scan_read_line; do
            # Bash joins continued lines of an unquoted body before it looks for
            # the delimiter.
            if [ "$quoted" = "0" ]; then
                local folded="$SCAN_LINE"
                while line_continues "$folded" && scan_read_line; do
                    folded="${folded%?}$SCAN_LINE"
                done
                SCAN_LINE="$folded"
            fi
            local compare="$SCAN_LINE"
            if [ "$tabs" = "1" ]; then
                while [ "${compare:0:1}" = $'\t' ]; do
                    compare="${compare:1}"
                done
            fi
            if [ "$compare" = "$delim" ]; then
                scan_drop_peeked_heredoc
                closed=1
                break
            fi
            body+="$SCAN_LINE"$'\n'
            # Unquoted body: quotes are literal, but $(...) and backticks run, and
            # a substitution may span lines. Once one is left open, gather the
            # rest of the body and walk it once. Snippets are scanned later.
            if [ -n "$open_text" ]; then
                open_text+="$SCAN_LINE"$'\n'
            elif [ "$quoted" = "0" ]; then
                case "$SCAN_LINE" in
                    *'$('*|*'`'*)
                        collect_body_commands "$SCAN_LINE" partial
                        [ -n "$COLLECT_REST" ] && open_text="$COLLECT_REST"$'\n'
                        ;;
                esac
            fi
        done
        [ -n "$open_text" ] && collect_body_commands "$open_text"
        # EOF before the delimiter: drop it so the loop cannot spin.
        if [ "$closed" -eq 0 ] && scan_peek_heredoc; then
            scan_drop_peeked_heredoc
        fi
        # Bash also runs a body that ends at end of input without its delimiter.
        if [ "$receiver" = "shell" ]; then
            scan_add_expansion "$body"
        elif [ "$receiver" = "python" ] && [[ "$body" =~ (^|[^[:alnum:]_])(npm|npx|pnpm|yarn|pip3?|pipx|uv|cargo|gem|go|poetry|pipenv)([[:space:][:punct:]]+(-[[:alnum:]_-]+[[:space:][:punct:]]+)*)?(install|add|exec)([^[:alnum:]_]|$) ]]; then
            # Python stdin is executable code, not shell syntax. Fail closed
            # when a single line names a whole manager and install verb.
            scan_add_expansion "pip install <python-stdin-script>"
        fi
    done
}

scan_expansions_only() {
    while [ "$SCAN_I" -lt "$SCAN_N" ]; do
        local c="${SCAN_CHARS[$SCAN_I]}"
        local next="${SCAN_CHARS[$((SCAN_I + 1))]}"
        if [ "$c" = $'\\' ]; then
            local escaped="${SCAN_CHARS[$((SCAN_I + 1))]}"
            if [ "$escaped" != $'\n' ]; then
                case "$escaped" in
                    ' '|$'\t') scan_emit $'\x07' ;;
                    *) scan_emit "$escaped" ;;
                esac
            fi
            SCAN_I=$((SCAN_I + 2))
            continue
        fi
        if [ "$c" = '$' ] && [ "$next" = '(' ]; then
            scan_dollar_paren
            continue
        fi
        if [ "$c" = '`' ]; then
            SCAN_I=$((SCAN_I + 1))
            scan_substitution_body btick
            continue
        fi
        SCAN_I=$((SCAN_I + 1))
    done
}

# '#' starts a comment only at a word boundary. A quote glued on does not, and
# neither does an escaped character: `foo\ #` is one word.
scan_comment_starts() {
    if [ "$SCAN_I" -eq "$SCAN_WORD_GLUE" ]; then
        return 1
    fi
    if [ "$SCAN_I" -eq 0 ]; then
        return 0
    fi
    local prev="${SCAN_CHARS[$((SCAN_I - 1))]}"
    case "$prev" in
        [[:space:]]|'|'|'&'|';'|'('|'<'|'>') return 0 ;;
        *) return 1 ;;
    esac
}

# Give an unquoted redirection its own word, so `install>log` is not one word.
# A file-descriptor number stays attached to its operator: `2>log`.
scan_emit_redirection() {
    local op="$1" j=$((SCAN_I - 1))
    while [ "$j" -ge 0 ] && [[ "${SCAN_CHARS[$j]}" = [0-9] ]]; do
        j=$((j - 1))
    done
    if [ "$j" -eq $((SCAN_I - 1)) ]; then
        op=" $op"
    elif [ "$j" -ge 0 ]; then
        case "${SCAN_CHARS[$j]}" in
            [[:space:]]|'|'|'&'|';'|'('|'<'|'>') ;;
            *) op=" $op" ;;
        esac
    fi
    scan_emit "$op"
    SCAN_I=$((SCAN_I + ${#1}))
}

# Whether the elements of array $1 are only data in $cmd. Running the array runs
# its elements, so any other use of the name keeps them visible as a command.
# The one use allowed is a final echo or printf whose output goes nowhere else.
array_is_data() {
    local word="(^|[^A-Za-z0-9_])$1([^A-Za-z0-9_]|\$)"
    local assign="(^|[^A-Za-z0-9_])$1[+]?=[(](.*)\$"
    local printed=$'^[^()]*[)][[:space:];]+(echo|printf)[ \t][^;|&<>()`\n]*[[:space:]]*$'
    local before rest
    # Indirect expansion can reach the array without naming it.
    [[ "$cmd" = *'${!'* ]] && return 1
    [[ "$cmd" =~ $assign ]] || return 1
    rest=${BASH_REMATCH[2]}
    before=${cmd:0:$((${#cmd} - ${#BASH_REMATCH[0]}))}
    [[ "$before" =~ $word ]] && return 1
    [[ "$rest" =~ $word ]] || return 0
    [[ "$rest" =~ $printed ]]
}

scan_code() {
    local end_type="$1"
    local depth=0 in_array=0
    local array_start='(^|[[:space:];|&])([A-Za-z_][A-Za-z0-9_]*)[+]?=$'
    if [ "$end_type" = "paren" ]; then
        depth=1
    fi
    SCAN_DEPTH=$((SCAN_DEPTH + 1))
    while [ "$SCAN_I" -lt "$SCAN_N" ]; do
        local c="${SCAN_CHARS[$SCAN_I]}"
        local next="${SCAN_CHARS[$((SCAN_I + 1))]}"
        if [ "$end_type" = "btick" ] && [ "$c" = '`' ]; then
            SCAN_I=$((SCAN_I + 1))
            SCAN_DEPTH=$((SCAN_DEPTH - 1))
            return 0
        fi
        # Keep array elements in the assignment word. Substitutions still
        # recurse into scan_code with their own command and array context.
        if [ "$c" = '(' ] && [ "$SCAN_I" -gt 0 ] && [ "${SCAN_CHARS[$((SCAN_I - 1))]}" = '=' ]; then
            scan_flush
            if [[ "$SCAN_OUT" =~ $array_start ]] && array_is_data "${BASH_REMATCH[2]}"; then
                in_array=1
                SCAN_I=$((SCAN_I + 1))
                continue
            fi
        fi
        if [ "$in_array" -eq 1 ]; then
            case "$c" in
                ')') in_array=0; scan_append_literal_gap; SCAN_I=$((SCAN_I + 1)); continue ;;
                ' '|$'\t'|$'\n') scan_emit $'\x07'; SCAN_I=$((SCAN_I + 1)); continue ;;
            esac
        fi
        if [ "$end_type" = "paren" ] && [ "$c" = ')' ]; then
            depth=$((depth - 1))
            SCAN_I=$((SCAN_I + 1))
            if [ "$depth" -eq 0 ]; then
                SCAN_DEPTH=$((SCAN_DEPTH - 1))
                return 0
            fi
            scan_append_literal_gap
            continue
        fi
        if [ "$end_type" = "paren" ] && [ "$c" = '(' ]; then
            depth=$((depth + 1))
            scan_append_literal_gap
            SCAN_I=$((SCAN_I + 1))
            continue
        fi
        if [ "$c" = $'\\' ]; then
            local escaped="${SCAN_CHARS[$((SCAN_I + 1))]}"
            if [ "$escaped" != $'\n' ]; then
                case "$escaped" in
                    ' '|$'\t') scan_emit $'\x07' ;;
                    # An escaped separator is an argument, as in `find -exec ... \;`.
                    ';') scan_emit $'\x08' ;;
                    '|') scan_emit $'\x10' ;;
                    '&') scan_emit $'\x0b' ;;
                    *) scan_emit "$escaped" ;;
                esac
                SCAN_WORD_GLUE=$((SCAN_I + 2))
            elif ! scan_comment_starts; then
                # A line continuation joins the word before it to what follows.
                SCAN_WORD_GLUE=$((SCAN_I + 2))
            fi
            SCAN_I=$((SCAN_I + 2))
            continue
        fi
        if [ "$c" = '$' ] && [ "$next" = "'" ]; then
            scan_emit $'\x06'
            SCAN_I=$((SCAN_I + 2))
            scan_skip_dollar_single
            continue
        fi
        if [ "$c" = '$' ] && [ "$next" = '(' ]; then
            scan_dollar_paren
            continue
        fi
        if [ "$c" = '`' ]; then
            SCAN_I=$((SCAN_I + 1))
            scan_substitution_body btick
            continue
        fi
        if [ "$c" = "'" ]; then
            scan_emit $'\x06'
            SCAN_I=$((SCAN_I + 1))
            scan_skip_single
            continue
        fi
        if [ "$c" = '"' ]; then
            scan_emit $'\x06'
            SCAN_I=$((SCAN_I + 1))
            scan_double
            continue
        fi
        if [ "$c" = '#' ] && scan_comment_starts; then
            while [ "$SCAN_I" -lt "$SCAN_N" ] && [ "${SCAN_CHARS[$SCAN_I]}" != $'\n' ]; do
                SCAN_I=$((SCAN_I + 1))
            done
            continue
        fi
        if [ "$c" = '<' ] && [ "$next" = '<' ] && [ "${SCAN_CHARS[$((SCAN_I + 2))]}" = '<' ]; then
            scan_emit ' <<< '
            SCAN_I=$((SCAN_I + 3))
            continue
        fi
        if [ "$c" = '<' ] && [ "$next" = '<' ]; then
            scan_parse_heredoc_op
            continue
        fi
        # (( arithmetic command )). bash runs expansions inside it, quotes too.
        if [ "$c" = '(' ] && [ "$next" = '(' ]; then
            SCAN_I=$((SCAN_I + 2))
            scan_arith
            continue
        fi
        # <(...) and >(...) run. Same as $(...): the inner command is executed.
        if { [ "$c" = '<' ] || [ "$c" = '>' ]; } && [ "$next" = '(' ]; then
            local previous_sink=$SCAN_SUBSTITUTION_SINK
            scan_context_expects_code process && SCAN_SUBSTITUTION_SINK=1
            SCAN_I=$((SCAN_I + 2))
            scan_emit $'\x0d'
            scan_emit $'\n'
            scan_code paren
            scan_emit $'\n'
            scan_emit $'\x0e'
            SCAN_SUBSTITUTION_SINK=$previous_sink
            continue
        fi
        case "$c$next" in
            '&>'|'>>'|'>&'|'<>'|'<&') scan_emit_redirection "$c$next"; continue ;;
            '>'*|'<'*) scan_emit_redirection "$c"; continue ;;
        esac
        if [ "$c" = $'\n' ]; then
            scan_emit $'\n'
            SCAN_I=$((SCAN_I + 1))
            scan_consume_heredocs
            continue
        fi
        case "$c" in
            ')')
                # case-arm ')' starts a new simple command: case x in a) pip install
                scan_emit $'\n'
                SCAN_I=$((SCAN_I + 1))
                ;;
            '('|'{'|'}')
                # Own word, so `coproc NAME { ... }` stays distinct from a simple
                # command, and a glued `{pip` still classifies pip.
                scan_emit " $c "
                SCAN_I=$((SCAN_I + 1))
                ;;
            *)
                scan_emit "$c"
                SCAN_I=$((SCAN_I + 1))
                ;;
        esac
    done
    SCAN_DEPTH=$((SCAN_DEPTH - 1))
}

trim_ws() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    TRIMMED="$s"
}

segment_command_words() {
    WORDS=()
    local seg="$1"
    local old_ifs=$IFS
    set -f
    IFS=$' \t'
    # shellcheck disable=SC2206
    WORDS=($seg)
    set +f
    IFS=$old_ifs
}

# Drop redirections from WORDS so they cannot sit between a command and its
# arguments. Quoted operators start with a quote marker and are kept.
# "keep-herestring" leaves `<<< text` for callers that inspect it.
strip_redirections() {
    local keep="${1:-}" word skip=0 kept=()
    local re='^[0-9]*(&>|>>|>&|<>|<&|<<<|>|<)(.*)$'
    for word in "${WORDS[@]+"${WORDS[@]}"}"; do
        if [ "$skip" -eq 1 ]; then
            skip=0
            # `&>> log` reaches here as `&>` then `>`.
            [[ "$word" =~ $re ]] && [ -z "${BASH_REMATCH[2]}" ] && skip=1
            continue
        fi
        if [ "$keep" = "keep-herestring" ] && [ "$word" = "<<<" ]; then
            kept+=("$word")
            continue
        fi
        if [[ "$word" =~ $re ]]; then
            [ -z "${BASH_REMATCH[2]}" ] && skip=1
            continue
        fi
        kept+=("$word")
    done
    WORDS=("${kept[@]+"${kept[@]}"}")
}

is_shell_name() {
    case "$1" in
        sh|bash|dash|zsh|ksh|ash|fish) return 0 ;;
    esac
    return 1
}

# Bash accepts long options with one dash, and -o can occur inside a
# short-option cluster. Skip these and their operands as a unit when
# locating either a script filename or a command string. $2 indexes the
# first possible operand in WORDS.
bash_option_span() {
    case "$1" in
        --rcfile|--init-file|-rcfile|-init-file) OPTION_SPAN=2 ;;
        -login|-noprofile|-norc|-noediting|-posix|-restricted|-verbose) OPTION_SPAN=1 ;;
        --*|-*[cs]*) return 1 ;;
        [-+]*[oO]*)
            local names="${1//[^oO]/}" j=$2 redir='^[0-9]*(&>|<|>)'
            OPTION_SPAN=1
            while [ "$OPTION_SPAN" -le "${#names}" ] && [ "$j" -lt "${#WORDS[@]}" ]; do
                # A redirection is never an option name. Bash can read
                # stdin even if the last -o has no name.
                [[ "${WORDS[$j]}" =~ $redir ]] && break
                word_unquote "${WORDS[$j]}"
                # Leave expansions for shell_reads_stdin. They can span
                # several scanner words but are not several option names.
                case "$WORD_VALUE" in [-+]*|*'$'*|'{'|'}') break ;; esac
                OPTION_SPAN=$((OPTION_SPAN + 1))
                j=$((j + 1))
            done
            ;;
        *) return 1 ;;
    esac
}

# False only for a named script. Otherwise inspect possible program sources
# such as stdin and -c. WORDS may be raw text or scanner output.
shell_reads_stdin() {
    local i=$(($1 + 1)) n=${#WORDS[@]} word options=1 shell
    word_unquote "${WORDS[$1]:-}"
    shell=${WORD_VALUE##*/}
    local re='^[0-9]*(<<<|<<-|<<|&>>|&>|>>|>&|>\||<>|<&|<|>)(.*)$'
    while [ "$i" -lt "$n" ]; do
        word=${WORDS[$i]}
        i=$((i + 1))
        if [[ "$word" =~ $re ]]; then
            [ -z "${BASH_REMATCH[2]}" ] && i=$((i + 1))
            continue
        fi
        word_unquote "$word"
        word=${WORD_VALUE//[\"\']/}
        case "$word" in
            '') continue ;;
            # Not known until the command runs.
            *'$'*|*'`'*|*'\'*) return 0 ;;
            # The scanner can split a parameter expansion into brace
            # tokens. Neither token proves we have a script filename.
            '{'|'}') [ "$shell" = bash ] && return 0 ;;
            -|--) options=0; continue ;;
        esac
        if [ "$options" -eq 1 ]; then
            if [ "$shell" = bash ] && bash_option_span "$word" "$i"; then
                i=$((i + OPTION_SPAN - 1))
                continue
            fi
            case "$word" in
                --rcfile|--init-file) i=$((i + 1)); continue ;;
                --*) continue ;;
                -*[cs]*) return 0 ;;
                [-+]*[oO]) i=$((i + 1)); continue ;;
                [-+]*) continue ;;
            esac
        fi
        case "$word" in
            /dev/stdin|/dev/fd/0|/proc/self/fd/0) return 0 ;;
        esac
        return 1
    done
    return 0
}

# Git subcommands that treat their arguments as text, paths or revisions. Others,
# such as `submodule foreach` and aliases, may run a command. $1 is git's index.
git_text_command() {
    local i=$(($1 + 1)) n=${#WORDS[@]}
    while [ "$i" -lt "$n" ]; do
        word_unquote "${WORDS[$i]}"
        case "$WORD_VALUE" in
            -C) i=$((i + 2)) ;;
            --no-pager|-P|-p|--paginate) i=$((i + 1)) ;;
            commit|tag|log|grep|add|show|diff|notes|stash|branch|checkout|switch|restore|status|blame|shortlog|merge|revert|cherry-pick|reset|push|pull|fetch|rm|mv|ls-files|rev-parse|rev-list)
                return 0
                ;;
            *) return 1 ;;
        esac
    done
    return 1
}

# Commands that run another command named in their arguments.
is_command_wrapper() {
    case "$1" in
        sudo|doas|env|command|exec|builtin|timeout|nice|ionice|nohup|setsid|stdbuf|time|xargs|parallel|flock|chroot|unshare|arch|caffeinate|busybox|script|ssh|su|watch|docker|podman|kubectl|find|git|conda|pixi|pyenv|direnv|bundle|nix)
            return 0
            ;;
    esac
    return 1
}

# Find the executable in WORDS. Sets SEG_EXEC, SEG_EXEC_INDEX and SEG_OVERRIDE.
segment_executable() {
    local i=0 n=${#WORDS[@]}
    SEG_EXEC=""
    SEG_OVERRIDE=0
    while [ "$i" -lt "$n" ]; do
        word_unquote "${WORDS[$i]}"
        if word_is_assignment "${WORDS[$i]}"; then
            [ "$WORD_VALUE" = "SAFE_INSTALL_OVERRIDE=1" ] && SEG_OVERRIDE=1
            i=$((i + 1))
            continue
        fi
        case "$WORD_VALUE" in
            if|then|else|elif|for|do|while|until|case|select|'!'|'('|')'|'{'|'}'|coproc)
                i=$((i + 1))
                continue
                ;;
        esac
        SEG_EXEC=${WORD_VALUE##*/}
        break
    done
    SEG_EXEC_INDEX=$i
}

# Step past wrappers that only run the next word, starting at index $1. Sets
# UNWRAPPED_INDEX. Any option stops the walk: it may take a value, so the word
# after it is not known to be the command.
unwrap_command() {
    local i="$1" n=${#WORDS[@]} base
    while [ "$i" -lt "$n" ]; do
        word_unquote "${WORDS[$i]}"
        base=${WORD_VALUE##*/}
        case "$base" in
            env)
                i=$((i + 1))
                while [ "$i" -lt "$n" ] && word_is_assignment "${WORDS[$i]}"; do
                    i=$((i + 1))
                done
                ;;
            sudo|doas|command|builtin|exec|nohup|setsid|nice|time) i=$((i + 1)) ;;
            *) break ;;
        esac
    done
    UNWRAPPED_INDEX=$i
}

# Find the command whose output a shell reads. Behind a wrapper with options,
# as in `find . -exec echo ...`, take the first word that names a printer.
printing_command() {
    local i n=${#WORDS[@]}
    segment_executable
    unwrap_command "$SEG_EXEC_INDEX"
    [ "$UNWRAPPED_INDEX" -lt "$n" ] || return 0
    word_unquote "${WORDS[$UNWRAPPED_INDEX]}"
    is_command_wrapper "${WORD_VALUE##*/}" || [ "$UNWRAPPED_INDEX" -gt "$SEG_EXEC_INDEX" ] || return 0
    for ((i = UNWRAPPED_INDEX; i < n; i++)); do
        word_unquote "${WORDS[$i]}"
        case "${WORD_VALUE##*/}" in
            echo|printf|cat) UNWRAPPED_INDEX=$i; return 0 ;;
        esac
    done
}

# Set PRINTED to the text that `$2` (echo, printf or cat) writes, given its
# operands from WORDS[$1]. Only plain %s formats are expanded. Anything else is
# joined with spaces.
printed_text() {
    local i n=${#WORDS[@]} args=() rest
    for ((i = $1; i < n; i++)); do
        word_unquote "${WORDS[$i]}"
        args+=("$WORD_VALUE")
    done
    PRINTED=""
    [ "${#args[@]}" -eq 0 ] && return 0
    if [ "$2" = "printf" ]; then
        # The Bash builtin's `-v name` assigns the text and prints nothing. A
        # path or a wrapper can name another printf, so those are still read.
        word_unquote "${WORDS[$(($1 - 1))]}"
        if [ "${args[0]}" = "-v" ] && [ "$WORD_VALUE" = "printf" ] && [ $(($1 - 1)) -eq "$SEG_EXEC_INDEX" ]; then
            return 0
        fi
        [ "${args[0]}" = "--" ] && args=("${args[@]:1}")
        rest=${args[0]:-}
        rest=${rest//%%/}
        rest=${rest//%s/}
        rest=${rest//\\n/}
        rest=${rest//\\t/}
        case "$rest" in
            -*|*%*|*\\*) ;;
            *)
                # shellcheck disable=SC2059
                printf -v PRINTED "${args[@]}"
                return 0
                ;;
        esac
    fi
    PRINTED="${args[*]}"
}

word_unquote() {
    local word="$1"
    word="${word//$'\x07'/ }"
    word="${word//$'\x08'/;}"
    word="${word//$'\x10'/|}"
    word="${word//$'\x0b'/&}"
    word="${word//$'\x0c'/$'\n'}"
    word="${word//$'\x06'/}"
    WORD_VALUE="$word"
}

# Whether the shell at WORDS[$1] is exactly `bash -n -c SCRIPT`, which reads the
# script without running it. Any other option can turn that off again: Bash still
# reads options after -c, so `bash -n -c +n SCRIPT` runs.
bash_syntax_check() {
    [ "${#WORDS[@]}" -eq $(($1 + 4)) ] || return 1
    arg_is "$(($1 + 1))" "-n" && arg_is "$(($1 + 2))" "-c" || return 1
    word_unquote "${WORDS[$(($1 + 3))]}"
    [[ "$WORD_VALUE" = [A-Za-z]* ]]
}

# Whether the words after Bash at WORDS[$1] are data for a program that is named
# here: a script file, or a -c script that is one echo or printf.
bash_arguments_are_data() {
    local prints='^(echo|printf)[[:blank:]][^;|&<>()`]*$'
    word_unquote "${WORDS[$1]}"
    [ "${WORD_VALUE##*/}" = "bash" ] || return 1
    shell_reads_stdin "$1" || return 0
    arg_is "$(($1 + 1))" "-c" || return 1
    # What it prints may reach another shell.
    case "$cmd" in *'|'*|*'`'*|*'$('*|*'<('*|*'>('*) return 1 ;; esac
    word_unquote "${WORDS[$(($1 + 2))]:-}"
    [[ "$WORD_VALUE" != *$'\n'* && "$WORD_VALUE" =~ $prints ]]
}

# Queue the script text one simple command hands to a shell. Each command in a
# list is checked on its own, so `true && bash -c '...'` is not skipped.
collect_simple_command_scripts() {
    local i n word base token shell_index
    segment_command_words "$1"
    strip_redirections keep-herestring
    n=${#WORDS[@]}
    segment_executable
    [ "$SEG_OVERRIDE" -eq 1 ] && return 0
    [ "$SEG_EXEC" = "git" ] && git_text_command "$SEG_EXEC_INDEX" && return 0
    case "$SEG_EXEC" in
        eval|source|.) ;;
        *) is_shell_name "$SEG_EXEC" || is_command_wrapper "$SEG_EXEC" || return 0 ;;
    esac
    i=$SEG_EXEC_INDEX
    while [ "$i" -lt "$n" ]; do
        word_unquote "${WORDS[$i]}"
        word=$WORD_VALUE
        # `env SAFE_INSTALL_OVERRIDE=1 bash -c ...` is an explicit override too.
        if [ "$word" = "SAFE_INSTALL_OVERRIDE=1" ] && word_is_assignment "${WORDS[$i]}"; then
            return 0
        fi
        base=${word##*/}
        case "$base" in
            sh|bash|dash|zsh|ksh|ash|fish)
                shell_index=$i
                # Only use Bash's filename rule for a direct Bash invocation.
                # Other shells and wrappers have their own option operands.
                if [ "$base" = bash ] && [ "$i" -eq "$SEG_EXEC_INDEX" ] && ! shell_reads_stdin "$i"; then
                    return 0
                fi
                if [ "$base" = bash ] && [ "$i" -eq "$SEG_EXEC_INDEX" ] && bash_syntax_check "$i"; then
                    return 0
                fi
                i=$((i + 1))
                while [ "$i" -lt "$n" ]; do
                    word_unquote "${WORDS[$i]}"
                    word=$WORD_VALUE
                    if [ "$base" = bash ] && bash_option_span "$word" "$((i + 1))"; then
                        i=$((i + OPTION_SPAN))
                        continue
                    fi
                    if [ "$word" = "-c" ] || [ "$word" = "--command" ] || [[ "$word" =~ ^-[^-]*c ]]; then
                        i=$((i + 1))
                        # Options may also follow -c. The script comes after them.
                        while [ "$i" -lt "$n" ]; do
                            word_unquote "${WORDS[$i]}"
                            case "$WORD_VALUE" in
                                --) i=$((i + 1)); break ;;
                                [-+]?*)
                                    bash_option_span "$WORD_VALUE" "$((i + 1))" || OPTION_SPAN=1
                                    i=$((i + OPTION_SPAN))
                                    ;;
                                *) break ;;
                            esac
                        done
                        if [ "$i" -lt "$n" ]; then
                            word_unquote "${WORDS[$i]}"
                            scan_add_embedded_script "$WORD_VALUE"
                        fi
                        # Later words are positional arguments. Only find can
                        # start another command, with a second -exec.
                        [ "$SEG_EXEC" = "find" ] || return 0
                        break
                    elif [ "$word" = "<<<" ] && [ $((i + 1)) -lt "$n" ]; then
                        if shell_reads_stdin "$shell_index"; then
                            word_unquote "${WORDS[$((i + 1))]}"
                            scan_add_embedded_script "$WORD_VALUE"
                        fi
                        break
                    fi
                    i=$((i + 1))
                done
                ;;
            source|.)
                # Operands are a filename and positional arguments. A
                # here-string can still be the script, through /dev/stdin.
                if [ "$i" -eq "$SEG_EXEC_INDEX" ] && shell_reads_stdin "$i"; then
                    while [ $((i + 1)) -lt "$n" ]; do
                        if [ "${WORDS[$i]}" = "<<<" ]; then
                            word_unquote "${WORDS[$((i + 1))]}"
                            scan_add_embedded_script "$WORD_VALUE"
                        fi
                        i=$((i + 1))
                    done
                fi
                ;;
            eval|su|script|ssh|watch)
                token=""
                i=$((i + 1))
                while [ "$i" -lt "$n" ]; do
                    word_unquote "${WORDS[$i]}"
                    [ -n "$token" ] && token+=" "
                    token+="$WORD_VALUE"
                    i=$((i + 1))
                done
                [ -n "$token" ] && scan_add_embedded_script "$token"
                ;;
        esac
        i=$((i + 1))
    done
}

# Whether $1 names an install anywhere, ignoring shell structure. Used only for
# text that reaches a shell in a way the scanner cannot follow.
mentions_install() {
    local unsafe='(^|[[:space:];&|`(])(npm[[:space:]]+(install|i|add|create)([[:space:];&|<>)]|$)|npm[[:space:]]+exec[[:space:]]|npx[[:space:]]+[^-]|pnpm[[:space:]]+(add|install)([[:space:];&|<>)]|$)|yarn[[:space:]]+(add|install)([[:space:];&|<>)]|$)|pip[[:space:]]+install([[:space:];&|<>)]|$)|pipx[[:space:]]+install([[:space:];&|<>)]|$)|uv[[:space:]]+add([[:space:];&|<>)]|$)|uv[[:space:]]+pip[[:space:]]+install([[:space:];&|<>)]|$)|cargo[[:space:]]+install([[:space:];&|<>)]|$)|gem[[:space:]]+install([[:space:];&|<>)]|$)|go[[:space:]]+install[[:space:]]+[a-zA-Z])'
    [[ "$1" =~ $unsafe ]]
}

# Whether the command runs text that it builds: the output of a substitution in
# command position, or text given to eval, source or a shell by substitution,
# here-string or process substitution. The scanner follows the simple cases. For
# the rest, an install named anywhere in the command is blocked, so the gate is
# never looser than plain pattern matching when generated text can run.
runs_generated_text() {
    local shells='(^|[[:space:];|&({/"])(ba|da|z|k|a|fi)?sh([[:space:]<>)]|$)'
    local readers='(^|[[:space:];|&({])(eval|source|[.])[[:space:]]'
    local command='(^|[;&|({!]|[[:space:]](then|do|else|time|sudo|env|exec|command))[[:space:]]*"?([$][(]|`)'
    local assigned='(^|[[:space:];&|(])([A-Za-z_][A-Za-z0-9_]*)="?([$][(]|`)'
    local rest="$1" name run
    if [[ "$1" =~ $shells || "$1" =~ $readers ]]; then
        case "$1" in *'$('*|*'`'*|*'<('*|*'>('*) return 0 ;; esac
    fi
    [[ "$1" =~ $command ]] && return 0
    # x=$(...); $x
    while [[ "$rest" =~ $assigned ]]; do
        name=${BASH_REMATCH[2]}
        rest=${rest#*"${BASH_REMATCH[0]}"}
        run="(^|[;&|({!]|[[:space:]](then|do|else|time|sudo|env|exec|command))[[:space:]]*\"?[$][{]?$name"
        [[ "$rest" =~ $run ]] && return 0
    done
    return 1
}

collect_embedded_shell_scripts() {
    local text="$1" line token word base i n previous previous_piped first payload simple piped resolved
    # Per substitution depth: whether an interpreter reads its output, and
    # whether its current simple command reads substituted text as code.
    local depth=0 opens continued command_sink
    local output_is_code=(0) reads_code=(0) prints=(0)
    while IFS= read -r line; do
        continued=0
        opens=0
        case "$line" in
            $'\x12'*|$'\x0e'*)
                continued=1
                [ "$depth" -gt 0 ] && depth=$((depth - 1))
                ;;
        esac
        case "$line" in *$'\x11'|*$'\x0d') opens=1 ;; esac
        line=${line//[$'\x11\x12']/}
        # More arguments of an echo that a substitution interrupted.
        if [ "$continued" -eq 1 ] && [ "${prints[$depth]}" -eq 1 ]; then
            line="echo ${line#$'\x0e'}"
        fi
        segment_command_words "$line"
        n=${#WORDS[@]}
        first=""
        if [ "${output_is_code[$depth]}" -eq 1 ]; then
            printing_command
            if [ "$UNWRAPPED_INDEX" -lt "$n" ]; then
                word_unquote "${WORDS[$UNWRAPPED_INDEX]}"
                first=${WORD_VALUE##*/}
            fi
        fi
        if [ "${output_is_code[$depth]}" -eq 1 ] && [[ "$first" =~ ^(echo|printf)$ ]]; then
            printed_text "$((UNWRAPPED_INDEX + 1))" "$first"
            payload=$PRINTED
            if [[ "$payload" =~ (npm|npx|pnpm|yarn|pip|uv|cargo|gem|go|poetry) ]]; then
                scan_add_embedded_script "$payload"
                # Unquoted, `eval $(printf '%s\n' pip install x)` joins lines.
                case "$payload" in
                    *$'\n'*) scan_add_embedded_script "${payload//$'\n'/ }" ;;
                esac
            fi
        fi
        # A substitution that ends this line belongs to its last simple command.
        split_segments "$line"
        segment_command_words "${SEGMENTS[$((${#SEGMENTS[@]} - 1))]}"
        n=${#WORDS[@]}
        segment_executable
        command_sink=0
        # Text after a substitution continues the command that contains it.
        if [ "$continued" -eq 1 ] && [ "${#SEGMENTS[@]}" -eq 1 ]; then
            command_sink=${reads_code[$depth]}
        fi
        case "$SEG_EXEC" in
            eval) command_sink=1 ;;
            source|.)
                # Only a substituted file or here-string is read as code.
                [[ "${WORDS[*]}" = *$'\x0d'* || "${WORDS[*]}" = *'<<<'* ]] && command_sink=1
                ;;
            sh|bash|dash|zsh|ksh|ash|fish)
                # A process substitution can supply the script itself.
                if [[ "${WORDS[*]}" = *$'\x0d'* ]]; then
                    command_sink=1
                elif [ "$SEG_EXEC" = bash ]; then
                    # Classify Bash's argv just as collect_simple_command_scripts
                    # does. Redirections are not shell option operands.
                    strip_redirections keep-herestring
                    n=${#WORDS[@]}
                    segment_executable
                fi
                if [ "$command_sink" -eq 0 ] &&
                    { [ "$SEG_EXEC" != bash ] || shell_reads_stdin "$SEG_EXEC_INDEX"; }; then
                    for ((i = SEG_EXEC_INDEX + 1; i < n; i++)); do
                        word_unquote "${WORDS[$i]}"
                        if [ "$WORD_VALUE" = "-c" ] || [ "$WORD_VALUE" = "--command" ] || [[ "$WORD_VALUE" =~ ^-[^-]*c ]]; then
                            command_sink=1
                            break
                        fi
                    done
                fi
                ;;
        esac
        reads_code[depth]=$command_sink
        if [ "$opens" -eq 1 ]; then
            prints[depth]=0
            printing_command
            if [ "$UNWRAPPED_INDEX" -lt "$n" ]; then
                word_unquote "${WORDS[$UNWRAPPED_INDEX]}"
                case "${WORD_VALUE##*/}" in echo|printf) prints[depth]=1 ;; esac
            fi
            [ "${output_is_code[$depth]}" -eq 1 ] && command_sink=1
            depth=$((depth + 1))
            output_is_code[depth]=$command_sink
            reads_code[depth]=0
            prints[depth]=0
        fi
        # Mark the segment after a real pipe. Output of `echo x; bash` or
        # `echo x & bash` never reaches the shell.
        token=${line//||/;}
        token=${token//|&/|}
        token=${token//>|/>}
        split_segments "${token//|/|$'\x0f'}"
        previous=""
        previous_piped=0
        for token in "${SEGMENTS[@]}"; do
            piped=0
            case "$token" in $'\x0f'*) piped=1; token=${token#?} ;; esac
            segment_command_words "$token"
            n=${#WORDS[@]}
            if [ "$piped" -eq 1 ] && [ -n "$previous" ] && [ "$n" -gt 0 ]; then
                # Only the receiver's executable, or the command a wrapper runs,
                # reads the piped text as code. `grep bash` does not.
                local receiver_shell=0
                segment_executable
                if [ "$SEG_OVERRIDE" -eq 1 ]; then
                    # An override on the receiver covers the script it reads.
                    :
                elif is_shell_name "$SEG_EXEC"; then
                    shell_reads_stdin "$SEG_EXEC_INDEX" && receiver_shell=1
                elif is_command_wrapper "$SEG_EXEC"; then
                    for ((i = SEG_EXEC_INDEX + 1; i < n; i++)); do
                        word_unquote "${WORDS[$i]}"
                        [ "$WORD_VALUE" = "SAFE_INSTALL_OVERRIDE=1" ] && break
                        if is_shell_name "${WORD_VALUE##*/}"; then
                            shell_reads_stdin "$i" && receiver_shell=1
                            break
                        fi
                    done
                fi
                if [ "$receiver_shell" -eq 1 ]; then
                    resolved=0
                    segment_command_words "$previous"
                    printing_command
                    if [ "$UNWRAPPED_INDEX" -lt "${#WORDS[@]}" ]; then
                        word_unquote "${WORDS[$UNWRAPPED_INDEX]}"
                        first=${WORD_VALUE##*/}
                        if [[ "$first" =~ ^(echo|printf|cat)$ ]]; then
                            [ "$first" = "cat" ] || resolved=1
                            token=""
                            local payload_start=$((UNWRAPPED_INDEX + 1))
                            if [ "$first" = "cat" ]; then
                                while [ "$payload_start" -lt "${#WORDS[@]}" ]; do
                                    word_unquote "${WORDS[$payload_start]}"
                                    if [ "$WORD_VALUE" = "<<<" ]; then
                                        payload_start=$((payload_start + 1))
                                        break
                                    fi
                                    payload_start=$((payload_start + 1))
                                done
                            fi
                            printed_text "$payload_start" "$first"
                            token=$PRINTED
                            [ -n "$token" ] && scan_add_embedded_script "$token"
                        fi
                    fi
                    # A group, a compound command, a filter or another program
                    # feeds the shell. Its output is not known here.
                    if { [ "$resolved" -eq 0 ] || [ "$previous_piped" -eq 1 ]; } && mentions_install "$cmd"; then
                        scan_add_embedded_script "pip install <text piped to a shell>"
                    fi
                fi
            fi
            previous_piped=$piped
            previous="$token"
        done
        split_segments "$line"
        for simple in "${SEGMENTS[@]}"; do
            collect_simple_command_scripts "$simple"
        done
    done <<< "$text"
}

scan_context_expects_code() {
    local kind="${1:-command}" prefix segment first i word n
    scan_flush
    # Only the current simple-command suffix matters. Keeping this bounded
    # avoids quadratic work on long commands with many substitutions.
    if [ "${#SCAN_OUT}" -gt 512 ]; then
        prefix=${SCAN_OUT: -512}
    else
        prefix=$SCAN_OUT
    fi
    prefix=${prefix##*$'\n'}
    prefix=${prefix##*;}
    prefix=${prefix##*|}
    prefix=${prefix##*&}
    split_segments "$prefix"
    [ "${#SEGMENTS[@]}" -eq 0 ] && return 0
    segment="${SEGMENTS[$((${#SEGMENTS[@]} - 1))]}"
    segment_command_words "$segment"
    n=${#WORDS[@]}
    [ "$n" -eq 0 ] && return 0
    i=0
    while [ "$i" -lt "$n" ]; do
        word_unquote "${WORDS[$i]}"
        word=$WORD_VALUE
        if word_is_assignment "${WORDS[$i]}"; then
            i=$((i + 1))
            continue
        fi
        break
    done
    [ "$i" -ge "$n" ] && return 0
    first=${word##*/}
    case "$first" in
        eval) return 0 ;;
        source|.)
            # The operands are a filename and arguments, not script text.
            if [ "$kind" = "process" ] || [[ "$segment" = *'<<<'* ]]; then
                return 0
            fi
            return 1
            ;;
        sh|bash|dash|zsh|ksh|ash|fish) return 0 ;;
    esac
    return 1
}

word_is_assignment() {
    case "$1" in $'\x06'*) return 1 ;; esac
    word_unquote "$1"
    [[ "$WORD_VALUE" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]
}

# Text utilities do not execute their arguments.
prose_command() {
    case "$1" in
        echo|printf|cat|head|tail|less|more|grep|rg|sed|awk|cut|tr|sort|uniq|diff|wc|ls|cd|pwd|true|false|test|'['|':')
            return 0
            ;;
    esac
    return 1
}

# A later manager word is the command a wrapper runs. classify_manager applies
# the historical allow rules (npm ci, offline, frozen lockfile, --no-deps).
# With $3 set, a quoted manager name is an argument and not a command. Unquoted
# names stay blocked, because a wrapper script may run its arguments.
scan_trailing_managers() {
    local j="$1" seg="$2" quoted_is_data="${3:-0}" b override=0 nwords=${#WORDS[@]}
    while [ "$j" -lt "$nwords" ]; do
        local word
        word_unquote "${WORDS[$j]}"
        word=$WORD_VALUE
        if word_is_assignment "${WORDS[$j]}" && [ "$word" = "SAFE_INSTALL_OVERRIDE=1" ]; then
            override=1
            j=$((j + 1))
            continue
        fi
        b=${word##*/}
        case "$b" in
            npm|npx|pnpm|yarn|pip|pip3|pipx|uv|cargo|gem|go|poetry|pipenv)
                if [ "$quoted_is_data" -eq 1 ] && [[ "${WORDS[$j]}" = $'\x06'*$'\x06' ]]; then
                    j=$((j + 1))
                    continue
                fi
                if [ "$override" -eq 1 ]; then
                    return 0
                fi
                if [ "$b" = "npx" ]; then
                    MANAGER_SUB="$((j + 1))"
                else
                    manager_subcommand "$b" "$((j + 1))" "$nwords"
                fi
                classify_manager "$b" "$MANAGER_SUB" "$nwords" "$seg" "$j"
                if [ "$?" -ne 0 ]; then
                    return 1
                fi
                ;;
        esac
        j=$((j + 1))
    done
    return 0
}

manager_subcommand() {
    local manager="$1" j="$2" n="$3" word next
    while [ "$j" -lt "$n" ]; do
        word_unquote "${WORDS[$j]}"
        word=$WORD_VALUE
        [ "$word" = "--" ] && { MANAGER_SUB="$((j + 1))"; return 0; }
        case "$word" in
            --prefix|--workspace|-w|--location|--registry|--cache|--userconfig|--loglevel|--script-shell|--tag|--install-strategy|--omit|--include|--index-url|-i|--extra-index-url|--trusted-host|--no-binary|--only-binary|--find-links|-f|--proxy|--timeout|--retries|--dest|-t|--root|--requirement|-r|--constraint|-c)
                j=$((j + 2))
                continue
                ;;
            -*|'' )
                j=$((j + 1))
                continue
                ;;
            *)
                MANAGER_SUB="$j"
                return 0
                ;;
        esac
    done
    MANAGER_SUB="$n"
}

# Find what python runs, from its first argument at WORDS[$1]. PYTHON_PROGRAM is
# "script" for -c, stdin or a file, the module name for -m, or empty when it is
# not known. PYTHON_ARGS is the index after the module name.
python_program() {
    local j="$1" n=${#WORDS[@]} word
    PYTHON_PROGRAM=""
    PYTHON_ARGS=$n
    while [ "$j" -lt "$n" ]; do
        word_unquote "${WORDS[$j]}"
        word=$WORD_VALUE
        j=$((j + 1))
        case "$word" in
            ''|*'$'*|-h|--help) return 0 ;;
            --check-hash-based-pycs|-W|-X) j=$((j + 1)) ;;
            --*|-W*|-X*) ;;
            -) PYTHON_PROGRAM=script; return 0 ;;
            -*)
                # The first c or m in a cluster ends the options: `-Im pip`.
                case "${word%%[cmWX]*}" in
                    "$word") continue ;;
                esac
                word=${word#"${word%%[cmWX]*}"}
                case "$word" in
                    c*) PYTHON_PROGRAM=script; return 0 ;;
                    W|X) j=$((j + 1)); continue ;;
                    W*|X*) continue ;;
                esac
                word=${word#m}
                if [ -z "$word" ] && [ "$j" -lt "$n" ]; then
                    word_unquote "${WORDS[$j]}"
                    word=$WORD_VALUE
                    j=$((j + 1))
                fi
                PYTHON_PROGRAM=$word
                PYTHON_ARGS=$j
                return 0
                ;;
            *) PYTHON_PROGRAM=script; return 0 ;;
        esac
    done
}

set_class_action() {
    local manager_index="$1" n="$2" j word
    CLASS_ACTION=""
    for ((j = manager_index; j < n; j++)); do
        word_unquote "${WORDS[$j]}"
        word=$WORD_VALUE
        [ -z "$word" ] && continue
        case "$word" in
            '&>'*|'>'*|'<'*) break ;;
        esac
        if [ -n "$CLASS_ACTION" ]; then
            CLASS_ACTION+=" "
        fi
        CLASS_ACTION+="$word"
    done
}

classify_segment() {
    local seg
    # Set when the arguments are data, so text after a substitution is too.
    SEG_DATA=0
    trim_ws "$1"
    seg=$TRIMMED
    [ -z "$seg" ] && return 0
    segment_command_words "$seg"
    strip_redirections
    local i=0
    local n=${#WORDS[@]}
    local override=0
    local w base
    while [ "$i" -lt "$n" ]; do
        word_unquote "${WORDS[$i]}"
        w=$WORD_VALUE
        if word_is_assignment "${WORDS[$i]}"; then
            if [ "$w" = "SAFE_INSTALL_OVERRIDE=1" ]; then
                override=1
            fi
            i=$((i + 1))
            continue
        fi
        # Keywords are not the executable. Keep walking: `then pip install`.
        # Do not skip `in`; it would eat the words of `for x in a`.
        case "$w" in
            function)
                i=$((i + 2))
                continue
                ;;
            for|select)
                # `for NAME in WORDS` runs nothing. `for NAME do CMD` does.
                if arg_is "$((i + 2))" "in"; then
                    SEG_DATA=1
                    return 0
                fi
                i=$((i + 2))
                continue
                ;;
            if|then|else|elif|fi|do|done|while|until|case|'esac'|'!'|'('|')'|'{'|'}'|coproc)
                i=$((i + 1))
                continue
                ;;
        esac
        break
    done
    if [ "$override" -eq 1 ]; then
        return 0
    fi
    [ "$i" -ge "$n" ] && return 0
    word_unquote "${WORDS[$i]}"
    base=$WORD_VALUE
    base=${base##*/}
    case "$base" in
        socket|npm-safe-install) return 0 ;;
        # Reads a file; the other operands are its positional parameters.
        source|.) SEG_DATA=1; return 0 ;;
    esac
    if prose_command "$base"; then
        SEG_DATA=1
        return 0
    fi
    local rest_start=$((i + 1))
    unwrap_command "$i"
    word_unquote "${WORDS[$UNWRAPPED_INDEX]:-}"
    if [[ "${WORD_VALUE##*/}" =~ ^python([0-9]+(\.[0-9]+)*)?$ ]]; then
        python_program "$((UNWRAPPED_INDEX + 1))"
        case "$PYTHON_PROGRAM" in
            pip)
                manager_subcommand pip "$PYTHON_ARGS" "$n"
                classify_manager pip "$MANAGER_SUB" "$n" "$seg" "$((PYTHON_ARGS - 1))"
                return $?
                ;;
            script)
                # The rest is the program's own arguments.
                SEG_DATA=1
                return 0
                ;;
        esac
    fi
    case "$base" in
        npm|npx|pnpm|yarn|pip|pip3|pipx|uv|cargo|gem|go|poetry|pipenv)
            if [ "$base" = "npx" ]; then
                MANAGER_SUB="$rest_start"
            else
                manager_subcommand "$base" "$rest_start" "$n"
            fi
            classify_manager "$base" "$MANAGER_SUB" "$n" "$seg" "$i"
            if [ "$?" -ne 0 ]; then
                return 1
            fi
            ;;
    esac
    # `env printf ... pip install` still only prints, and `env socket npm install`
    # still goes through the scanner.
    unwrap_command "$i"
    if [ "$UNWRAPPED_INDEX" -lt "$n" ]; then
        word_unquote "${WORDS[$UNWRAPPED_INDEX]}"
        base=${WORD_VALUE##*/}
        case "$base" in
            socket|npm-safe-install) return 0 ;;
        esac
        if prose_command "$base" || { [ "$base" = "git" ] && git_text_command "$UNWRAPPED_INDEX"; }; then
            SEG_DATA=1
            return 0
        fi
    fi
    local quoted_is_data=0
    bash_arguments_are_data "$i" && quoted_is_data=1
    scan_trailing_managers "$rest_start" "$seg" "$quoted_is_data"
    return $?
}

args_include() {
    local needle="$1"
    local start="$2"
    local n="$3"
    local k=$start
    while [ "$k" -lt "$n" ]; do
        word_unquote "${WORDS[$k]}"
        if [ "$WORD_VALUE" = "$needle" ]; then
            return 0
        fi
        k=$((k + 1))
    done
    return 1
}

arg_is() {
    local index="$1" needle="$2"
    [ "$index" -lt "${#WORDS[@]}" ] || return 1
    word_unquote "${WORDS[$index]}"
    [ "$WORD_VALUE" = "$needle" ]
}

classify_manager() {
    local manager="$1"
    local start="$2"
    local n="$3"
    local seg="$4"
    local manager_index="${5:-$((start - 1))}"
    local sub=""
    if [ "$start" -lt "$n" ]; then
        word_unquote "${WORDS[$start]}"
        sub=$WORD_VALUE
    fi
    case "$manager" in
        npm)
            case "$sub" in
                ci) return 0 ;;
                install|i|add|create)
                    if arg_is "$((start + 1))" "--offline" || arg_is "$((start + 1))" "--prefer-offline"; then
                        return 0
                    fi
                    set_class_action "$manager_index" "$n"
                    return 1
                    ;;
                exec)
                    if arg_is "$((start + 1))" "--offline"; then
                        return 0
                    fi
                    set_class_action "$manager_index" "$n"
                    return 1
                    ;;
                *) return 0 ;;
            esac
            ;;
        npx)
            # Preserve the historical rule: block only when the first argument
            # does not look like a flag (`npx cowsay`, not `npx --yes cowsay`).
            if [ -n "$sub" ] && [ "${sub#-}" = "$sub" ]; then
                set_class_action "$manager_index" "$n"
                return 1
            fi
            return 0
            ;;
        pnpm)
            case "$sub" in
                add)
                    set_class_action "$manager_index" "$n"
                    return 1
                    ;;
                install)
                    if arg_is "$((start + 1))" "--frozen-lockfile"; then
                        return 0
                    fi
                    set_class_action "$manager_index" "$n"
                    return 1
                    ;;
                *) return 0 ;;
            esac
            ;;
        yarn)
            case "$sub" in
                add)
                    set_class_action "$manager_index" "$n"
                    return 1
                    ;;
                install)
                    if arg_is "$((start + 1))" "--frozen-lockfile"; then
                        return 0
                    fi
                    set_class_action "$manager_index" "$n"
                    return 1
                    ;;
                *) return 0 ;;
            esac
            ;;
        pip|pip3)
            if [ "$sub" = "install" ]; then
                if arg_is "$((start + 1))" "--no-deps"; then
                    return 0
                fi
                set_class_action "$manager_index" "$n"
                return 1
            fi
            return 0
            ;;
        pipx)
            if [ "$sub" = "install" ]; then
                set_class_action "$manager_index" "$n"
                return 1
            fi
            return 0
            ;;
        uv)
            if [ "$sub" = "add" ]; then
                set_class_action "$manager_index" "$n"
                return 1
            fi
            if [ "$sub" = "pip" ] && arg_is "$((start + 1))" "install"; then
                set_class_action "$manager_index" "$n"
                return 1
            fi
            if [ "$sub" = "sync" ]; then
                return 0
            fi
            return 0
            ;;
        cargo|gem)
            if [ "$sub" = "install" ]; then
                set_class_action "$manager_index" "$n"
                return 1
            fi
            return 0
            ;;
        go)
            # Historical rule: `go install <module>` (argument starts with a letter).
            # `go install .` stays allowed.
            if [ "$sub" = "install" ] && [ $((start + 1)) -lt "$n" ]; then
                local target="${WORDS[$((start + 1))]}"
                word_unquote "$target"
                target=$WORD_VALUE
                if [[ "$target" =~ ^[a-zA-Z] ]]; then
                    set_class_action "$manager_index" "$n"
                    return 1
                fi
            fi
            return 0
            ;;
        poetry)
            return 0
            ;;
        pipenv)
            return 0
            ;;
        *)
            return 0
            ;;
    esac
}

executed_text() {
    if [ "${GATE_TEST_FAULT:-}" = "1" ]; then
        # Unset on purpose: a scanner fault must not fail open.
        # shellcheck disable=SC2154
        printf '%s' "$GATE_TEST_UNBOUND_SENTINEL" >/dev/null
    fi
    scan_load "$1"
    SCAN_I=0
    scan_reset_out
    SCAN_DEPTH=0
    H_DELIM=()
    H_QUOTED=()
    H_TABS=()
    H_LEVEL=()
    EXP_SNIPS=()
    EXP_LEVELS=()
    EXP_CURRENT_LEVEL=0
    scan_code eof
    # A here-doc opened on the last line still has a body after EOF.
    if scan_has_heredoc; then
        scan_consume_heredocs
    fi
    scan_flush
    collect_embedded_shell_scripts "$SCAN_OUT"
    flush_pending_expansions
    scan_flush
    printf '%s' "$SCAN_OUT"
}

# Skip the walker when the text cannot name a gated manager. Do not match pipeline/going.
needs_structural_scan() {
    local s="$1"
    s=${s//\'/}
    s=${s//\"/}
    s=${s//\\/}
    local re_named='(npm|npx|pnpm|yarn|pip3|pipx|cargo|poetry|pipenv)'
    local re_pip='(^|[^[:alpha:]])pip([^[:alpha:]]|$)'
    local re_escaped_pip='(^|[^[:alpha:]])p\\?i\\?p([^[:alpha:]]|$)'
    local re_uv='(^|[^[:alpha:]])uv([^[:alpha:]]|$)'
    local re_gem='(^|[^[:alpha:]])gem([^[:alpha:]]|$)'
    local re_go='go[[:space:]]+install'
    [[ "$s" =~ $re_named ]] && return 0
    # python3 -mpip
    [[ "$s" = *mpip* ]] && return 0
    [[ "$s" =~ $re_pip ]] && return 0
    [[ "$s" =~ $re_escaped_pip ]] && return 0
    [[ "$s" =~ $re_uv ]] && return 0
    [[ "$s" =~ $re_gem ]] && return 0
    [[ "$s" =~ $re_go ]] && return 0
    return 1
}

split_segments() {
    SEGMENTS=()
    local s="$1" old i
    # >& and &> are redirects. Hide them so '&' can be a separator.
    s=${s//&>/$'\x01'}
    s=${s//>&/$'\x02'}
    s=${s//[$'\x11\x12']/}
    old=$IFS
    IFS=$';|&\n'
    set -f
    # shellcheck disable=SC2206
    SEGMENTS=($s)
    set +f
    IFS=$old
    if [ "${#SEGMENTS[@]}" -eq 0 ]; then
        SEGMENTS=("")
    fi
    for i in "${!SEGMENTS[@]}"; do
        s=${SEGMENTS[$i]}
        s=${s//$'\x01'/'&>'}
        SEGMENTS[$i]=${s//$'\x02'/'>&'}
    done
}
# Print the first blocked action in the executed text $1. A function, because
# bash 3.2 cannot parse a `case` inside $(...).
first_blocked_action() {
    local line seg class_status skip opens depth=0 data=(0)
    while IFS= read -r line; do
        skip=0
        opens=0
        case "$line" in
            $'\x12'*|$'\x0e'*)
                [ "$depth" -gt 0 ] && depth=$((depth - 1))
                skip=${data[$depth]}
                ;;
        esac
        case "$line" in *$'\x11'|*$'\x0d') opens=1 ;; esac
        split_segments "$line"
        for seg in "${SEGMENTS[@]}"; do
            # The rest of an echo, `for` list or similar command.
            if [ "$skip" -eq 1 ]; then
                skip=0
                continue
            fi
            CLASS_ACTION=""
            classify_segment "$seg"
            class_status=$?
            data[depth]=$SEG_DATA
            if [ "$class_status" -ne 0 ]; then
                if [ -n "$CLASS_ACTION" ]; then
                    printf '%s' "$CLASS_ACTION"
                    return 0
                fi
                return 1
            fi
        done
        if [ "$opens" -eq 1 ]; then
            depth=$((depth + 1))
            data[depth]=0
        fi
    done <<< "$1"
}
if ! needs_structural_scan "$cmd"; then
    exit 0
fi
set +e
blocked_action=$(
    text=$(executed_text "$cmd") || exit 1
    first_blocked_action "$text"
)
scan_status=$?
set -e
# A parser crash must not fail open. The subshell exits 0 on both allow and block.
if [ "$scan_status" -ne 0 ]; then
    echo "🛡️  Supply-chain gate: could not parse the command, refusing it." >&2
    exit 2
fi
if [ -z "$blocked_action" ] && [[ "$cmd" != *SAFE_INSTALL_OVERRIDE=1* ]] && mentions_install "$cmd" && runs_generated_text "$cmd"; then
    blocked_action="an install named in a command that runs generated text"
fi
if [ -n "$blocked_action" ]; then
    cat >&2 <<EOF
🛡️  Supply-chain gate: direct package install blocked.
  Parsed action: $blocked_action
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
Quoted text, comments, and here-document bodies are not installs. The gate
names the parsed executable action above, not a mention inside a string.
Policy: CrossCheck/docs/rules/trust-model.md § Supply Chain
EOF
    exit 2
fi
exit 0
