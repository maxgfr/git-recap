#!/usr/bin/env bash
set -euo pipefail

# Commit data is bytes. In the C locale, text that is not valid UTF-8 (legacy
# Latin-1 history) cannot stop cut, sort or tr, and ordering is the same on
# every machine. The user's locale is kept for case folding only.
USER_LOCALE="${LC_ALL:-${LC_CTYPE:-${LANG:-C}}}"
MATCH_LOCALE=C
# Only use the user's locale for matching if Bash can switch to it silently
_try_locale() { local LC_ALL="$1"; }
if [[ -z "$(_try_locale "$USER_LOCALE" 2>&1)" ]]; then
    MATCH_LOCALE="$USER_LOCALE"
fi
export LC_ALL=C

# ==============================================================================
# git-recap — Commit recap data generator (AI writing lives in the agent skill)
# ==============================================================================

VERSION="2.6.5"
CONFIG_FILE="$HOME/.git-recaprc"

# Defaults
DEFAULT_PERIOD="current-month"
DEFAULT_MODE="all"
DEFAULT_FORMAT="text"

# State
ARG_USER=""
ARG_USER_ALIASES=""  # Extra -u values after the first, newline-separated
ARG_PERIOD=""
ARG_MODE=""
ARG_FORMAT=""
ARG_OUTPUT=""
ARG_BRANCH=""
ARG_REPO=""        # The repository being recapped (the first one when parsing)
ARG_REPOS=()       # Every <repo> argument, in order
ARG_REPO_COUNT=0
ARG_INIT=false
ARG_TEAM=false
ARG_ALL_BRANCHES=false
ARG_SINCE=""
ARG_UNTIL=""
ARG_EXCLUDE_AUTHORS=""  # newline-separated glob patterns
ARG_ALL_COMMITS=false
ARG_PR_REPO=""     # GitHub repository whose pull requests "(#N)" references are

# Resolved values
USER_NAME=""
USER_ALIASES=""   # Other identities of the user (names or emails), newline-separated
USER_PUBLIC=""    # Name shown in the recap instead of USER_NAME, when that is a detected email
USER_EMAIL=""     # Email of a detected local user: matched, never printed
USER_DETECTED=false  # The local user comes from git config (exact match), not from -u
REPO_FULL=""
REPO_NAME=""
REPO_MODE=""  # local or remote
LOCAL_REPO_DIR=""
REPO_WEB_URL=""
REPO_COMMIT_URL=""  # Prefix of commit links (empty without a web URL)
REPO_PR_URL=""      # Prefix of the links of "(#N)" references: GitHub pull requests
REPO_MR_URL=""      # Prefix of the links of "(!N)" references: GitLab merge requests
REPO_ISSUE_URL=""   # Prefix of the links of the other "#N" references (tickets)
REPO_PROVIDER=""    # github or gitlab: the API a remote repo is read through
REPO_HOST=""        # Host of that API (github.com, gitlab.com, a GitLab instance)
BRANCH=""
SINCE=""
UNTIL=""
PERIOD_LABEL=""
RECAP_TITLE="Recap"  # "Monthly Recap", "Weekly Recap"... when the period is one (see compute_period)
WORK_DIR=""      # Scratch directory, removed on exit
FAILED_TOOL=""   # File naming the text tools that failed (see _guard_tools)
OUTPUT_TMP=""    # Next version of the output file while it is written, removed on exit
DETAILS_FILE=""  # JSON lines {hash, body, files?, additions?, deletions?} (json format only)
REPO_COMMITS=""  # Commit rows of the recapped repository (set by recap_repo)
REPO_OUTPUT=""   # Its single-repository recap, as printed (set by recap_repo)

# Multi-repository recap: each repository runs in a subshell (see recap_multi)
MULTI_SEEN=""         # File of the repositories already recapped, one key per line
REPO_DUPLICATE=false  # The repository is already in the recap: nothing was fetched

# ==============================================================================
# Helpers
# ==============================================================================

_color() { if [[ -t 2 ]]; then printf '\033[%sm' "$1" >&2; fi; }
_reset() { if [[ -t 2 ]]; then printf '\033[0m' >&2; fi; }

info()  { _color "34"; printf ":: %s\n" "$*" >&2; _reset; }
warn()  { _color "33"; printf "!! %s\n" "$*" >&2; _reset; }
error() { _color "31"; printf "!! %s\n" "$*" >&2; _reset; }
die()   { error "$@"; exit 1; }

cleanup() {
    if [[ -n "$WORK_DIR" ]]; then
        rm -rf "$WORK_DIR"
    fi
    if [[ -n "$OUTPUT_TMP" ]]; then
        rm -f "$OUTPUT_TMP"
    fi
}
trap cleanup EXIT

# --- Failures ---
# A recap is assembled in $(...), pipelines and here-strings, where Bash drops
# the exit code of a command: a failed "sort" would pass for "no commits". The
# text tools therefore run through functions that record a failure, and nothing
# is printed or written once one is recorded. A call that is allowed to fail
# uses "command <tool>".

# _guard_tools : defines those functions (for a run only, not when sourced)
_guard_tools() {
    awk()  { command awk "$@"  || _tool_failed awk; }
    cat()  { command cat "$@"  || _tool_failed cat; }
    cut()  { command cut "$@"  || _tool_failed cut; }
    sed()  { command sed "$@"  || _tool_failed sed; }
    sort() { command sort "$@" || _tool_failed sort; }
    tr()   { command tr "$@"   || _tool_failed tr; }
    uniq() { command uniq "$@" || _tool_failed uniq; }
    wc()   { command wc "$@"   || _tool_failed wc; }
    # jq is optional: a function would make "command -v jq" find it
    if command -v jq &>/dev/null; then
        jq() { command jq "$@" || _tool_failed jq; }
    fi
}

# _tool_failed <tool> : records the failure of the command just run, and fails
_tool_failed() {
    printf '%s (exit %s)\n' "$1" "$?" >> "$FAILED_TOOL"
    return 1
}

# _check_tools : dies when a text tool failed since the start
_check_tools() {
    [[ -s "$FAILED_TOOL" ]] || return 0
    local tool
    IFS= read -r tool < "$FAILED_TOOL"
    die "$tool failed: no recap was produced"
}

# _replace_file <file> <text> : the text becomes the content of the file in one
# step, so that a failure leaves the file as it was. A link, a device, a file of
# someone else or one in a read-only directory is written in place.
_replace_file() {
    local file="$1" dir="."
    [[ "$file" != */* ]] || dir="${file%/*}/"
    if [[ -L "$file" || ! -w "$dir" ]] || [[ -e "$file" && ! ( -f "$file" && -O "$file" ) ]]; then
        printf '%s\n' "$2" > "$file"
        return
    fi
    [[ ! -e "$file" || -w "$file" ]] || return 1
    OUTPUT_TMP="${dir%/}/.git-recap-$$-$RANDOM.tmp"
    # noclobber: never through a file or a link that is already there
    ( set -C; : > "$OUTPUT_TMP" ) || { OUTPUT_TMP=""; return 1; }
    # Same permissions as the file it replaces
    if [[ -e "$file" ]]; then cp -p "$file" "$OUTPUT_TMP" || return 1; fi
    printf '%s\n' "$2" > "$OUTPUT_TMP" && mv -f "$OUTPUT_TMP" "$file" || return 1
    OUTPUT_TMP=""
}

# --- Dates ---
# Calendar math is done in Bash arithmetic so that it behaves the same with
# GNU and BSD date; the clock is only read in _today.

_MONTH_NAMES=(January February March April May June July August September October November December)

# Today's date (YYYY-MM-DD)
_today() { date +%Y-%m-%d; }

# _jdn <YYYY-MM-DD> → Julian day number (jdn % 7 is 0 on Mondays)
_jdn() {
    local y=$((10#${1:0:4})) m=$((10#${1:5:2})) d=$((10#${1:8:2}))
    local a=$(( (14 - m) / 12 ))
    local yy=$(( y + 4800 - a )) mm=$(( m + 12 * a - 3 ))
    echo $(( d + (153 * mm + 2) / 5 + 365 * yy + yy / 4 - yy / 100 + yy / 400 - 32045 ))
}

# _from_jdn <jdn> → YYYY-MM-DD
_from_jdn() {
    local a=$(( $1 + 32044 ))
    local b=$(( (4 * a + 3) / 146097 ))
    local c=$(( a - 146097 * b / 4 ))
    local d=$(( (4 * c + 3) / 1461 ))
    local e=$(( c - 1461 * d / 4 ))
    local m=$(( (5 * e + 2) / 153 ))
    printf '%04d-%02d-%02d\n' \
        $(( 100 * b + d - 4800 + m / 10 )) $(( m + 3 - 12 * (m / 10) )) $(( e - (153 * m + 2) / 5 + 1 ))
}

# _last_instant <until> → the last second of the period. Period ends are the
# first instant after it (next month T00:00:00), but git and both APIs include
# their "until" bound: a commit made at midnight would be in two periods.
_last_instant() {
    case "$1" in
        *T00:00:00) printf '%sT23:59:59' "$(_from_jdn $(( $(_jdn "${1%T*}") - 1 )))" ;;
        *) printf '%s' "$1" ;;
    esac
}

# _to_utc <YYYY-MM-DDTHH:MM:SS> → the same instant in UTC, "Z" included. The
# APIs take UTC, while a period starts and ends at midnight for the user.
_to_utc() {
    local epoch sec
    epoch=$(date -j -f '%Y-%m-%dT%H:%M:%S' "$1" +%s 2>/dev/null) \
        || epoch=$(date -d "$1" +%s 2>/dev/null) || epoch=""
    if [[ ! "$epoch" =~ ^[0-9]+$ ]]; then
        printf '%sZ' "$1"
        return 0
    fi
    sec=$(( epoch % 86400 ))
    printf '%sT%02d:%02d:%02dZ' "$(_from_jdn $(( epoch / 86400 + 2440588 )))" \
        $(( sec / 3600 )) $(( sec % 3600 / 60 )) $(( sec % 60 ))
}

# _is_valid_date <YYYY-MM-DD> : true for a real calendar date
_is_valid_date() {
    [[ "$1" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || return 1
    [[ "$(_from_jdn "$(_jdn "$1")")" == "$1" ]]
}

# _month_shift <YYYY-MM> <offset> → YYYY-MM, offset months away
_month_shift() {
    local idx=$(( 10#${1:0:4} * 12 + 10#${1:5:2} - 1 + $2 ))
    printf '%04d-%02d\n' $(( idx / 12 )) $(( idx % 12 + 1 ))
}

# _month_label <YYYY-MM> → "January 2026"
_month_label() {
    echo "${_MONTH_NAMES[$(( 10#${1:5:2} - 1 ))]} ${1:0:4}"
}

# --- Commit rows and details (body, changed files) ---
# Rows are TSV. Fetchers guarantee that no field contains a tab and that no
# field is empty (placeholders below), so rows always split cleanly.

NO_SUBJECT="(no commit message)"
NO_AUTHOR="(unknown)"

# _tsv_rows : stdin = rows of \x1f-separated fields (git log) → TSV rows
_tsv_rows() {
    awk -F'\037' -v OFS='\t' -v no_subject="$NO_SUBJECT" -v no_author="$NO_AUTHOR" '{
        for (i = 1; i <= NF; i++) gsub(/\t/, " ", $i)
        if ($2 == "") $2 = no_subject
        if (NF >= 4 && $4 == "") $4 = no_author
        $1 = $1
        print
    }'
}

# jq program turning a GitHub API commit list into TSV rows, merges excluded.
# Fields: full hash, subject, date[, author], body (the body is JSON-encoded)
# With "ids" (multi-repo team mode), each commit also yields an identity line:
# \x1e author key, author name, email, 1 when the key is a GitHub login.
# shellcheck disable=SC2016  # the $names below are jq variables
_gh_commit_jq() {
    local author="" ids=""
    [[ "${1:-}" == "team" ]] && author=', ((.author.login // .commit.author.name // "") | field($no_author))'
    [[ "${2:-}" == "ids" ]] && ids=', ("\u001e" + ([
            ((.author.login // .commit.author.name // "") | field($no_author)),
            ((.commit.author.name // "") | field($no_author)),
            ((.commit.author.email // "") | field("")),
            (if .author.login then "1" else "0" end) ] | join("\t")))'
    printf '%s' '
        def field($placeholder):
            gsub("[\\t\\r\\n]+"; " ") | sub("^ +"; "") | sub(" +$"; "")
            | if . == "" then $placeholder else . end;
        # API timestamp → day in the user'"'"'s time zone, like the period bounds
        def local_day: . as $t | try (
            capture("^(?<d>[0-9-]{10}T[0-9:]{8})(\\.[0-9]+)?(Z|(?<s>[+-])(?<h>[0-9]{2}):?(?<m>[0-9]{2}))$")
            | (.d + "Z" | fromdateiso8601)
              - (if .s then (.s + "1" | tonumber) * ((.h | tonumber) * 3600 + (.m | tonumber) * 60) else 0 end)
            | strflocaltime("%Y-%m-%d")) catch ($t | split("T")[0]);
        "'"$NO_SUBJECT"'" as $no_subject | "'"$NO_AUTHOR"'" as $no_author
        | .[] | select((.parents | length) < 2)
        | ([ .sha,
            (.commit.message | split("\n")[0] // "" | field($no_subject)),
            (.commit.author.date | local_day)'"$author"',
            (.commit.message | split("\n")[1:] | join("\n") | @json) ]
        | join("\t"))'"$ids"
}

# jq program turning a GitLab API commit list into the same rows: each commit
# is first given the shape _gh_commit_jq reads (no login: the author name is used)
_gl_commit_jq() {
    printf '%s' 'map({sha: .id, parents: .parent_ids, author: {}, commit: {message: (.message // ""),
        author: {name: .author_name, email: .author_email, date: .authored_date}}}) | '
    _gh_commit_jq "${1:-}" "${2:-}"
}

# _abbreviate : stdin = rows with their full hash first → the same with seven
# characters of it, or as many as tell apart those that share them.
_abbreviate() {
    awk -F'\t' '
        NF { line[++n] = $0; if (!seen[$1]++) shared[substr($1, 1, 7)]++ }
        END {
            for (i = 1; i <= n; i++) {
                full = substr(line[i], 1, index(line[i], "\t") - 1); size = 7
                if (shared[substr(full, 1, 7)] > 1)
                    for (other in seen)
                        while (other != full && size < length(full) && substr(other, 1, size) == substr(full, 1, size)) size++
                print substr(full, 1, size) substr(line[i], length(full) + 1)
            }
        }'
}

# _split_details <n> : stdin = TSV whose field n+1 is the JSON-encoded body.
# Records bodies in DETAILS_FILE and prints the first n fields.
_split_details() {
    local n="$1" raw
    raw=$(cat)
    [[ -z "$raw" ]] && return 0
    if [[ -n "$DETAILS_FILE" ]]; then
        printf '%s\n' "$raw" | jq -R -c --argjson n "$n" '
            select(length > 0) | split("\t") | {
                hash: .[0],
                body: ((.[$n] // "\"\"") | fromjson | gsub("\r"; "") | sub("^\\s+"; "") | sub("\\s+$"; ""))
            }' >> "$DETAILS_FILE" || die "Could not read commit bodies from the API response"
    fi
    printf '%s\n' "$raw" | cut -f1-"$n"
}

# _collect_local_details <git log args...> : records body + numstat per commit
_collect_local_details() {
    [[ -n "$DETAILS_FILE" ]] || return 0
    # With -z every field ends with NUL, the one byte a file name cannot hold:
    #   NUL <marker> NUL <hash> NUL <body> NUL [\n] <adds> TAB <dels> TAB <path> NUL ...
    # and a rename is "<adds> TAB <dels> TAB NUL <old> NUL <new> NUL".
    # The marker carries a random part so that no file name can pass for it.
    local marker="git-recap-commit-${RANDOM}${RANDOM}-$$"
    # -M and log.showRoot: the counts do not depend on the user's git config
    git -C "$LOCAL_REPO_DIR" -c log.showRoot=true log "$@" -M --numstat -z --format="%x00${marker}%x00%h%x00%b" -- \
        | jq -R -s -c --arg marker "$marker" '
        def trim: sub("^\\s+"; "") | sub("\\s+$"; "");
        # One commit at a time (memory stays per commit); within a commit, one
        # linear pass over its NUL-separated numstat tokens
        split("\u0000" + $marker + "\u0000") | .[1:][] | split("\u0000") as $t
        | {
            hash: $t[0],
            body: (($t[1] // "") | trim),
            files: [foreach ($t[2:][]) as $tok ({st: "stat"};
                if .st == "old" then .st = "new" | .out = null
                elif .st == "new" then .st = "stat" | .out = (.pending | .path = $tok)
                else
                    ($tok | ltrimstr("\n") | split("\t")) as $f
                    | if ($f | length) >= 3 then
                        {path: ($f[2:] | join("\t")),
                         additions: ($f[0] | tonumber? // 0), deletions: ($f[1] | tonumber? // 0)} as $e
                        | if $e.path == "" then .pending = $e | .st = "old" | .out = null
                          else .out = $e end
                      else .out = null end
                end;
                .out // empty)]
          }
        | .additions = ([.files[].additions] | add // 0)
        | .deletions = ([.files[].deletions] | add // 0)' >> "$DETAILS_FILE" \
        || die "Could not read commit details from $LOCAL_REPO_DIR"
}

# --- JSON assembly ---
# The JSON document is built by one jq run that reads the commit rows on stdin
# and everything else from files (--slurpfile): commit data never goes on a
# command line, where a large recap would exceed the argument size limit.

# jq definitions shared by the single-user and team documents.
#   $d    slurped DETAILS_FILE      $mode    summary|commits|bullets|all
# shellcheck disable=SC2016  # the $names below are jq variables
_JQ_RECAP='
    # stdin (raw, slurped) → array of rows, each an array of fields
    def rows: split("\n") | map(select(length > 0) | split("\t"));

    # recorded details by commit hash
    def details: $d | map({key: .hash, value: del(.hash)}) | from_entries;

    # compute_stats fields (see _stats_json) → stats object
    def stats_object: {
        total_commits: .[0], active_days: .[5], avg_per_day: .[6], longest_streak: .[8],
        first_date: .[1], last_date: .[2], busiest_day: .[3], busiest_day_commits: .[4],
        busiest_weekday: .[7]
    };

    # rows → {lines_added, lines_deleted, files_changed}, or null without file data
    def change_stats($m):
        [.[] | $m[.[0]] | select(. != null and .files != null)] as $c
        | if ($c | length) == 0 then null else {
            lines_added: ([$c[].additions] | add),
            lines_deleted: ([$c[].deletions] | add),
            files_changed: ([$c[].files[].path] | unique | length)
        } end;

    # object with a stats key → same object, stats extended with change stats
    def with_change_stats($rows; $m; $key):
        ($rows | change_stats($m)) as $ch | if $ch then .[$key] += $ch else . end;

    # subject → {ref, number, url} for its last "(#N)" or "(!N)" reference
    # (see _pr_ref), or null
    def pr_ref:
        ([scan("\\(([#!])([0-9]+)\\)")] | last) as $p
        | if $p == null then null else
            (if $p[0] == "#" then $pr_url else $mr_url end) as $prefix
            | {ref: ($p[0] + $p[1]), number: ($p[1] | tonumber),
               url: (if $prefix == "" then null else $prefix + $p[1] end)}
          end;

    # subject → [{ref, number, url}] for the references other than pr_ref: a
    # "#N" right after the conventional prefix ("fix(x): #12 — ...") and every
    # "(#N)" / "(!N)", in order, without duplicates. "#N" links to an issue.
    def issue_refs:
        pr_ref as $pr
        | [(capture("^[^:]*:\\s*(?<s>[#!])(?<n>[0-9]+)(?![0-9A-Za-z])") | [.s, .n]),
           scan("\\(([#!])([0-9]+)\\)")]
        | map(.[0] + .[1]) | reduce .[] as $r ([]; if index([$r]) then . else . + [$r] end)
        | map(select($pr == null or . != $pr.ref))
        | map((.[1:]) as $n | (if .[0:1] == "#" then $issue_url else $mr_url end) as $prefix
            | {ref: ., number: ($n | tonumber),
               url: (if $prefix == "" then null else $prefix + $n end)});

    # row → commit object: links when the repository has them, then details
    def commit_object($m):
        {hash: .[0], message: .[1], date: .[2]}
        + (if $commit_url != "" then {url: ($commit_url + .[0])} else {} end)
        + ((.[1] | pr_ref) as $pr | if $pr then {pr: $pr} else {} end)
        + ((.[1] | issue_refs) as $i | if ($i | length) > 0 then {issues: $i} else {} end)
        + ($m[.[0]] // {});

    # object → same object plus the bullets and commits the mode asks for
    def with_content($rows; $m):
        [$rows[] | .[1] | select(length > 0)] as $bullets
        | if ($mode == "bullets" or $mode == "all") and ($bullets | length) > 0
            then . + {bullets: $bullets} else . end
        | if ($mode == "commits" or $mode == "all") and ($rows | length) > 0
            then . + {commits: ($rows | map(commit_object($m)))}
            else . end;

    # object → same object with the repository web URL after repo_name, when known
    def with_url:
        if $web_url == "" then . else to_entries
            | (map(.key) | index("repo_name") + 1) as $i
            | .[0:$i] + [{key: "url", value: $web_url}] + .[$i:]
            | from_entries end;
'

# _stats_json <stats> → the compute_stats fields as a JSON array:
# [total, first_date, last_date, busiest_day, busiest_count, active_days,
#  avg_per_day, busiest_weekday, longest_streak]
_stats_json() {
    local total first_date last_date busiest_day busiest_count active_days avg_per_day busiest_weekday longest_streak
    IFS='|' read -r total first_date last_date busiest_day busiest_count active_days avg_per_day busiest_weekday longest_streak <<< "$1"
    printf '[%s,"%s","%s","%s",%s,%s,%s,"%s",%s]\n' "${total:-0}" "$first_date" "$last_date" "$busiest_day" \
        "${busiest_count:-0}" "${active_days:-0}" "${avg_per_day:-0.0}" "$busiest_weekday" "${longest_streak:-0}"
}

# --- Noise filtering ---

_is_bot_author() {
    case "$1" in
        *\[bot\]|*-bot|*" bot"|*-Bot|*" Bot") return 0 ;;
    esac
    return 1
}

_is_release_commit() {
    [[ "$1" =~ ^chore\(release\) || "$1" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

# _lowercase : stdin → stdout in lower case, folding in the user's locale so
# that accented letters match too. Text that is not valid in that locale (BSD
# tr stops on it) is lowercased byte-wise instead.
_lowercase() {
    # Bash 4+ folds multibyte letters itself; GNU tr only folds ASCII
    if (( BASH_VERSINFO[0] >= 4 )); then
        local LC_ALL="$MATCH_LOCALE" line
        while IFS= read -r line || [[ -n "$line" ]]; do
            printf '%s\n' "${line,,}"
        done
        return 0
    fi
    # Bash 3.2 (macOS): BSD tr folds multibyte letters
    local text out
    text=$(cat)
    if out=$(printf '%s\n' "$text" | LC_ALL="$MATCH_LOCALE" command tr '[:upper:]' '[:lower:]' 2>/dev/null); then
        printf '%s\n' "$out"
        return 0
    fi
    # Some line is not valid in the locale: fold each distinct line on its own
    # (byte-wise only where needed), then map every input line to its result.
    # Lines are authors here: few distinct values, and no tabs in them.
    local line map="$WORK_DIR/lowercase.map"
    while IFS= read -r line; do
        out=$(printf '%s\n' "$line" | LC_ALL="$MATCH_LOCALE" command tr '[:upper:]' '[:lower:]' 2>/dev/null) \
            || out=$(printf '%s\n' "$line" | tr '[:upper:]' '[:lower:]')
        printf '%s\t%s\n' "$line" "$out"
    done <<< "$(printf '%s\n' "$text" | sort -u)" > "$map"
    printf '%s\n' "$text" | awk -F'\t' 'NR == FNR { lower[$1] = $2; next } { print lower[$0] }' "$map" -
}

# _glob_match <text> <glob> : glob match in the user's locale, so that "?"
# matches one character and not one byte
_glob_match() {
    local LC_ALL="$MATCH_LOCALE"
    # shellcheck disable=SC2053  # glob matching is intended
    [[ "$1" == $2 ]]
}

# filter_noise <fields> : stdin = commit rows (author in field 4 when <fields> is 4).
# Drops bot authors, release commits and --exclude-author matches.
filter_noise() {
    local fields="$1" rows line rest subject author="" skipped=0
    rows=$(cat)
    [[ -z "$rows" ]] && return 0

    # --exclude-author is case-insensitive: lowercase the patterns and the
    # author column once, instead of forking for every commit
    local exclude=false patterns=() pattern lowered="" lower_author=""
    if [[ "$fields" -eq 4 && -n "$ARG_EXCLUDE_AUTHORS" ]]; then
        while IFS= read -r pattern; do
            [[ -n "$pattern" ]] && patterns+=("$pattern")
        done <<< "$(printf '%s' "$ARG_EXCLUDE_AUTHORS" | _lowercase)"
        if [[ ${#patterns[@]} -gt 0 ]]; then
            exclude=true
            lowered=$(printf '%s\n' "$rows" | cut -f4 | _lowercase) || return 1
        fi
    fi

    # Rows on fd 3, lowercased authors on fd 4, read in step
    while IFS= read -r line <&3; do
        [[ "$exclude" == true ]] && { IFS= read -r lower_author <&4 || true; }
        [[ -z "$line" ]] && continue
        rest="${line#*$'\t'}"
        subject="${rest%%$'\t'*}"
        [[ "$fields" -eq 4 ]] && author="${line##*$'\t'}"

        if [[ "$ARG_ALL_COMMITS" == false ]] && { _is_release_commit "$subject" || { [[ -n "$author" ]] && _is_bot_author "$author"; }; }; then
            skipped=$((skipped + 1))
            continue
        fi
        if [[ "$exclude" == true ]]; then
            for pattern in "${patterns[@]}"; do
                # A literal name first ("dependabot[bot]" is not a character class), then a glob
                # shellcheck disable=SC2053  # glob matching is intended
                if [[ "$lower_author" == "$pattern" ]] || _glob_match "$lower_author" "$pattern"; then
                    skipped=$((skipped + 1))
                    continue 2
                fi
            done
        fi
        printf '%s\n' "$line"
    done 3<<< "$rows" 4<<< "$lowered" || return 1

    if [[ $skipped -gt 0 ]]; then
        info "Skipped $skipped bot/release/excluded commit(s) (use --all-commits to keep bots and releases)"
    fi
}

# ==============================================================================
# Help
# ==============================================================================

show_help() {
    cat <<'HELP'
git-recap — Commit recap generator

Usage:
  git-recap [OPTIONS] <repo> [<repo>...]

# Arguments

  <repo>              GitHub URL, owner/repo, repo name, SSH URL, GitLab URL
                      (gitlab.com or self-hosted), or local path (.)
                      With several repos: global stats, then one section per repo

# Options

  -u, --user <user>       GitHub username (auto-detected via gh); for GitLab,
                          the commit author name or email. Repeat it for the
                          user's other identities (names or emails)
  -p, --period <period>   Period (default: current-month). Values:
                          current-month, last-month, current-week, last-week,
                          current-year, last-year, all, <N>, YYYY-MM, YYYY
  -m, --mode <mode>       Mode: summary, commits, bullets, all (default: all)
                          (bullets are raw commit messages; summaries are
                          written by the git-recap agent skill)
  -f, --format <format>   Format: text, markdown, json (default: text)
  -o, --output <file>     Write output to file
  -b, --branch <branch>   Branch or revision, e.g. main~10..main (default: auto-detected;
                          single repo only)
  --since <YYYY-MM-DD>    Start date (inclusive), instead of -p
  --until <YYYY-MM-DD>    End date (inclusive), instead of -p
  --team                  Team mode: recap for all contributors grouped by author
  --all-branches          Fetch commits from all branches, tags and HEAD
  --exclude-author <glob> Skip commits from matching authors in team mode
                          (case-insensitive, repeatable, e.g. "*bot*")
  --all-commits           Keep bot authors and release commits (skipped by default)
  --pr-repo <owner/repo>  GitHub repository that "#N" references point to, for a
                          mirror without a GitHub remote (single repo only; else
                          git config git-recap.prRepo <owner/repo> in the repo)
  --init                  Initialize configuration
  -h, --help              Show this help
  -v, --version           Show version

# Agent skill

  git-recap never calls an AI model. Install the agent skill to have your
  coding agent (Claude Code, Codex, ...) write summaries and bullet points:

    npx skills add maxgfr/git-recap

# Examples

  ## Basic usage
  git-recap maxgfr/subtool                            # Current month recap
  git-recap .                                          # Local repo recap

  ## Period selection (-p)
  git-recap -p current-month maxgfr/subtool            # Current month (default)
  git-recap -p last-month maxgfr/subtool               # Last month
  git-recap -p current-week maxgfr/subtool             # Current week (Mon-Sun)
  git-recap -p last-week maxgfr/subtool                # Last week
  git-recap -p current-year maxgfr/subtool             # Current year
  git-recap -p last-year maxgfr/subtool                # Last year
  git-recap -p 2026-01 maxgfr/subtool                  # January 2026
  git-recap -p 2025 maxgfr/subtool                     # Full year 2025
  git-recap -p 3 maxgfr/subtool                        # Current month and the 3 before
  git-recap -p all maxgfr/subtool                      # All commits ever
  git-recap --since 2026-01-05 --until 2026-01-16 .    # Custom date range (sprint)

  ## Output format (-f) and file output (-o)
  git-recap -f markdown -o recap.md maxgfr/subtool     # Markdown saved to file
  git-recap -f json maxgfr/subtool | jq .              # JSON piped to jq
                                                       # (includes commit bodies, and
                                                       # changed files for local repos)

  ## Mode selection (-m)
  git-recap -m summary maxgfr/subtool                  # Stats only
  git-recap -m commits maxgfr/subtool                  # Commit list only
  git-recap -m bullets maxgfr/subtool                  # Bullet points only

  ## Team mode (--team)
  git-recap --team maxgfr/subtool                      # All contributors recap
  git-recap --team -p last-month maxgfr/subtool        # Team recap for last month
  git-recap --team -f markdown -o recap.md maxgfr/subtool  # Team markdown report
  git-recap --team -b develop maxgfr/subtool           # Team recap on develop branch
  git-recap --team --all-branches .                    # All contributors, all branches
  git-recap --team --exclude-author "jdoe" .           # Team recap without jdoe
  git-recap --team --all-commits .                     # Keep bots and release commits

  ## Several repos (GitHub, GitLab and local paths can be mixed)
  git-recap -p last-month maxgfr/subtool https://gitlab.com/group/project .
  git-recap --team -f markdown -o recap.md owner/api owner/web
  git-recap -f json owner/api https://gitlab.example.org/group/app | jq '.repos[].repo'

  ## Repo formats
  git-recap maxgfr/subtool                             # owner/repo
  git-recap https://github.com/maxgfr/subtool          # HTTPS URL
  git-recap git@github.com:maxgfr/subtool.git          # SSH URL
  git-recap https://gitlab.com/group/project           # GitLab project
  git-recap https://gitlab.example.org/group/subgroup/project
                                                       # Self-hosted GitLab, nested
                                                       # groups (GITLAB_TOKEN if private)
HELP
}

# ==============================================================================
# Argument parsing
# ==============================================================================

# _value <option> [value] -> the value; dies when it is missing or empty
_value() {
    [[ -n "${2:-}" ]] || die "Missing value for $1"
    printf '%s' "$2"
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -u|--user)
                # Repeatable: the first is the user, the others their other identities
                if [[ -z "$ARG_USER" ]]; then ARG_USER="$(_value "$@")"
                else ARG_USER_ALIASES+="$(_value "$@")"$'\n'; fi
                shift 2 ;;
            -p|--period)  ARG_PERIOD="$(_value "$@")"; shift 2 ;;
            -m|--mode)    ARG_MODE="$(_value "$@")"; shift 2 ;;
            -f|--format)  ARG_FORMAT="$(_value "$@")"; shift 2 ;;
            -o|--output)  ARG_OUTPUT="$(_value "$@")"; shift 2 ;;
            -b|--branch)  ARG_BRANCH="$(_value "$@")"; shift 2 ;;
            --provider|--model|--lang|--voice)
                die "$1 was removed in git-recap 2.0: AI writing now happens through the git-recap agent skill (npx skills add maxgfr/git-recap)" ;;
            --no-ai)      shift ;;  # Kept for compatibility: git-recap never calls AI
            --since)      ARG_SINCE="$(_value "$@")"; shift 2 ;;
            --until)      ARG_UNTIL="$(_value "$@")"; shift 2 ;;
            --exclude-author)
                ARG_EXCLUDE_AUTHORS+="$(_value "$@")"$'\n'; shift 2 ;;
            --all-commits) ARG_ALL_COMMITS=true; shift ;;
            --pr-repo)    ARG_PR_REPO="$(_value "$@")"; shift 2 ;;
            --team)       ARG_TEAM=true; shift ;;
            --all-branches) ARG_ALL_BRANCHES=true; shift ;;
            --init)       ARG_INIT=true; shift ;;
            -h|--help)    show_help; exit 0 ;;
            -v|--version) echo "git-recap $VERSION"; exit 0 ;;
            -*)           die "Unknown option: $1" ;;
            *)
                [[ -n "$ARG_REPO" ]] || ARG_REPO="$1"
                ARG_REPOS+=("$1"); ARG_REPO_COUNT=$((ARG_REPO_COUNT + 1)); shift ;;
        esac
    done
}

# Options that are accepted but have no effect in this combination
warn_ignored_args() {
    if [[ "$ARG_TEAM" == false && -n "$ARG_EXCLUDE_AUTHORS" ]]; then
        warn "--exclude-author only applies to --team recaps: ignored"
    fi
    if [[ "$ARG_ALL_BRANCHES" == true && -n "$ARG_BRANCH" ]]; then
        warn "-b/--branch is ignored with --all-branches"
    fi
    return 0
}

validate_args() {
    local mode="${ARG_MODE:-$DEFAULT_MODE}"
    local format="${ARG_FORMAT:-$DEFAULT_FORMAT}"

    case "$mode" in
        summary|commits|bullets|all) ;;
        *) die "Invalid mode: $mode (expected: summary, commits, bullets, all)" ;;
    esac

    case "$format" in
        text|markdown|json) ;;
        *) die "Invalid format: $format (expected: text, markdown, json)" ;;
    esac

    if [[ $ARG_REPO_COUNT -gt 1 && -n "$ARG_BRANCH" ]]; then
        die "-b applies to a single repository; with several repos each one uses its default branch"
    fi

    if [[ $ARG_REPO_COUNT -gt 1 && -n "$ARG_PR_REPO" ]]; then
        die "--pr-repo applies to a single repository; with several repos set git config git-recap.prRepo in each local one"
    fi
    if [[ -n "$ARG_PR_REPO" && ! "$ARG_PR_REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
        die "Invalid --pr-repo: $ARG_PR_REPO (expected owner/repo on GitHub)"
    fi

    # A leading dash would be read as an option by git log
    [[ "$ARG_BRANCH" != -* ]] || die "Invalid branch name: $ARG_BRANCH"

    local d
    for d in "$ARG_SINCE" "$ARG_UNTIL"; do
        [[ -z "$d" ]] || _is_valid_date "$d" || die "Invalid date: $d (expected: YYYY-MM-DD)"
    done
    if [[ -n "$ARG_SINCE" && -n "$ARG_UNTIL" && "$ARG_SINCE" > "$ARG_UNTIL" ]]; then
        die "--since ($ARG_SINCE) is after --until ($ARG_UNTIL)"
    fi
    if [[ -n "$ARG_PERIOD" && ( -n "$ARG_SINCE" || -n "$ARG_UNTIL" ) ]]; then
        die "Use either -p/--period or --since/--until, not both"
    fi

    if [[ "$ARG_INIT" == false && -z "$ARG_REPO" ]]; then
        die "Missing required argument: <repo>. Use -h for help."
    fi
}

# ==============================================================================
# Configuration
# ==============================================================================

config_load() {
    if [[ -f "$CONFIG_FILE" ]]; then
        local _line_num=0
        while IFS= read -r _line || [[ -n "$_line" ]]; do
            _line_num=$((_line_num + 1))
            [[ -z "$_line" || "$_line" =~ ^[[:space:]]*# ]] && continue
            if [[ "$_line" =~ ^GIT_RECAP_USER=\"(.*)\"$ ]]; then
                # "login, 'Name, First', email": the user, then their other identities
                GIT_RECAP_USER="${BASH_REMATCH[1]}"
            elif [[ "$_line" =~ ^GIT_RECAP_FORMAT=\"([^\"]*)\"$ ]]; then
                GIT_RECAP_FORMAT="${BASH_REMATCH[1]}"
            elif [[ "$_line" =~ ^GIT_RECAP_(PROVIDER|MODEL|LANG|VOICE)=\"[^\"]*\"$ ]]; then
                :  # Legacy 1.x AI settings: accepted and ignored
            else
                warn "Ignoring unrecognized config line $_line_num in $CONFIG_FILE"
            fi
        done < "$CONFIG_FILE"
    fi
}

# Prints the login of the authenticated gh user, or nothing (the call fails by
# itself without credentials: no separate auth check needed)
detect_github_user() {
    local login
    if command -v gh &>/dev/null && login=$(gh api user --jq '.login' 2>/dev/null </dev/null); then
        [[ "$login" =~ ^[A-Za-z0-9_-]+$ ]] && printf '%s\n' "$login"
    fi
    return 0
}

# Prints the identity GitLab commits are filtered by (the API matches the
# author name or email, not a login): the token owner's commit email, email or
# name, else the global git email, else nothing. A second line gives the name to
# show in the recap: nobody chose to publish a detected email.
detect_gitlab_user() {
    local user=""
    _gitlab_auth
    if [[ -s "$WORK_DIR/gitlab.auth" ]]; then
        user=$(_gitlab_get user '([.commit_email, .email, .name] | map(select(. != null and . != "")) | .[0] // empty), (.name // "")' \
            2>/dev/null) || user=""
    fi
    if [[ -z "$user" ]]; then
        user=$(git config --global user.email 2>/dev/null || true)
        [[ -z "$user" ]] || user+=$'\n'$(git config --global user.name 2>/dev/null || true)
    fi
    [[ -n "$user" ]] && printf '%s\n' "$user"
    return 0
}

# detect_local_repo_user : USER_NAME and USER_EMAIL from the git config of the
# local repo; fails when it sets neither. The author of the last commit is not
# asked: that is often somebody else. With an email only, USER_NAME stays empty
# and USER_PUBLIC is the name that email last committed under.
detect_local_repo_user() {
    [[ -d "$ARG_REPO" ]] || return 1
    git -C "$ARG_REPO" rev-parse --is-inside-work-tree &>/dev/null || return 1

    USER_NAME=$(git -C "$ARG_REPO" config user.name 2>/dev/null || true)
    USER_EMAIL=$(git -C "$ARG_REPO" config user.email 2>/dev/null || true)
    [[ -n "$USER_NAME$USER_EMAIL" ]] || return 1
    if [[ -z "$USER_NAME" ]]; then
        USER_PUBLIC=$(git -C "$ARG_REPO" log -1 --branches --remotes HEAD --no-show-signature --basic-regexp \
            --author=" <$(_bre_escape "$USER_EMAIL")>" --format='%aN' -- 2>/dev/null || true)
        USER_PUBLIC="${USER_PUBLIC:-$NO_AUTHOR}"
    fi
}

# _config_text <user> <format> → the config file with these values, and every
# other line of the current one (comments, unknown settings) as it is
_config_text() {
    local line has_user=false has_format=false
    if [[ -f "$CONFIG_FILE" ]]; then
        while IFS= read -r line || [[ -n "$line" ]]; do
            case "$line" in
                GIT_RECAP_USER=\"*\")   line="GIT_RECAP_USER=\"$1\"" has_user=true ;;
                GIT_RECAP_FORMAT=\"*\") line="GIT_RECAP_FORMAT=\"$2\"" has_format=true ;;
            esac
            printf '%s\n' "$line"
        done < "$CONFIG_FILE"
    else
        echo "# git-recap configuration"
    fi
    [[ "$has_user" == true ]]   || printf 'GIT_RECAP_USER="%s"\n' "$1"
    [[ "$has_format" == true ]] || printf 'GIT_RECAP_FORMAT="%s"\n' "$2"
}

# config_init : asks for the settings and saves them. The current ones are the
# default answers; without any answer (end of input) a config file is not touched.
config_init() {
    info "Initializing git-recap configuration..."

    GIT_RECAP_USER="" GIT_RECAP_FORMAT=""
    config_load
    [[ ! -e "$CONFIG_FILE" ]] || info "$CONFIG_FILE exists: an empty answer keeps the value in brackets"

    local user="$GIT_RECAP_USER" format="${GIT_RECAP_FORMAT:-text}" answer=""
    [[ -n "$user" ]] || user=$(detect_github_user)

    printf 'GitHub username%s: ' "${user:+ [$user]}" >&2
    if ! read -r answer && [[ -z "$answer" && -e "$CONFIG_FILE" ]]; then
        info "No answer: $CONFIG_FILE is unchanged"
        return 0
    fi
    user="${answer:-$user}"
    [[ -n "$user" ]] || die "Username is required"
    # The config file is parsed as KEY="value" lines
    [[ "$user" != *'"'* ]] || die "Invalid username: $user (it cannot contain a double quote)"

    answer=""
    printf 'Default format (text/markdown/json) [%s]: ' "$format" >&2
    read -r answer || true  # end of input counts as an empty answer
    format="${answer:-$format}"
    case "$format" in
        text|markdown|json) ;;
        *) die "Invalid format: $format (expected: text, markdown, json)" ;;
    esac

    _replace_file "$CONFIG_FILE" "$(_config_text "$user" "$format")" || die "Could not write $CONFIG_FILE"
    info "Configuration saved to $CONFIG_FILE"
}

# ==============================================================================
# Period computation
# ==============================================================================

compute_period() {
    if [[ -n "$ARG_SINCE" || -n "$ARG_UNTIL" ]]; then
        SINCE="${ARG_SINCE:+${ARG_SINCE}T00:00:00}"
        UNTIL="${ARG_UNTIL:+${ARG_UNTIL}T23:59:59}"
        PERIOD_LABEL="${ARG_SINCE:-beginning} → ${ARG_UNTIL:-today}"
        [[ -n "$ARG_SINCE" && "$ARG_SINCE" == "$ARG_UNTIL" ]] && RECAP_TITLE="Daily Recap"
        info "Period: $PERIOD_LABEL"
        return
    fi

    local period="${ARG_PERIOD:-$DEFAULT_PERIOD}"
    local today this_month
    today=$(_today)
    this_month="${today:0:7}"

    case "$period" in
        all)
            SINCE=""
            UNTIL=""
            PERIOD_LABEL="All time"
            ;;
        current|current-month)
            SINCE="${this_month}-01T00:00:00"
            UNTIL="$(_month_shift "$this_month" 1)-01T00:00:00"
            PERIOD_LABEL=$(_month_label "$this_month")
            RECAP_TITLE="Monthly Recap"
            ;;
        last|last-month)
            local last_month
            last_month=$(_month_shift "$this_month" -1)
            SINCE="${last_month}-01T00:00:00"
            UNTIL="${this_month}-01T00:00:00"
            PERIOD_LABEL=$(_month_label "$last_month")
            RECAP_TITLE="Monthly Recap"
            ;;
        current-week|last-week)
            # Weeks run Monday to Sunday
            local jdn monday
            jdn=$(_jdn "$today")
            monday=$(( jdn - jdn % 7 ))
            RECAP_TITLE="Weekly Recap"
            PERIOD_LABEL="Current week"
            if [[ "$period" == "last-week" ]]; then
                monday=$(( monday - 7 ))
                PERIOD_LABEL="Last week"
            fi
            SINCE="$(_from_jdn "$monday")T00:00:00"
            UNTIL="$(_from_jdn $(( monday + 7 )))T00:00:00"
            ;;
        current-year|last-year)
            local year=$(( 10#${today:0:4} ))
            [[ "$period" == "last-year" ]] && year=$(( year - 1 ))
            SINCE="${year}-01-01T00:00:00"
            UNTIL="$(( year + 1 ))-01-01T00:00:00"
            PERIOD_LABEL="$year"
            RECAP_TITLE="Yearly Recap"
            ;;
        [0-9]|[0-9][0-9])
            local first_month
            first_month=$(_month_shift "$this_month" "-$(( 10#$period ))")
            SINCE="${first_month}-01T00:00:00"
            UNTIL="$(_month_shift "$this_month" 1)-01T00:00:00"
            PERIOD_LABEL="$(_month_label "$first_month") - $(_month_label "$this_month")"
            ;;
        [0-9][0-9][0-9][0-9]-[0-9][0-9])
            local month=$(( 10#${period:5:2} ))
            [[ $month -ge 1 && $month -le 12 ]] || die "Invalid period: $period (month must be 01-12)"
            SINCE="${period}-01T00:00:00"
            UNTIL="$(_month_shift "$period" 1)-01T00:00:00"
            PERIOD_LABEL=$(_month_label "$period")
            RECAP_TITLE="Monthly Recap"
            ;;
        [0-9][0-9][0-9][0-9])
            SINCE="${period}-01-01T00:00:00"
            UNTIL="$(printf '%04d' $(( 10#$period + 1 )))-01-01T00:00:00"
            PERIOD_LABEL="$period"
            RECAP_TITLE="Yearly Recap"
            ;;
        *)
            die "Invalid period: $period (expected: current-month, last-month, current-week, last-week, current-year, last-year, all, <N>, YYYY-MM, YYYY)"
            ;;
    esac

    if [[ -n "$SINCE" && -n "$UNTIL" ]]; then
        info "Period: $PERIOD_LABEL ($SINCE → $UNTIL)"
    else
        info "Period: $PERIOD_LABEL"
    fi
}

# ==============================================================================
# Repo resolution
# ==============================================================================

# _parse_remote_url <url> → "<provider> TAB <host> TAB <path>" for an
# https://<host>/<path> or git@<host>:<path> URL; fails on anything else.
# github.com is GitHub, a well-known other forge is "unsupported", and any
# other host is GitLab (the only two providers).
_parse_remote_url() {
    local host path
    if [[ "$1" =~ ^https://([^/@]+@)?([^/@]+)/(.*)$ ]]; then
        host="${BASH_REMATCH[2]}" path="${BASH_REMATCH[3]}"
    elif [[ "$1" =~ ^git@([^:/]+):(.*)$ ]]; then
        host="${BASH_REMATCH[1]}" path="${BASH_REMATCH[2]}"
    else
        return 1
    fi
    case "$host" in
        # Well-known forges that are neither GitHub nor GitLab
        bitbucket.org|codeberg.org|gitea.com|dev.azure.com|ssh.dev.azure.com|*.visualstudio.com|sourceforge.net)
            printf 'unsupported\t%s\t%s\n' "$host" "$path"
            return 0 ;;
    esac
    if [[ "$host" == "github.com" ]]; then
        # Keep owner/repo only: URLs copied from a browser carry /tree/..., /pull/...
        path=$(printf '%s\n' "$path" | sed -E 's#^([^/]+/[^/]+).*#\1#; s/\.git$//')
        printf 'github\t%s\t%s\n' "$host" "$path"
    else
        # Projects sit in nested groups; GitLab browser URLs put the rest under /-/
        path="${path%%/-/*}" path="${path%/}" path="${path%.git}"
        printf 'gitlab\t%s\t%s\n' "$host" "$path"
    fi
}

# _is_github_or_local <repo arg> : false for a GitLab or an unsupported host URL
_is_github_or_local() {
    local parsed
    parsed=$(_parse_remote_url "$1") || return 0
    [[ "$parsed" == github$'\t'* ]]
}

# _set_web_url : web, commit and pull/merge request link URLs of REPO_FULL on REPO_HOST
_set_web_url() {
    REPO_WEB_URL="https://${REPO_HOST}/${REPO_FULL}"
    if [[ "$REPO_PROVIDER" == "gitlab" ]]; then
        REPO_COMMIT_URL="${REPO_WEB_URL}/-/commit/"
        REPO_MR_URL="${REPO_WEB_URL}/-/merge_requests/"
        REPO_ISSUE_URL="${REPO_WEB_URL}/-/issues/"
        # "(#N)" is a GitLab issue, not a merge request: no pull request link
        REPO_PR_URL=""
    else
        REPO_COMMIT_URL="${REPO_WEB_URL}/commit/"
        REPO_PR_URL="${REPO_WEB_URL}/pull/"
        REPO_ISSUE_URL="${REPO_WEB_URL}/issues/"
        REPO_MR_URL=""
    fi
}

# _set_github_refs <owner/repo> : "#N" references are pull requests and issues
# of that GitHub repository
_set_github_refs() {
    REPO_PR_URL="https://github.com/$1/pull/"
    REPO_ISSUE_URL="https://github.com/$1/issues/"
}

# _set_pr_repo : --pr-repo, else the local repo's git config git-recap.prRepo,
# names the GitHub repository of "#N" references (a GitLab mirror of a GitHub
# project whose clone has no GitHub remote)
_set_pr_repo() {
    local pr_repo="$ARG_PR_REPO"
    if [[ -z "$pr_repo" && "$REPO_MODE" == "local" ]]; then
        pr_repo=$(git -C "$LOCAL_REPO_DIR" config --get git-recap.prRepo 2>/dev/null || true)
        if [[ -n "$pr_repo" && ! "$pr_repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
            warn "Ignoring git config git-recap.prRepo: $pr_repo (expected owner/repo on GitHub)"
            pr_repo=""
        fi
    fi
    [[ -z "$pr_repo" ]] || _set_github_refs "$pr_repo"
}

# _set_mirror_pr_url <dir> : when the local repo's origin is not on GitHub but
# another remote is (a GitLab mirror of a GitHub project), "(#N)" references
# are pull requests of that GitHub repository
_set_mirror_pr_url() {
    local remote parsed provider host path
    [[ -z "$REPO_PR_URL" ]] || return 0
    while IFS= read -r remote; do
        [[ -n "$remote" && "$remote" != "origin" ]] || continue
        parsed=$(_parse_remote_url "$(git -C "$1" remote get-url "$remote" 2>/dev/null || true)") || continue
        IFS=$'\t' read -r provider host path <<< "$parsed"
        if [[ "$provider" == "github" && -n "$path" ]]; then
            _set_github_refs "$path"
            return 0
        fi
    done < <(git -C "$1" remote 2>/dev/null)
    return 0
}

# _pr_ref <subject> → "<ref> TAB <url>" for the last "(#N)" or "(!N)" of the
# subject (squash merges append the pull request last), url empty when the
# repository has no link for that kind of reference; nothing without one
_pr_ref() {
    local re='^.*\(([#!])([0-9]+)\)' url=""
    [[ "$1" =~ $re ]] || return 0
    if [[ "${BASH_REMATCH[1]}" == "#" ]]; then
        [[ -n "$REPO_PR_URL" ]] && url="${REPO_PR_URL}${BASH_REMATCH[2]}"
    else
        [[ -n "$REPO_MR_URL" ]] && url="${REPO_MR_URL}${BASH_REMATCH[2]}"
    fi
    printf '%s%s\t%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "$url"
}

resolve_repo() {
    local repo="$ARG_REPO" parsed="" provider host path

    # Local path
    if [[ -d "$repo" ]] && git -C "$repo" rev-parse --is-inside-work-tree &>/dev/null; then
        REPO_MODE="local"
        local dir
        dir=$(git -C "$repo" rev-parse --show-toplevel 2>/dev/null) || die "Could not resolve Git repository root: $repo"
        LOCAL_REPO_DIR="$dir"
        REPO_NAME="$(basename "$dir")"
        REPO_FULL="$REPO_NAME"
        REPO_WEB_URL="" REPO_COMMIT_URL="" REPO_PR_URL="" REPO_MR_URL="" REPO_ISSUE_URL=""
        # An origin on GitHub or GitLab gives the commits their links
        parsed=$(_parse_remote_url "$(git -C "$dir" remote get-url origin 2>/dev/null || true)") || parsed=""
        IFS=$'\t' read -r provider host path <<< "$parsed"
        if [[ -n "$path" && "$provider" != "unsupported" ]]; then
            REPO_PROVIDER="$provider" REPO_HOST="$host" REPO_FULL="$path"
            REPO_NAME="${REPO_FULL##*/}"
            _set_web_url
        fi
        _set_mirror_pr_url "$dir"
        _set_pr_repo
        info "Local repo: $REPO_FULL"
        return
    fi

    # A path that is not a work tree must not be mistaken for a GitHub repo
    case "$repo" in
        .|..|./*|../*|/*|"~"*) die "Not a git repository: $repo" ;;
    esac

    REPO_MODE="remote"
    REPO_PROVIDER="github" REPO_HOST="github.com"

    local via=""
    if parsed=$(_parse_remote_url "$repo"); then
        IFS=$'\t' read -r REPO_PROVIDER REPO_HOST repo <<< "$parsed"
        [[ "$REPO_PROVIDER" != "unsupported" ]] \
            || die "Unsupported host: $REPO_HOST (git-recap reads GitHub and GitLab repositories; clone it and pass the local path)"
    else
        case "$repo" in
            */*) ;;
            *)
                # repo name only — prefix with username
                [[ -n "$USER_NAME" ]] || USER_NAME=$(detect_github_user)
                [[ -n "$USER_NAME" ]] || die "Cannot resolve \"$repo\" without a GitHub user. Use owner/repo or -u"
                repo="${USER_NAME}/${repo}"
                via=" (using user: $USER_NAME)"
                ;;
        esac
    fi

    # The name goes into API paths: accept what the provider accepts, nothing else
    if [[ "$REPO_PROVIDER" == "gitlab" ]]; then
        [[ "$repo" =~ ^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)+$ ]] \
            || die "Invalid GitLab project: $ARG_REPO (expected https://<host>/<group>/<project>)"
        via=" (GitLab: $REPO_HOST)"
    else
        [[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] \
            || die "Invalid repository: $ARG_REPO (expected owner/repo, a GitHub or GitLab URL, or a local path)"
    fi

    REPO_FULL="$repo"
    REPO_NAME="${REPO_FULL##*/}"
    _set_web_url
    _set_pr_repo
    info "Repo: ${REPO_FULL}${via}"
}

# _local_ref_exists <revision> : true when <revision> is valid revision syntax
# for commits of the local repo (a ref, main~3, a..b, HEAD^!, :/text)
_local_ref_exists() {
    # rev-parse resolves every form (and fails on unknown names); each object
    # it names must then be a commit: rev-list would silently skip a tree or a
    # blob. "^{}" is what an annotated tag points to, and any other object itself.
    local ids types
    ids=$(git -C "$LOCAL_REPO_DIR" rev-parse --revs-only "$1" -- 2>/dev/null) || return 1
    [[ -n "$ids" ]] || return 1
    types=$(printf '%s\n' "${ids//^/}" | sed 's/$/^{}/' \
        | git -C "$LOCAL_REPO_DIR" cat-file --batch-check='%(objecttype)' 2>/dev/null) || return 1
    [[ "$(printf '%s\n' "$types" | sort -u)" == "commit" ]]
}

# _is_unborn <branch> : true when it is the current branch and has no commit yet,
# false when it exists but cannot be read
_is_unborn() {
    local rc=0
    [[ "$(git -C "$LOCAL_REPO_DIR" symbolic-ref -q HEAD 2>/dev/null)" == "refs/heads/$1" ]] || return 1
    git -C "$LOCAL_REPO_DIR" show-ref --verify --quiet "refs/heads/$1" 2>/dev/null || rc=$?
    [[ $rc -eq 1 ]]
}

# _branch_ref → BRANCH as git is to read it: the full name of a detected branch,
# which a tag of the same name would hide, or what -b gave, as it is
_branch_ref() {
    local ref
    if [[ -z "$ARG_BRANCH" ]]; then
        for ref in "refs/heads/$BRANCH" "refs/remotes/$BRANCH"; do
            if git -C "$LOCAL_REPO_DIR" show-ref --verify --quiet "$ref" 2>/dev/null; then
                printf '%s' "$ref"
                return 0
            fi
        done
    fi
    printf '%s' "$BRANCH"
}

# _warn_if_behind : warns when the local branch being recapped is behind its
# upstream (as of the last fetch): commits already pushed by others, or merged
# through pull requests, would be missing from the recap
_warn_if_behind() {
    local upstream behind ref
    upstream=$(git -C "$LOCAL_REPO_DIR" rev-parse --abbrev-ref --symbolic-full-name "${BRANCH}@{upstream}" 2>/dev/null) || return 0
    [[ -n "$upstream" ]] || return 0
    ref=$(_branch_ref)
    behind=$(git -C "$LOCAL_REPO_DIR" rev-list --count "${ref}..${upstream}" -- 2>/dev/null) || return 0
    if [[ "$behind" =~ ^[0-9]+$ && "$behind" -gt 0 ]]; then
        warn "$BRANCH is $behind commit(s) behind $upstream (as of the last fetch): pass -b $upstream to recap it"
    fi
    return 0
}

detect_default_branch() {
    if [[ "$ARG_ALL_BRANCHES" == true ]]; then
        BRANCH="__all__"
        info "Branch: all branches"
        return
    fi

    if [[ -n "$ARG_BRANCH" ]]; then
        if [[ "$REPO_MODE" == "local" ]] && ! _local_ref_exists "$ARG_BRANCH"; then
            die "Branch not found in $REPO_NAME: $ARG_BRANCH"
        fi
        BRANCH="$ARG_BRANCH"
        info "Branch: $BRANCH"
        return
    fi

    if [[ "$REPO_MODE" == "local" ]]; then
        # origin's default branch when it exists here (as a local branch, else
        # as origin/<branch>), otherwise the current branch
        local default
        default=$(git -C "$LOCAL_REPO_DIR" symbolic-ref refs/remotes/origin/HEAD 2>/dev/null | sed 's#refs/remotes/origin/##' || true)
        if [[ -n "$default" ]] && _local_ref_exists "refs/heads/$default"; then
            BRANCH="$default"
        elif [[ -n "$default" ]] && _local_ref_exists "refs/remotes/origin/$default"; then
            BRANCH="origin/$default"
        else
            BRANCH=$(git -C "$LOCAL_REPO_DIR" branch --show-current 2>/dev/null || true)
        fi
        [[ -z "$BRANCH" ]] && BRANCH="HEAD"
        _warn_if_behind
    elif [[ "$REPO_PROVIDER" == "gitlab" ]]; then
        # An empty project has no default branch (and nothing to list)
        BRANCH=$(_gitlab_get "$(_gl_project)" 'if has("default_branch") then .default_branch // empty
            else error("no default branch: its code cannot be read") end') || exit 1
    else
        BRANCH=$(_github_get "repos/${REPO_FULL}" '.default_branch // error("no default branch")') || exit 1
    fi

    info "Branch: ${BRANCH:-none (empty project)}"
}

# ==============================================================================
# Dependencies
# ==============================================================================

check_dependencies() {
    command -v git &>/dev/null || die "git is required but not found"

    local format="${ARG_FORMAT:-$DEFAULT_FORMAT}"
    if [[ "$format" == "json" ]]; then
        command -v jq &>/dev/null || die "jq is required for JSON format"
    fi

    if [[ "${REPO_MODE:-remote}" == "remote" && "$REPO_PROVIDER" == "gitlab" ]]; then
        command -v curl &>/dev/null || die "curl is required for GitLab repos"
        command -v jq &>/dev/null || die "jq is required for GitLab repos"
    elif [[ "${REPO_MODE:-remote}" == "remote" ]]; then
        if ! command -v gh &>/dev/null; then
            command -v curl &>/dev/null || die "gh or curl is required for remote repos"
            command -v jq &>/dev/null || die "jq is required when using curl fallback"
        fi
    fi
}

# ==============================================================================
# Fetch commits
# ==============================================================================

# Commits travel as TSV: hash, subject, date, plus the author in team mode.
# Every fetcher takes <mode> ("team" or "") and <fields> (3 or 4).

# _urlencode <string> [all] → percent-encoded query parameter value (byte-wise).
# With "all", "/" is encoded too, as in a GitLab project id (group%2Fproject).
_urlencode() {
    local s="$1" keep="/" out="" c code hex i
    [[ "${2:-}" == "all" ]] && keep=""
    for (( i = 0; i < ${#s}; i++ )); do
        c="${s:i:1}"
        case "$c" in
            [a-zA-Z0-9._~-]|"$keep") out+="$c" ;;
            *)
                printf -v code '%d' "'$c"
                printf -v hex '%%%02X' $(( code & 255 ))
                out+="$hex"
                ;;
        esac
    done
    printf '%s' "$out"
}

# _split_identity_list <comma-separated list> → one trimmed identity per line.
# An item in single or double quotes keeps its commas ('Doe, Jane'). The closing
# quote is the one before a comma or the end: 'O'Brien, Pat' is one item, and
# the quote of an unquoted O'Brien an ordinary character.
_split_identity_list() {
    local rest="$1" item
    local re_single="^'(([^']|'[^',[:space:]])+)'[[:space:]]*(,(.*))?\$"
    local re_double='^"(([^"]|"[^",[:space:]])+)"[[:space:]]*(,(.*))?$'
    while [[ -n "$rest" ]]; do
        rest="${rest#"${rest%%[![:space:]]*}"}"
        if [[ "$rest" =~ $re_single || "$rest" =~ $re_double ]]; then
            item="${BASH_REMATCH[1]}" rest="${BASH_REMATCH[4]}"
        else
            item="${rest%%,*}"
            if [[ "$rest" == *,* ]]; then rest="${rest#*,}"; else rest=""; fi
        fi
        item="${item#"${item%%[![:space:]]*}"}" item="${item%"${item##*[![:space:]]}"}"
        [[ -z "$item" ]] || printf '%s\n' "$item"
    done
}

# _set_user <identities> : USER_NAME, then USER_ALIASES, from one identity per line
_set_user() {
    local list
    # Without surrounding spaces, blank lines or repeats
    list=$(printf '%s\n' "$1" | awk '{ gsub(/^[ \t]+|[ \t]+$/, "") } $0 != "" && !seen[$0]++')
    USER_NAME="${list%%$'\n'*}"
    # Without a name, a local recap would take the commits of everybody
    [[ -n "$USER_NAME" ]] || die "The user given by -u or GIT_RECAP_USER is empty"
    USER_ALIASES=""
    if [[ "$list" == *$'\n'* ]]; then USER_ALIASES="${list#*$'\n'}"; fi
}

# _user_identities → the user, then their other identities, one per line
_user_identities() {
    printf '%s\n' "$USER_NAME"
    [[ -z "$USER_ALIASES" ]] || printf '%s\n' "$USER_ALIASES"
}

# _shown_user → the user as named in the recap
_shown_user() { printf '%s' "${USER_PUBLIC:-$USER_NAME}"; }

# _user_label → the user, with how many other identities are searched
_user_label() {
    local n=0
    [[ -z "$USER_ALIASES" ]] || n=$(printf '%s\n' "$USER_ALIASES" | wc -l | tr -d ' ')
    if [[ $n -gt 0 ]]; then printf '%s (+%s other identit%s)' "$USER_NAME" "$n" "$([[ $n -eq 1 ]] && echo y || echo ies)"
    else printf '%s' "$USER_NAME"; fi
}

# _commits_query <ref> <mode> [ref param] [author] : commits API query string
_commits_query() {
    local query
    query="${3:-sha}=$(_urlencode "$1")"
    [[ "$2" == "team" ]] || query+="&author=$(_urlencode "${4:-$USER_NAME}")"
    query+="&per_page=100"
    [[ -n "$SINCE" ]] && query+="&since=$(_to_utc "$SINCE")"
    [[ -n "$UNTIL" ]] && query+="&until=$(_to_utc "$(_last_instant "$UNTIL")")"
    printf '%s' "$query"
}

# _bre_escape <text> → basic regular expression matching that text only
_bre_escape() { printf '%s' "$1" | sed 's/[][\.*^$]/\\&/g'; }

# _warn_if_shallow : a shallow clone holds the newest commits only, and git
# counts every file of its oldest one as added
_warn_if_shallow() {
    [[ "$(git -C "$LOCAL_REPO_DIR" rev-parse --is-shallow-repository 2>/dev/null)" == true ]] || return 0
    warn "$REPO_NAME is a shallow clone: older commits are missing from the recap, and the line counts of its oldest commit are wrong (git fetch --unshallow)"
}

# _local_copies <git log args...> : writes to WORK_DIR/copies the hashes (%h) of
# the commits that are a copy of a newer listed one, as a rebase or a
# cherry-pick leaves on another branch: same author, author time and subject,
# and the same changed lines (whatever is around them). Two such commits on one
# line of history are different commits (a script can make several a second), so
# both are kept. Diffs are only made for commits that share the first three.
_local_copies() {
    local tmp="$WORK_DIR/copies"
    : > "$tmp" || return 1
    # Lines of "group TAB full hash TAB %h", newest first
    git -C "$LOCAL_REPO_DIR" log "$@" --format='%H%x1f%h%x1f%at %ae %s' -- | awk -F'\037' '
        { key = substr($0, length($1 $2) + 3); n[key]++; full[NR] = $1; short[NR] = $2; keys[NR] = key; if (!(key in id)) id[key] = NR }
        END { for (i = 1; i <= NR; i++) if (n[keys[i]] > 1) print id[keys[i]] "\t" full[i] "\t" short[i] }' > "$tmp.same" || return 1
    [[ -s "$tmp.same" ]] || return 0

    # -U0: the lines around a change may differ on the other branch.
    # --full-index: binary files are told apart by their blobs.
    cut -f2 "$tmp.same" \
        | git -C "$LOCAL_REPO_DIR" diff-tree --stdin --root -p -U0 --full-index --no-renames --no-ext-diff --no-textconv --no-color \
        | git -C "$LOCAL_REPO_DIR" patch-id --stable > "$tmp.patches" || return 1
    # The group gains the patch id ("-" for a commit that changes nothing)
    awk -v OFS='\t' '
        FILENAME == ARGV[1] { patch[$2] = $1; next }
        { key = $1 " " (($2 in patch) ? patch[$2] : "-"); n[key]++; line[FNR] = $2 OFS $3; keys[FNR] = key }
        END { for (i = 1; i <= FNR; i++) if (n[keys[i]] > 1) print line[i], keys[i] }' \
        "$tmp.patches" "$tmp.same" > "$tmp.groups" || return 1
    [[ -s "$tmp.groups" ]] || return 0

    # One walk of the history answers "is one an ancestor of the other?" for
    # every group: a git merge-base per pair takes minutes on a rewritten history
    cut -f1 "$tmp.groups" | git -C "$LOCAL_REPO_DIR" rev-list --stdin --topo-order --reverse --parents > "$tmp.graph" || return 1
    awk -F'\t' '
        # Marks the members of group g that are ancestors of commit c. A commit
        # is deeper than its ancestors: the walk stops at the depth of the oldest.
        function mark(c, g, floor,    top, stack, k, p, parents) {
            walk++; top = 1; stack[1] = c
            while (top) {
                c = stack[top--]
                k = split(up[c], parents, " ")
                while (k) {
                    p = parents[k--]
                    if (seen[p] == walk || depth[p] < floor) continue
                    seen[p] = walk
                    if (group[p] == g) related[walk, p] = 1
                    stack[++top] = p
                }
            }
            return walk
        }
        FILENAME == ARGV[1] { group[$1] = $3; count[$3]++; member[$3, count[$3]] = $1; short[$1] = $2; order[++groups] = $3; next }
        {
            k = split($0, field, " "); d = 0
            for (i = 2; i <= k; i++) if (depth[field[i]] > d) d = depth[field[i]]
            depth[field[1]] = d + 1; up[field[1]] = substr($0, length(field[1]) + 2)
        }
        END {
            for (o = 1; o <= groups; o++) {
                g = order[o]; if (g in done) continue; done[g] = 1
                floor = 0
                for (i = 1; i <= count[g]; i++) { d = depth[member[g, i]]; if (!floor || d < floor) floor = d }
                kept = 0; split("", related)
                for (i = 1; i <= count[g]; i++) w[i] = mark(member[g, i], g, floor)
                for (i = 1; i <= count[g]; i++) {
                    c = member[g, i]; copy = 0
                    for (j = 1; j <= kept && !copy; j++)
                        copy = !((w[i], member[g, keep[j]]) in related) && !((w[keep[j]], c) in related)
                    if (copy) print short[c]; else keep[++kept] = i
                }
            }
        }' "$tmp.groups" "$tmp.graph" > "$tmp"
}

# _without_copies : stdin = rows → the rows of the commits that _local_copies did not list
_without_copies() {
    COPIES="$WORK_DIR/copies" awk -F'\t' '
        BEGIN { while ((getline hash < ENVIRON["COPIES"]) > 0) skip[hash] = 1 }
        !($1 in skip)'
}

_fetch_local() {
    local mode="$1"
    # --no-show-signature: log.showSignature would mix gpg output into the rows
    local git_args=(--no-show-signature)
    if [[ "$ARG_ALL_BRANCHES" == true ]]; then
        # Not --all: that also walks refs/stash and refs/notes
        git_args+=(--branches --remotes --tags)
        # ...plus HEAD, which may be detached on a commit no branch contains
        _local_ref_exists HEAD && git_args+=(HEAD)
    else
        local ref
        ref=$(_branch_ref)
        if ! _local_ref_exists "$ref"; then
            # A branch without any commit has nothing to list
            _is_unborn "$BRANCH" || die "Could not read $BRANCH in $LOCAL_REPO_DIR"
            return 0
        fi
        git_args+=("$ref")
    fi
    local row_format='%h%x1f%s%x1f%ad%x1f%aN'
    if [[ "$mode" != "team" ]]; then
        row_format='%h%x1f%s%x1f%ad'
        if [[ "$USER_DETECTED" == true ]]; then
            # Nobody typed this name: "Max" must not collect the work of "Max
            # Power". Git matches "Name <email>": anchor both ends.
            git_args+=(--basic-regexp)
            [[ "$USER_NAME" == "$USER_EMAIL" ]] || git_args+=(--author="^$(_bre_escape "$USER_NAME") <")
            [[ -z "$USER_EMAIL" ]] || git_args+=(--author=" <$(_bre_escape "$USER_EMAIL")>")
        else
            # --fixed-strings: a name such as "dependabot[bot]" is not a regex
            local who
            while IFS= read -r who; do
                [[ -n "$who" ]] && git_args+=(--author="$who")
            done <<< "$(_user_identities)"
            git_args+=(--fixed-strings)
        fi
    fi
    git_args+=(--no-merges)
    if [[ -n "$SINCE" ]]; then
        # --since stops at the first older commit: one commit made with a wrong
        # clock, or rebased with its old date, would hide everything below it.
        # Git 2.37 has an option that reads the whole history instead.
        local since_opt="--since"
        git -C "$LOCAL_REPO_DIR" log -n 0 --since-as-filter="$SINCE" &>/dev/null && since_opt="--since-as-filter"
        git_args+=("${since_opt}=$SINCE")
    fi
    [[ -n "$UNTIL" ]] && git_args+=(--until="$(_last_instant "$UNTIL")")
    _warn_if_shallow
    : > "$WORK_DIR/copies"
    if [[ "$ARG_ALL_BRANCHES" == true ]]; then
        _local_copies "${git_args[@]}" || die "Could not compare the commits of the branches in $LOCAL_REPO_DIR"
        [[ ! -s "$WORK_DIR/copies" ]] || info "Skipped $(wc -l < "$WORK_DIR/copies" | tr -d ' ') commit(s) that are rebased or cherry-picked copies of listed ones"
    fi
    # Days in the user's time zone, like the period bounds.
    # The trailing "--" keeps a branch named like a path from being ambiguous
    git -C "$LOCAL_REPO_DIR" log "${git_args[@]}" --date=format-local:%Y-%m-%d --format="$row_format" -- | _tsv_rows \
        | _without_copies || die "git log failed in $LOCAL_REPO_DIR"
    _collect_local_details "${git_args[@]}"
    if _wants_identities "$mode"; then
        git -C "$LOCAL_REPO_DIR" log "${git_args[@]}" --format='%aN%x1f%aN%x1f%aE%x1f0' -- \
            | awk -F'\037' -v OFS='\t' -v no_author="$NO_AUTHOR" '{
                for (i = 1; i <= NF; i++) gsub(/\t/, " ", $i)
                if ($1 == "") $1 = $2 = no_author
                $1 = $1
                print
            }' | sort -u >> "$WORK_DIR/identities" || die "git log failed in $LOCAL_REPO_DIR"
    fi
}

# _wants_identities <mode> : true when the fetch records who each author key is
# (multi-repo team mode: authors are merged across providers, see _identity_map)
_wants_identities() { [[ "$1" == "team" && -n "$MULTI_SEEN" ]]; }

# _split_identities : stdin = rows and \x1e identity lines; the identity lines
# go to WORK_DIR/identities, the rows to stdout
_split_identities() {
    IDS="$WORK_DIR/identities" awk '
        substr($0, 1, 1) == "\036" { print substr($0, 2) >> ENVIRON["IDS"]; next }
        { print }'
}

# _github_die <error text> : exit with a readable message for a failed API call.
# The HTTP status is read from a "(HTTP nnn)" marker, as printed by gh.
_github_die() {
    local err="$1" status=""
    [[ "$err" =~ \(HTTP\ ([0-9]{3})\) ]] && status="${BASH_REMATCH[1]}"
    case "$status" in
        401)
            if ! command -v gh &>/dev/null || [[ -n "${GH_TOKEN:-${GITHUB_TOKEN:-}}" ]]; then
                die "GitHub rejected the credentials. Check GH_TOKEN / GITHUB_TOKEN"
            fi
            die "GitHub rejected the credentials. Run: gh auth login" ;;
        403|429) die "Access denied (rate limit or permissions): ${REPO_FULL}" ;;
        404)
            if [[ -n "$ARG_BRANCH" && "$ARG_ALL_BRANCHES" == false ]]; then
                die "Repository or branch not found: ${REPO_FULL} (branch: ${ARG_BRANCH})"
            fi
            die "Repository not found: ${REPO_FULL}" ;;
    esac
    # No HTTP status: the request never reached the API. Only now is it worth
    # asking gh whether it is logged in (the check costs a network round trip).
    if [[ -z "$status" ]] && command -v gh &>/dev/null && ! gh auth status &>/dev/null; then
        warn "gh is not authenticated (or GitHub is unreachable). Run: gh auth login"
    fi
    die "GitHub API error: ${err:-unknown error}"
}

# _is_empty_repo <url or path> : true when HTTP 409 means that the GitHub
# repository has no commit: on its commit list, and before any page of it was
# read. Anywhere else it is a failure like another.
_is_empty_repo() {
    [[ "$REPO_PROVIDER" == "github" && "$1" == */commits\?* && ! -e "$WORK_DIR/commits.read" ]]
}

# _page_read <url or path> : remembers that commits were read (see _is_empty_repo)
_page_read() { [[ "$1" != */commits\?* ]] || : > "$WORK_DIR/commits.read"; }

# _github_get <path?query> <jq filter> → filtered output of a paginated GitHub
# API GET, through gh or, without it, curl. Any failure aborts: a partial
# result is never returned. An empty repository (HTTP 409) yields nothing.
_github_get() {
    local path="$1" filter="$2" out err
    if ! command -v gh &>/dev/null; then
        _github_get_curl "$path" "$filter"
        return
    fi
    # Each page starts with a \x1d line: gh takes a page without content for a
    # success, and prints the body of an error page
    if ! out=$(gh api "$path" --paginate --jq '"\u001d", ('"$filter"')' 2>"$WORK_DIR/api.err" </dev/null); then
        err=$(cat "$WORK_DIR/api.err")
        [[ "$err" == *"(HTTP 409)"* && "$out" != $'\035'* ]] && _is_empty_repo "$path" && return 0
        _github_die "$err"
    fi
    [[ "$out" == $'\035'* ]] || die "GitHub API error: empty answer to $path"
    _page_read "$path"
    printf '%s\n' "$out" | awk '$0 != "\035"'
}

# _https_host <url> → its host[:port], lowercased and without the default port;
# fails on anything but a plain https URL (credentials in it included)
_https_host() {
    local host
    [[ "$1" == https://* && "$1" != *[\\[:space:][:cntrl:]]* ]] || return 1
    host="${1#https://}" host="${host%%[/?#]*}"
    [[ -n "$host" && "$host" != *@* ]] || return 1
    host=$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]') || return 1
    printf '%s' "${host%:443}"
}

# _linked_url <url> <API host> → the URL to request for a page link or a
# redirect of the API; fails when it is not https. Behind a proxy that ends
# TLS, a server may write its own links with http://: those stay on https.
_linked_url() {
    local url="$1"
    [[ "$url" == http://* && "$(_https_host "https://${url#http://}")" == "$2" ]] && url="https://${url#http://}"
    _https_host "$url" >/dev/null || return 1
    printf '%s' "$url"
}

# _curl_pages <url> <filter> <API name> <die function> <auth header file> [curl args...]
# → filtered output of every page of a curl GET, following redirects and Link
# rel="next". The auth header is for the host of <url>: redirects are followed
# here, not by curl, so that no other host is ever sent it. A failure goes to
# <die function> as "<message> (HTTP nnn)"; an empty GitHub repository (HTTP 409)
# yields nothing.
_curl_pages() {
    local url="$1" filter="$2" api="$3" die_fn="$4" auth="$5" host result status link hops=0
    local body="$WORK_DIR/curl.body" headers="$WORK_DIR/curl.headers" request
    shift 5
    host=$(_https_host "$url") || die "Invalid $api API address: $url"
    while [[ -n "$url" ]]; do
        # -g: brackets in a URL are data, not a glob. --no-location: a
        # ~/.curlrc may ask curl to follow redirects with the credentials
        request=(-sS -g --no-location -o "$body" -D "$headers" -w '%{http_code} %{redirect_url}' "$@")
        [[ "$(_https_host "$url")" == "$host" ]] && request+=(-H "@$auth")
        if ! result=$(curl "${request[@]}" "$url" 2>"$WORK_DIR/api.err"); then
            "$die_fn" "$(cat "$WORK_DIR/api.err")"
        fi
        status="${result%% *}" link=""
        case "$status" in
            200)
                # "input" fails on a page without content
                jq -n -r "input | ($filter)" "$body" || die "Unexpected response from the $api API: $url"
                _page_read "$url"
                link=$(sed -n 's/.*<\([^>]*\)>; *rel="next".*/\1/p' "$headers" | tr -d '\r') \
                    || die "Could not read the page links of the $api API: $url"
                hops=0 ;;
            301|302|303|307|308)
                [[ "$result" == *" "?* ]] && link="${result#* }"
                hops=$((hops + 1))
                [[ -n "$link" && $hops -le 10 ]] || die "Too many or invalid redirects from the $api API: $url" ;;
            *)
                [[ "$status" == 409 ]] && _is_empty_repo "$url" && return 0
                "$die_fn" "$(command jq -r '.message // .error // empty | if type == "string" then . else tojson end' \
                "$body" 2>/dev/null) (HTTP ${status})" ;;
        esac
        url=""
        if [[ -n "$link" ]]; then
            url=$(_linked_url "$link" "$host") || die "The $api API points to an address that is not https: $link"
        fi
    done
}

# curl backend of _github_get: authenticated with GH_TOKEN / GITHUB_TOKEN when set
_github_get_curl() {
    local auth="$WORK_DIR/curl.auth" token="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
    # The token goes through a header file, so that it never shows in ps
    if [[ -n "$token" ]]; then
        (umask 077; printf 'Authorization: Bearer %s\n' "$token" > "$auth")
    else
        : > "$auth"
    fi
    _curl_pages "https://api.github.com/$1" "$2" GitHub _github_die "$auth" \
        -H "Accept: application/vnd.github+json"
}

# --- GitLab (gitlab.com or a self-hosted instance, REST API v4, curl only) ---

# _gitlab_die <error text> : exit with a readable message for a failed API call
_gitlab_die() {
    local err="$1" status=""
    [[ "$err" =~ \(HTTP\ ([0-9]{3})\) ]] && status="${BASH_REMATCH[1]}"
    case "$status" in
        401) die "GitLab rejected the credentials for ${REPO_HOST}. Set GITLAB_TOKEN (scope read_api) or run: glab auth login --hostname ${REPO_HOST}" ;;
        403|429) die "Access denied (rate limit or permissions): ${REPO_FULL} on ${REPO_HOST}" ;;
        # GitLab answers 404, not 401, for a private project read without a token
        404) die "Project not found: ${REPO_FULL} on ${REPO_HOST} (private projects need GITLAB_TOKEN)" ;;
    esac
    die "GitLab API error: ${err:-unknown error}"
}

# _gitlab_token_host → the host GITLAB_TOKEN / GL_TOKEN is for: the one named by
# GITLAB_HOST or GL_HOST (as for glab), else the only GitLab host of the command
# line. Nothing when there are several: a token belongs to one of them.
_gitlab_token_host() {
    local host="${GITLAB_HOST:-${GL_HOST:-}}" repo parsed provider found=""
    if [[ -n "$host" ]]; then
        host="${host#*://}"
        _https_host "https://$host" || true
        return 0
    fi
    for repo in "${ARG_REPOS[@]}"; do
        # A local clone is read without the API
        [[ ! -d "$repo" ]] || continue
        parsed=$(_parse_remote_url "$repo") || continue
        IFS=$'\t' read -r provider host _ <<< "$parsed"
        [[ "$provider" == "gitlab" ]] || continue
        host=$(_https_host "https://$host") || continue
        [[ -z "$found" || "$found" == "$host" ]] || return 0
        found="$host"
    done
    printf '%s' "$found"
}

# _gitlab_auth : writes the auth header file once, empty without a token (public
# projects need none). Token: GITLAB_TOKEN or GL_TOKEN when it is for this host,
# else the one glab stores for it.
# Bearer, not PRIVATE-TOKEN: it also takes the OAuth tokens glab stores.
_gitlab_auth() {
    local auth="$WORK_DIR/gitlab.auth" token="${GITLAB_TOKEN:-${GL_TOKEN:-}}" token_host
    [[ -f "$auth" ]] && return 0
    if [[ -n "$token" ]]; then
        token_host=$(_gitlab_token_host)
        if [[ "$token_host" != "$(_https_host "https://$REPO_HOST")" ]]; then
            token=""
            if [[ -n "$token_host" ]]; then
                warn "GITLAB_TOKEN is for $token_host (GITLAB_HOST): not sent to $REPO_HOST"
            else
                warn "GITLAB_TOKEN not sent to $REPO_HOST: the repositories are on several GitLab hosts. Set GITLAB_HOST to the token's host"
            fi
        fi
    fi
    if [[ -z "$token" ]] && command -v glab &>/dev/null; then
        # glab answers with a token of the environment for any host: only the
        # one it stores for this host is wanted
        token=$(unset GITLAB_TOKEN GL_TOKEN GITLAB_ACCESS_TOKEN OAUTH_TOKEN
            glab config get token --host "$REPO_HOST" 2>/dev/null </dev/null || true)
    fi
    # The token goes through a header file, so that it never shows in ps
    if [[ -n "$token" ]]; then
        (umask 077; printf 'Authorization: Bearer %s\n' "$token" > "$auth")
    else
        : > "$auth"
    fi
}

# _gl_project → API path of the project (its id is the URL-encoded full path)
_gl_project() { printf 'projects/%s' "$(_urlencode "$REPO_FULL" all)"; }

# _gitlab_get <path?query> <jq filter> → filtered output of a paginated GitLab
# API GET. Any failure aborts: a partial result is never returned.
_gitlab_get() {
    _gitlab_auth
    _curl_pages "https://${REPO_HOST}/api/v4/$1" "$2" GitLab _gitlab_die "$WORK_DIR/gitlab.auth"
}

# _fetch_remote <mode> <fields> : commits of the remote repo through the API of
# its provider (both list commits newest first, 100 per page)
# _remote_ref_commits <get> <base> <ref> <mode> <ref param> <filter> : the
# commits of one ref, for each identity of the user (every author in team mode)
_remote_ref_commits() {
    local get="$1" base="$2" ref="$3" mode="$4" ref_param="$5" filter="$6" who
    if [[ "$mode" == "team" ]]; then
        "$get" "${base}/commits?$(_commits_query "$ref" "$mode" "$ref_param")" "$filter" || exit 1
        return 0
    fi
    while IFS= read -r who; do
        [[ -z "$who" ]] && continue
        "$get" "${base}/commits?$(_commits_query "$ref" "$mode" "$ref_param" "$who")" "$filter" || exit 1
    done <<< "$(_user_identities)" || exit 1
}

# jq: the page of a list, or an error when it is anything else
_JQ_LIST='if type == "array" then . else error("a list was expected") end'

_fetch_remote() {
    local mode="$1" fields="$2" get=_github_get filter base="repos/${REPO_FULL}" ref_param=sha raw ids=""
    _wants_identities "$mode" && ids="ids"
    filter=$(_gh_commit_jq "$mode" "$ids")
    if [[ "$REPO_PROVIDER" == "gitlab" ]]; then
        get=_gitlab_get base="$(_gl_project)/repository" ref_param=ref_name
        filter=$(_gl_commit_jq "$mode" "$ids")
    fi

    filter="$_JQ_LIST | $filter"

    if [[ "$ARG_ALL_BRANCHES" == true ]]; then
        local branches branch
        branches=$("$get" "${base}/branches?per_page=100" "$_JQ_LIST | .[].name") || exit 1
        raw=$(
            while IFS= read -r branch; do
                [[ -z "$branch" ]] && continue
                _remote_ref_commits "$get" "$base" "$branch" "$mode" "$ref_param" "$filter" || exit 1
            done <<< "$branches" || exit 1
        ) || exit 1
        [[ -z "$ids" ]] || raw=$(printf '%s\n' "$raw" | _split_identities)
        # A commit reachable from several branches is listed once
        raw=$(printf '%s\n' "$raw" | awk '!seen[$0]++')
    elif [[ -n "$BRANCH" ]]; then
        raw=$(_remote_ref_commits "$get" "$base" "$BRANCH" "$mode" "$ref_param" "$filter") || exit 1
        [[ -z "$ids" ]] || raw=$(printf '%s\n' "$raw" | _split_identities)
        if [[ "$mode" != "team" && -n "$USER_ALIASES" ]]; then
            # Commits found under several identities are listed once
            raw=$(printf '%s\n' "$raw" | awk 'NF && !seen[$0]++')
        fi
    else
        raw=""  # An empty GitLab project has no default branch
    fi

    printf '%s\n' "$raw" | _abbreviate | _split_details "$fields"
}

# _warn_unknown_github_users : GitHub answers an empty list, not an error, for an
# author it does not know. Says so when nothing was found.
_warn_unknown_github_users() {
    local who err
    while IFS= read -r who; do
        case "$who" in
            ""|*@*) continue ;;
            *[!A-Za-z0-9_-]*) warn "\"$who\" is not a GitHub login or email: GitHub finds no commits by name"; continue ;;
        esac
        err=$( (_github_get "users/$who" '.login') 2>&1 >/dev/null) || [[ "$err" != *"not found"* ]] \
            || warn "GitHub has no user \"$who\": check -u"
    done <<< "$(_user_identities)"
}

# fetch_commits [team] → filtered commit TSV (empty line when there is none)
fetch_commits() {
    local mode="${1:-}" fields=3 what="commits" suffix=""
    if [[ "$mode" == "team" ]]; then
        fields=4 what="all commits" suffix=", team mode"
    fi

    # Errors inside $(...) do not stop the caller: propagate them explicitly
    local commits=""
    if [[ "$REPO_MODE" == "local" ]]; then
        info "Fetching ${what} (local${suffix})..."
        commits=$(_fetch_local "$mode") || exit 1
    else
        local client="gh api"
        command -v gh &>/dev/null || client="curl"
        [[ "$REPO_PROVIDER" == "gitlab" ]] && client="gitlab api (${REPO_HOST})"
        info "Fetching ${what} (${client}${suffix})..."
        commits=$(_fetch_remote "$mode" "$fields") || exit 1
    fi

    # Newest day first: git and the APIs order by commit date, and the day shown
    # is the author date, which a rebase leaves behind
    commits=$(printf '%s\n' "$commits" | sort -s -t$'\t' -k3,3r | filter_noise "$fields") \
        || die "Could not sort the commits of $REPO_FULL"
    _check_tools

    if [[ -z "$commits" ]]; then
        if [[ "$mode" == "team" ]]; then
            warn "No commits found on $REPO_FULL ($PERIOD_LABEL)"
        else
            warn "No commits found for $USER_NAME on $REPO_FULL ($PERIOD_LABEL)"
            [[ "$REPO_MODE" == "local" || "$REPO_PROVIDER" == "gitlab" ]] || _warn_unknown_github_users
        fi
        echo ""
        return
    fi

    local count
    count=$(echo "$commits" | wc -l | tr -d ' ')
    if [[ "$mode" == "team" ]]; then
        local author_count
        author_count=$(echo "$commits" | cut -f4 | sort -u | wc -l | tr -d ' ')
        info "Found $count commit(s) from $author_count contributor(s)"
    else
        info "Found $count commit(s)"
    fi

    echo "$commits"
}

# ==============================================================================
# Stats
# ==============================================================================

# compute_stats <rows> → total|first_date|last_date|busiest_day|busiest_count|
#                        active_days|avg_per_day|busiest_weekday|longest_streak
compute_stats() {
    local commits="$1"
    [[ -z "$commits" ]] && return

    printf '%s\n' "$commits" | awk -F'\t' '
        # Julian day number of YYYY-MM-DD (jdn % 7 is 0 on Mondays)
        function jdn(date,    p, y, m, d, a) {
            split(date, p, "-")
            y = p[1] + 0; m = p[2] + 0; d = p[3] + 0
            a = int((14 - m) / 12); y = y + 4800 - a; m = m + 12 * a - 3
            return d + int((153 * m + 2) / 5) + 365 * y + int(y / 4) - int(y / 100) + int(y / 400) - 32045
        }
        length($0) > 0 {
            total++
            date = $3 ""
            if (!(date in per_day)) {
                j = jdn(date)
                on_day[j] = 1
                if (active_days == 0 || j < first_j) first_j = j
                if (active_days == 0 || j > last_j) last_j = j
                active_days++
            }
            per_day[date]++
            if (first == "" || date < first) first = date
            if (date > last) last = date
        }
        END {
            if (total == 0) exit

            # Busiest day: most commits, the latest one on a tie
            busiest_day = ""; busiest_count = 0
            for (date in per_day) {
                if (per_day[date] > busiest_count || (per_day[date] == busiest_count && (date "") > busiest_day)) {
                    busiest_count = per_day[date]
                    busiest_day = date ""
                }
                per_weekday[(jdn(date) + 1) % 7] += per_day[date]  # 0 = Sunday
            }

            # Busiest weekday: the first one in the week on a tie
            split("Sunday Monday Tuesday Wednesday Thursday Friday Saturday", names, " ")
            best = 0; most = 0
            for (i = 0; i <= 6; i++) {
                if (per_weekday[i] + 0 > most) { most = per_weekday[i]; best = i }
            }

            # Longest streak of consecutive days with commits
            streak = 0; longest = 0
            for (j = first_j; j <= last_j; j++) {
                if (j in on_day) { streak++; if (streak > longest) longest = streak } else streak = 0
            }

            printf "%d|%s|%s|%s|%d|%d|%.1f|%s|%d", total, first, last, busiest_day, busiest_count,
                active_days, total / active_days, names[best + 1], longest
        }'
}

# ==============================================================================
# Output
# ==============================================================================
# The recap carries raw commit subjects as bullets; summaries and rewritten
# bullets are added by the git-recap agent skill.

# _wants <section> : true when the mode shows <section> (bullets or commits)
_wants() { [[ "$ARG_MODE" == "$1" || "$ARG_MODE" == "all" ]]; }

# _subjects <rows> → commit subjects, one per line
_subjects() { printf '%s\n' "$1" | cut -f2; }

# _print_bullets <bullets> <prefix> : one prefixed line per bullet
# (printf, not echo: a subject may be "-n" or "-e")
_print_bullets() {
    local line
    while IFS= read -r line; do
        [[ -n "$line" ]] && printf '%s%s\n' "$2" "$line"
    done <<< "$1"
    return 0
}

# _print_commits_text <rows> <indent> : commits grouped under their date
_print_commits_text() {
    local indent="$2" hash msg date prev_date=""
    while IFS=$'\t' read -r hash msg date; do
        if [[ "$date" != "$prev_date" ]]; then
            [[ -n "$prev_date" ]] && echo ""
            printf '%s%s\n' "$indent" "$date"
            prev_date="$date"
        fi
        printf '%s  %s  %s\n' "$indent" "$hash" "$msg"
    done <<< "$1"
}

# _print_commits_markdown <rows> : commit table; hashes link to the repository
# when it has a web URL, and pipes are escaped so they stay inside their cell.
# When a subject references a pull or merge request ("(#N)", "(!N)"), a PR
# column gives it, linked when the repository has links for that kind.
_print_commits_markdown() {
    local hash msg date ref pr pr_ref pr_url with_pr=false
    local re='\(([#!])([0-9]+)\)'
    [[ "$(cut -f2 <<< "$1")" =~ $re ]] && with_pr=true
    if [[ "$with_pr" == true ]]; then
        echo "| Date | Hash | PR | Message |"
        echo "|------|------|----|---------|"
    else
        echo "| Date | Hash | Message |"
        echo "|------|------|---------|"
    fi
    while IFS=$'\t' read -r hash msg date; do
        ref="$hash"
        [[ -n "$REPO_COMMIT_URL" ]] && ref="[${hash}](${REPO_COMMIT_URL}${hash})"
        if [[ "$with_pr" == true ]]; then
            pr=""
            IFS=$'\t' read -r pr_ref pr_url <<< "$(_pr_ref "$msg")"
            if [[ -n "$pr_ref" && -n "$pr_url" ]]; then pr="[${pr_ref}](${pr_url})"; else pr="$pr_ref"; fi
            printf '| %s | %s | %s | %s |\n' "$date" "$ref" "$pr" "${msg//|/\\|}"
        else
            printf '| %s | %s | %s |\n' "$date" "$ref" "${msg//|/\\|}"
        fi
    done <<< "$1"
}

# --- Single-user recap ---

# _stats_text <stats> / _stats_markdown <stats> : the lines of a Stats section
_stats_text() {
    local total first_date last_date busiest_day busiest_count active_days avg_per_day busiest_weekday longest_streak
    IFS='|' read -r total first_date last_date busiest_day busiest_count active_days avg_per_day busiest_weekday longest_streak <<< "$1"
    echo "  Total commits:   ${total}"
    echo "  Active days:     ${active_days:-0}"
    echo "  Avg per day:     ${avg_per_day:-0.0}"
    echo "  Longest streak:  ${longest_streak:-0} day(s)"
    echo "  First commit:    ${first_date}"
    echo "  Last commit:     ${last_date}"
    echo "  Busiest day:     ${busiest_day} (${busiest_count} commits)"
    echo "  Busiest weekday: ${busiest_weekday:-N/A}"
}

_stats_markdown() {
    local total first_date last_date busiest_day busiest_count active_days avg_per_day busiest_weekday longest_streak
    IFS='|' read -r total first_date last_date busiest_day busiest_count active_days avg_per_day busiest_weekday longest_streak <<< "$1"
    echo "| Total commits | ${total} |"
    echo "| Active days | ${active_days:-0} |"
    echo "| Avg per day | ${avg_per_day:-0.0} |"
    echo "| Longest streak | ${longest_streak:-0} day(s) |"
    echo "| First commit | ${first_date} |"
    echo "| Last commit | ${last_date} |"
    echo "| Busiest day | ${busiest_day} (${busiest_count} commits) |"
    echo "| Busiest weekday | ${busiest_weekday:-N/A} |"
}

format_text() {
    local commits="$1" stats="$2"

    echo "=== ${RECAP_TITLE} - ${REPO_NAME} - ${PERIOD_LABEL} ==="
    echo ""
    echo "--- Stats ---"
    echo ""
    _stats_text "$stats"
    echo ""

    local bullets
    bullets=$(_subjects "$commits")
    if _wants bullets && [[ -n "$bullets" ]]; then
        echo "--- Changes ---"
        echo ""
        _print_bullets "$bullets" "  • "
        echo ""
    fi

    if _wants commits; then
        echo "--- Commits ---"
        echo ""
        _print_commits_text "$commits" "  "
        echo ""
    fi
}

format_markdown() {
    local commits="$1" stats="$2"

    echo "# ${RECAP_TITLE} - ${REPO_NAME} - ${PERIOD_LABEL}"
    echo ""
    echo "## Stats"
    echo ""
    echo "| Metric | Value |"
    echo "|--------|-------|"
    _stats_markdown "$stats"
    echo ""

    local bullets
    bullets=$(_subjects "$commits")
    if _wants bullets && [[ -n "$bullets" ]]; then
        echo "## Changes"
        echo ""
        _print_bullets "$bullets" "- "
        echo ""
    fi

    if _wants commits; then
        echo "## Commits"
        echo ""
        _print_commits_markdown "$commits"
        echo ""
    fi
}

format_json() {
    local commits="$1" stats="$2"

    # shellcheck disable=SC2016  # the $names below are jq variables
    printf '%s\n' "$commits" | jq -R -s \
        --slurpfile d "$DETAILS_FILE" \
        --arg mode "$ARG_MODE" \
        --arg web_url "$REPO_WEB_URL" \
        --arg commit_url "$REPO_COMMIT_URL" \
        --arg pr_url "$REPO_PR_URL" \
        --arg mr_url "$REPO_MR_URL" \
        --arg issue_url "$REPO_ISSUE_URL" \
        --arg repo "$REPO_FULL" \
        --arg repo_name "$REPO_NAME" \
        --arg period "$PERIOD_LABEL" \
        --arg since "$SINCE" \
        --arg until "$UNTIL" \
        --arg user "$(_shown_user)" \
        --argjson stats "$(_stats_json "$stats")" \
        "$_JQ_RECAP"'
        rows as $rows | details as $m
        | {
            repo: $repo,
            repo_name: $repo_name,
            period: $period,
            since: $since,
            until: $until,
            user: $user,
            stats: ($stats | stats_object)
        }
        | with_url
        | with_change_stats($rows; $m; "stats")
        | with_content($rows; $m)' \
        || die "Could not build the JSON output"
}

# format_recap <rows> : single-user recap in the selected format
format_recap() {
    local commits="$1" stats
    stats=$(compute_stats "$commits")
    case "$ARG_FORMAT" in
        markdown) format_markdown "$commits" "$stats" ;;
        json)     format_json "$commits" "$stats" ;;
        *)        format_text "$commits" "$stats" ;;
    esac
}

# --- Team recap ---
# Team rows carry the author in a fourth column.

# _author_ranking <team rows> <total> → "count<TAB>percent<TAB>author" lines,
# most commits first
_author_ranking() {
    printf '%s\n' "$1" | cut -f4 | sort | uniq -c | sort -rn | awk -v total="$2" '{
        match($0, /^ *[0-9]+ /)
        count = substr($0, 1, RLENGTH) + 0
        printf "%d\t%.0f\t%s\n", count, (count / total) * 100, substr($0, RLENGTH + 1)
    }'
}

# _author_commits <team rows> <author> → that author's rows, without the author
# column. The name goes through the environment (awk -v would interpret its
# backslashes) and is compared as a string ("0123" is not "123").
_author_commits() {
    printf '%s\n' "$1" | AUTHOR="$2" awk -F'\t' -v OFS='\t' \
        '($4 "") == (ENVIRON["AUTHOR"] "") { print $1, $2, $3 }'
}

# _team_branch_label <label for all branches>
_team_branch_label() {
    if [[ "$ARG_ALL_BRANCHES" == true ]]; then
        printf '%s' "$1"
    else
        printf '%s' "$BRANCH"
    fi
}

output_team_text() {
    local all_commits="$1"

    local total first_date last_date busiest_day busiest_count active_days avg_per_day busiest_weekday longest_streak
    IFS='|' read -r total first_date last_date busiest_day busiest_count active_days avg_per_day busiest_weekday longest_streak \
        <<< "$(compute_stats "$all_commits")"
    local ranking
    ranking=$(_author_ranking "$all_commits" "$total")

    echo "=== Team Recap - ${REPO_NAME} - ${PERIOD_LABEL} ==="
    echo ""
    echo "--- Overview ---"
    echo ""
    echo "  Contributors:    $(printf '%s\n' "$ranking" | wc -l | tr -d ' ')"
    echo "  Total commits:   ${total}"
    echo "  Branch:          $(_team_branch_label "all branches")"
    echo "  Active days:     ${active_days:-0}"
    echo "  Avg per day:     ${avg_per_day:-0.0}"
    echo "  Longest streak:  ${longest_streak:-0} day(s)"
    echo "  Period:          ${first_date} → ${last_date}"
    echo "  Busiest day:     ${busiest_day} (${busiest_count} commits)"
    echo "  Busiest weekday: ${busiest_weekday:-N/A}"
    echo ""

    echo "--- Contributors ---"
    echo ""
    _team_ranking_text "$ranking"
    echo ""
    _team_authors_text "$all_commits" "$ranking"
}

# _team_ranking_text <ranking> [name width] : numbered contributor list
_team_ranking_text() {
    local rank=0 count pct author width="${2:-20}"
    while IFS=$'\t' read -r count pct author; do
        rank=$((rank + 1))
        printf '  %d. %-*s %3d commits (%s%%)\n' "$rank" "$width" "$author" "$count" "$pct"
    done <<< "$1"
}

# _name_width <minimum> : stdin = names, one per line → the longest length, at least <minimum>
_name_width() {
    awk -v w="$1" 'length($0) > w { w = length($0) } END { print w }'
}

# _team_authors_text <team rows> <ranking> : one block per contributor
_team_authors_text() {
    local all_commits="$1" ranking="$2" count pct author
    local ac ac_bullets
    local a_total a_busiest_day a_busiest_count a_active_days a_avg a_weekday a_streak
    while IFS=$'\t' read -r count pct author; do
        [[ -z "$author" ]] && continue
        ac=$(_author_commits "$all_commits" "$author")
        IFS='|' read -r a_total _ _ a_busiest_day a_busiest_count a_active_days a_avg a_weekday a_streak \
            <<< "$(compute_stats "$ac")"

        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        printf '▶ %s (%d commits)\n' "$author" "$count"
        echo ""
        echo "  Stats:"
        echo "    Commits:        ${a_total}"
        echo "    Active days:    ${a_active_days:-0}"
        echo "    Avg per day:    ${a_avg:-0.0}"
        echo "    Streak:         ${a_streak:-0} day(s)"
        echo "    Busiest day:    ${a_busiest_day} (${a_busiest_count})"
        echo "    Busiest weekday: ${a_weekday:-N/A}"
        echo ""

        ac_bullets=$(_subjects "$ac")
        if _wants bullets && [[ -n "$ac_bullets" ]]; then
            echo "  Changes:"
            _print_bullets "$ac_bullets" "    • "
            echo ""
        fi

        if _wants commits; then
            echo "  Commits:"
            _print_commits_text "$ac" "    "
            echo ""
        fi
    done <<< "$ranking"
}

output_team_markdown() {
    local all_commits="$1"

    local total first_date last_date busiest_day busiest_count active_days avg_per_day busiest_weekday longest_streak
    IFS='|' read -r total first_date last_date busiest_day busiest_count active_days avg_per_day busiest_weekday longest_streak \
        <<< "$(compute_stats "$all_commits")"
    local ranking
    ranking=$(_author_ranking "$all_commits" "$total")

    echo "# Team Recap - ${REPO_NAME} - ${PERIOD_LABEL}"
    echo ""
    echo "## Overview"
    echo ""
    echo "| Metric | Value |"
    echo "|--------|-------|"
    echo "| Contributors | $(printf '%s\n' "$ranking" | wc -l | tr -d ' ') |"
    echo "| Total commits | ${total} |"
    local branch_cell
    branch_cell=$(_team_branch_label "all branches")
    echo "| Branch | ${branch_cell//|/\\|} |"
    echo "| Active days | ${active_days:-0} |"
    echo "| Avg per day | ${avg_per_day:-0.0} |"
    echo "| Longest streak | ${longest_streak:-0} day(s) |"
    echo "| Period | ${first_date} → ${last_date} |"
    echo "| Busiest day | ${busiest_day} (${busiest_count} commits) |"
    echo "| Busiest weekday | ${busiest_weekday:-N/A} |"
    echo ""

    echo "## Contributors"
    echo ""
    _team_ranking_markdown "$ranking"
    echo ""
    _team_authors_markdown "$all_commits" "$ranking" "##"
}

# _team_ranking_markdown <ranking> : contributor table
_team_ranking_markdown() {
    local rank=0 count pct author
    echo "| # | Contributor | Commits | % |"
    echo "|---|-------------|---------|---|"
    while IFS=$'\t' read -r count pct author; do
        rank=$((rank + 1))
        echo "| ${rank} | ${author//|/\\|} | ${count} | ${pct}% |"
    done <<< "$1"
}

# _team_authors_markdown <team rows> <ranking> <heading> : one section per
# contributor, headed at level <heading> ("##"), subsections one level below
_team_authors_markdown() {
    local all_commits="$1" ranking="$2" h="$3" count pct author
    local ac ac_bullets
    local a_total a_busiest_day a_busiest_count a_active_days a_avg a_streak
    while IFS=$'\t' read -r count pct author; do
        [[ -z "$author" ]] && continue
        ac=$(_author_commits "$all_commits" "$author")
        IFS='|' read -r a_total _ _ a_busiest_day a_busiest_count a_active_days a_avg _ a_streak \
            <<< "$(compute_stats "$ac")"

        echo "${h} ${author} (${count} commits)"
        echo ""
        echo "| Metric | Value |"
        echo "|--------|-------|"
        echo "| Commits | ${a_total} |"
        echo "| Active days | ${a_active_days:-0} |"
        echo "| Avg per day | ${a_avg:-0.0} |"
        echo "| Streak | ${a_streak:-0} day(s) |"
        echo "| Busiest day | ${a_busiest_day} (${a_busiest_count}) |"
        echo ""

        ac_bullets=$(_subjects "$ac")
        if _wants bullets && [[ -n "$ac_bullets" ]]; then
            echo "#${h} Changes"
            echo ""
            _print_bullets "$ac_bullets" "- "
            echo ""
        fi

        if _wants commits; then
            echo "#${h} Commits"
            echo ""
            _print_commits_markdown "$ac"
            echo ""
        fi
    done <<< "$ranking"
}

output_team_json() {
    local all_commits="$1"

    local global_stats
    global_stats=$(compute_stats "$all_commits")

    # Authors by commit count, and their stats in the same order
    local authors author
    authors=$(_author_ranking "$all_commits" "${global_stats%%|*}" | cut -f3-)
    printf '%s\n' "$authors" | jq -R 'select(length > 0)' > "$WORK_DIR/authors.json" \
        || die "Could not build the JSON output"
    while IFS= read -r author; do
        [[ -z "$author" ]] && continue
        _stats_json "$(compute_stats "$(_author_commits "$all_commits" "$author")")"
    done <<< "$authors" > "$WORK_DIR/author_stats.json"

    # shellcheck disable=SC2016  # the $names below are jq variables
    printf '%s\n' "$all_commits" | jq -R -s \
        --slurpfile d "$DETAILS_FILE" \
        --slurpfile authors "$WORK_DIR/authors.json" \
        --slurpfile author_stats "$WORK_DIR/author_stats.json" \
        --arg mode "$ARG_MODE" \
        --arg web_url "$REPO_WEB_URL" \
        --arg commit_url "$REPO_COMMIT_URL" \
        --arg pr_url "$REPO_PR_URL" \
        --arg mr_url "$REPO_MR_URL" \
        --arg issue_url "$REPO_ISSUE_URL" \
        --arg repo "$REPO_FULL" \
        --arg repo_name "$REPO_NAME" \
        --arg period "$PERIOD_LABEL" \
        --arg since "$SINCE" \
        --arg until "$UNTIL" \
        --arg branch "$(_team_branch_label "all")" \
        --argjson stats "$(_stats_json "$global_stats")" \
        "$_JQ_RECAP"'
        rows as $rows | details as $m
        | (reduce $rows[] as $r ({}; .[$r[3]] += [$r[0:3]])) as $by_author
        | {
            repo: $repo,
            repo_name: $repo_name,
            period: $period,
            since: $since,
            until: $until,
            branch: $branch,
            team: true,
            global_stats: ($stats | stats_object | to_entries
                | .[0:1] + [{key: "contributors", value: ($authors | length)}] + .[1:]
                | from_entries),
            contributors: [
                range(0; $authors | length) as $i
                | ($by_author[$authors[$i]] // []) as $own
                | {user: $authors[$i], stats: ($author_stats[$i] | stats_object)}
                | with_change_stats($own; $m; "stats")
                | with_content($own; $m)
            ]
        }
        | with_url
        | with_change_stats($rows; $m; "global_stats")' \
        || die "Could not build the JSON output"
}

# format_team_recap <team rows> : team recap in the selected format
format_team_recap() {
    case "$ARG_FORMAT" in
        markdown) output_team_markdown "$1" ;;
        json)     output_team_json "$1" ;;
        *)        output_team_text "$1" ;;
    esac
}

# --- Empty recap ---

# format_empty_recap : what is printed when the period has no commits
format_empty_recap() {
    local title="$RECAP_TITLE" user for_user for_user_md
    user=$(_shown_user)
    for_user=" for ${user}" for_user_md=" for **${user}**"
    if [[ "$ARG_TEAM" == true ]]; then
        title="Team Recap" for_user="" for_user_md=""
    fi

    case "$ARG_FORMAT" in
        markdown)
            printf '# %s - %s - %s\n\nNo commits found%s during this period.\n\n' \
                "$title" "$REPO_NAME" "$PERIOD_LABEL" "$for_user_md"
            ;;
        json)
            # shellcheck disable=SC2016  # the $names below are jq variables
            jq -n \
                --arg repo "$REPO_FULL" \
                --arg repo_name "$REPO_NAME" \
                --arg period "$PERIOD_LABEL" \
                --arg since "$SINCE" \
                --arg until "$UNTIL" \
                --arg user "$(_shown_user)" \
                --arg team "$ARG_TEAM" \
                --arg web_url "$REPO_WEB_URL" \
                '{repo: $repo, repo_name: $repo_name}
                 + (if $web_url != "" then {url: $web_url} else {} end)
                 + {period: $period, since: $since, until: $until}
                 + if $team == "true" then {team: true, contributors: []} else {user: $user, commits: []} end'
            ;;
        *)
            printf '=== %s - %s - %s ===\n\nNo commits found%s during this period.\n\n' \
                "$title" "$REPO_NAME" "$PERIOD_LABEL" "$for_user"
            ;;
    esac
}

# ==============================================================================
# Multi-repository recap
# ==============================================================================
# Each repository is resolved, fetched and rendered in a subshell of its own, so
# that nothing resolved for one (user, provider, host, branch, links, token and
# scratch files) carries over to the next. Next to its scratch files, the
# subshell leaves in its directory:
#   single      its single-repository recap, as `git-recap <repo>` prints it
#   rows        its commit rows
#   change      "added TAB deleted TAB files" when line counts are known (local)
#   meta        name, provider, web URL, user and commit count, \x1f-separated
#   head, body  its section of a text or markdown recap
#   duplicate   present when the repository was already in the recap
# The parent only reads these files: it never resolves a repository itself.

MULTI_DIRS=()  # Result directories of the repositories in the recap, in order

# _change_stats <rows> → "added TAB deleted TAB files", or nothing without file data
_change_stats() {
    [[ -n "$DETAILS_FILE" && -n "$1" ]] || return 0
    # shellcheck disable=SC2016  # the $names below are jq variables
    printf '%s\n' "$1" | jq -R -s -r --slurpfile d "$DETAILS_FILE" --arg mode "$ARG_MODE" "$_JQ_RECAP"'
        rows | change_stats(details) // empty
        | "\(.lines_added)\t\(.lines_deleted)\t\(.files_changed)"' \
        || die "Could not read the line counts of $REPO_FULL"
}

# _no_commits_line <user prefix> <user suffix> : the empty-recap sentence
_no_commits_line() {
    if [[ "$ARG_TEAM" == true || -z "$3" ]]; then
        echo "No commits found during this period."
    else
        printf 'No commits found for %s%s%s during this period.\n' "$1" "$3" "$2"
    fi
}

# _mini_stats <rows> <change> <user prefix> <user suffix> : one-line stats of
# a repository section
_mini_stats() {
    local rows="$1" total first_date last_date active_days line added deleted files
    if [[ -z "$rows" ]]; then
        _no_commits_line "$3" "$4" "$(_shown_user)"
        return 0
    fi
    IFS='|' read -r total first_date last_date _ _ active_days _ _ _ <<< "$(compute_stats "$rows")"
    line="${total} commits"
    if [[ "$ARG_TEAM" == true ]]; then
        line+=", $(printf '%s\n' "$rows" | cut -f4 | sort -u | wc -l | tr -d ' ') contributors"
    fi
    line+=", ${active_days} active days, ${first_date} → ${last_date}"
    if [[ -n "$2" ]]; then
        IFS=$'\t' read -r added deleted files <<< "$2"
        line+=", +${added}/-${deleted} lines in ${files} files"
    fi
    printf '%s\n' "$line"
}

# _section_markdown <dir> / _section_text <dir> : the repository's section,
# with the single-repository headings one level down
_section_markdown() {
    local dir="$1" rows="$REPO_COMMITS" title="$REPO_FULL" bullets ranking
    [[ -n "$REPO_WEB_URL" ]] && title="[${REPO_FULL}](${REPO_WEB_URL})"
    printf '## %s\n\n' "$title" > "$dir/head"
    {
        _mini_stats "$rows" "$(cat "$dir/change")" "**" "**"
        echo ""
        if [[ -n "$rows" && "$ARG_MODE" != "summary" ]]; then
            if [[ "$ARG_TEAM" == true ]]; then
                ranking=$(_author_ranking "$rows" "$(printf '%s\n' "$rows" | wc -l | tr -d ' ')")
                echo "### Contributors"
                echo ""
                _team_ranking_markdown "$ranking"
                echo ""
                _team_authors_markdown "$rows" "$ranking" "###"
            else
                bullets=$(_subjects "$rows")
                if _wants bullets && [[ -n "$bullets" ]]; then
                    echo "### Changes"
                    echo ""
                    _print_bullets "$bullets" "- "
                    echo ""
                fi
                if _wants commits; then
                    echo "### Commits"
                    echo ""
                    _print_commits_markdown "$rows"
                    echo ""
                fi
            fi
        fi
    } > "$dir/body"
}

_section_text() {
    local dir="$1" rows="$REPO_COMMITS" bullets ranking
    {
        printf -- '--- %s ---\n\n' "$REPO_FULL"
        if [[ -n "$REPO_WEB_URL" ]]; then printf '  %s\n' "$REPO_WEB_URL"; fi
    } > "$dir/head"
    {
        printf '  %s\n\n' "$(_mini_stats "$rows" "$(cat "$dir/change")" "" "")"
        if [[ -n "$rows" && "$ARG_MODE" != "summary" ]]; then
            if [[ "$ARG_TEAM" == true ]]; then
                ranking=$(_author_ranking "$rows" "$(printf '%s\n' "$rows" | wc -l | tr -d ' ')")
                echo "  Contributors:"
                echo ""
                _team_ranking_text "$ranking"
                echo ""
                _team_authors_text "$rows" "$ranking"
            else
                bullets=$(_subjects "$rows")
                if _wants bullets && [[ -n "$bullets" ]]; then
                    echo "  Changes:"
                    _print_bullets "$bullets" "    • "
                    echo ""
                fi
                if _wants commits; then
                    echo "  Commits:"
                    _print_commits_text "$rows" "    "
                    echo ""
                fi
            fi
        fi
    } > "$dir/body"
}

# _multi_repo <repo> <dir> : recaps one repository into <dir> (in a subshell)
_multi_repo() {
    local dir="$2" provider count=0
    # The repository's scratch files share its result directory
    ARG_REPO="$1" WORK_DIR="$2"
    : > "$WORK_DIR/identities"
    recap_repo
    if [[ "$REPO_DUPLICATE" == true ]]; then
        : > "$dir/duplicate"
        return 0
    fi
    printf '%s' "$REPO_OUTPUT" > "$dir/single"
    : > "$dir/rows"
    if [[ -n "$REPO_COMMITS" ]]; then
        printf '%s\n' "$REPO_COMMITS" > "$dir/rows"
        count=$(printf '%s\n' "$REPO_COMMITS" | wc -l | tr -d ' ')
    fi
    _change_stats "$REPO_COMMITS" > "$dir/change"
    provider="$REPO_PROVIDER"
    [[ "$REPO_MODE" == "local" ]] && provider="local"
    printf '%s\037%s\037%s\037%s\037%s\n' "$REPO_FULL" "$provider" "$REPO_WEB_URL" "$(_shown_user)" "$count" > "$dir/meta"
    case "$ARG_FORMAT" in
        markdown) _section_markdown "$dir" ;;
        text)     _section_text "$dir" ;;
    esac
}

# _multi_meta <field> → that field of every repository's meta, one per line
# (1 name, 2 provider, 3 web URL, 4 user, 5 commit count)
_multi_meta() {
    local dir
    for dir in "${MULTI_DIRS[@]}"; do
        awk -F'\037' -v f="$1" '{ print $f }' "$dir/meta"
    done
}

# _multi_user → the user every repository was recapped for, or nothing when
# they differ (and in team mode)
_multi_user() {
    [[ "$ARG_TEAM" == false ]] || return 0
    local users
    users=$(_multi_meta 4 | sort -u)
    [[ "$users" == *$'\n'* ]] || printf '%s\n' "$users"
}

# _multi_change → summed "added TAB deleted TAB files" of the repositories that
# have line counts, or nothing
_multi_change() {
    local dir
    for dir in "${MULTI_DIRS[@]}"; do cat "$dir/change"; done \
        | awk -F'\t' 'NF == 3 { a += $1; d += $2; f += $3; n++ }
            END { if (n) printf "%d\t%d\t%d\n", a, d, f }'
}

# _multi_table <total> → "count TAB percent TAB provider TAB name TAB web URL"
# per repository, in argument order
_multi_table() {
    local dir
    for dir in "${MULTI_DIRS[@]}"; do cat "$dir/meta"; done \
        | awk -F'\037' -v total="$1" '{
            printf "%d\t%.0f\t%s\t%s\t%s\n", $5, (total > 0 ? $5 / total * 100 : 0), $2, $1, $3
        }'
}

# _multi_sections <user line format> : every section, with the user under its
# heading when the repositories were not all recapped for the same user
_multi_sections() {
    local dir user=""
    [[ "$ARG_TEAM" == true ]] || user=$(_multi_user)
    for dir in "${MULTI_DIRS[@]}"; do
        cat "$dir/head"
        if [[ "$ARG_TEAM" == false && -z "$user" ]]; then
            # shellcheck disable=SC2059  # the format is one of ours
            printf "$1" "$(awk -F'\037' '{ print $4 }' "$dir/meta")"
        fi
        cat "$dir/body"
    done
}

format_multi_text() {
    local all="$1" stats="$2" total="${2%%|*}" n="${#MULTI_DIRS[@]}" title="$RECAP_TITLE" user change
    [[ "$ARG_TEAM" == true ]] && title="Team Recap"
    user=$(_multi_user)
    change=$(_multi_change)

    echo "=== ${title} - ${n} repos - ${PERIOD_LABEL} ==="
    echo ""
    if [[ -z "$all" ]]; then
        _no_commits_line "" "" "$user"
        echo ""
    else
        echo "--- Stats ---"
        echo ""
        echo "  Repositories:    ${n}"
        if [[ "$ARG_TEAM" == true ]]; then
            echo "  Contributors:    $(printf '%s\n' "$all" | cut -f4 | sort -u | wc -l | tr -d ' ')"
        fi
        _stats_text "$stats"
        if [[ -n "$change" ]]; then
            local added deleted files
            IFS=$'\t' read -r added deleted files <<< "$change"
            echo "  Lines added:     +${added}"
            echo "  Lines deleted:   -${deleted}"
            echo "  Files changed:   ${files}"
        fi
        echo ""
    fi

    local rank=0 count pct provider name web table width
    table=$(_multi_table "${total:-0}")
    width=$(printf '%s\n' "$table" | cut -f4 | _name_width 30)
    echo "--- Repositories ---"
    echo ""
    while IFS=$'\t' read -r count pct provider name web; do
        rank=$((rank + 1))
        printf '  %d. %-*s %-7s %4d commits (%s%%)\n' "$rank" "$width" "$name" "$provider" "$count" "$pct"
    done <<< "$table"
    echo ""
    [[ -n "$all" ]] || return 0

    if [[ "$ARG_TEAM" == true ]]; then
        local ranking
        ranking=$(_author_ranking "$all" "$total")
        echo "--- Contributors ---"
        echo ""
        _team_ranking_text "$ranking" "$(printf '%s\n' "$ranking" | cut -f3- | _name_width 20)"
        echo ""
    fi
    _multi_sections '  User: %s\n'
}

format_multi_markdown() {
    local all="$1" stats="$2" total="${2%%|*}" n="${#MULTI_DIRS[@]}" title="$RECAP_TITLE" user change
    [[ "$ARG_TEAM" == true ]] && title="Team Recap"
    user=$(_multi_user)
    change=$(_multi_change)

    echo "# ${title} - ${n} repos - ${PERIOD_LABEL}"
    echo ""
    if [[ -z "$all" ]]; then
        _no_commits_line "**" "**" "$user"
        echo ""
    else
        echo "## Stats"
        echo ""
        echo "| Metric | Value |"
        echo "|--------|-------|"
        echo "| Repositories | ${n} |"
        if [[ "$ARG_TEAM" == true ]]; then
            echo "| Contributors | $(printf '%s\n' "$all" | cut -f4 | sort -u | wc -l | tr -d ' ') |"
        fi
        _stats_markdown "$stats"
        if [[ -n "$change" ]]; then
            local added deleted files
            IFS=$'\t' read -r added deleted files <<< "$change"
            echo "| Lines added | +${added} |"
            echo "| Lines deleted | -${deleted} |"
            echo "| Files changed | ${files} |"
        fi
        echo ""
    fi

    local rank=0 count pct provider name web
    echo "## Repositories"
    echo ""
    echo "| # | Repository | Provider | Commits | % |"
    echo "|---|------------|----------|---------|---|"
    while IFS=$'\t' read -r count pct provider name web; do
        rank=$((rank + 1))
        name="${name//|/\\|}"
        [[ -n "$web" ]] && name="[${name}](${web})"
        echo "| ${rank} | ${name} | ${provider} | ${count} | ${pct}% |"
    done <<< "$(_multi_table "${total:-0}")"
    echo ""
    [[ -n "$all" ]] || return 0

    if [[ "$ARG_TEAM" == true ]]; then
        echo "## Contributors"
        echo ""
        _team_ranking_markdown "$(_author_ranking "$all" "$total")"
        echo ""
    fi
    _multi_sections 'User: **%s**\n\n'
}

# format_multi_json : one document whose repos[] are the single-repository
# documents, as `git-recap -f json <repo>` prints them
format_multi_json() {
    local all="$1" stats="$2" dir change added deleted files change_json=null author
    for dir in "${MULTI_DIRS[@]}"; do cat "$dir/single"; echo; done > "$WORK_DIR/repos.json"
    change=$(_multi_change)
    if [[ -n "$change" ]]; then
        IFS=$'\t' read -r added deleted files <<< "$change"
        change_json="{\"lines_added\":${added},\"lines_deleted\":${deleted},\"files_changed\":${files}}"
    fi

    # Team: contributors across repositories, by commit count
    : > "$WORK_DIR/authors.json"
    : > "$WORK_DIR/author_stats.json"
    if [[ "$ARG_TEAM" == true && -n "$all" ]]; then
        local authors
        authors=$(_author_ranking "$all" "${stats%%|*}" | cut -f3-)
        printf '%s\n' "$authors" | jq -R 'select(length > 0)' > "$WORK_DIR/authors.json" \
            || die "Could not build the JSON output"
        while IFS= read -r author; do
            [[ -z "$author" ]] && continue
            _stats_json "$(compute_stats "$(_author_commits "$all" "$author")")"
        done <<< "$authors" > "$WORK_DIR/author_stats.json"
    fi

    # shellcheck disable=SC2016  # the $names below are jq variables
    jq -n \
        --slurpfile repos "$WORK_DIR/repos.json" \
        --slurpfile authors "$WORK_DIR/authors.json" \
        --slurpfile author_stats "$WORK_DIR/author_stats.json" \
        --argjson aliases "$(_identity_aliases)" \
        --argjson d '[]' \
        --arg mode "$ARG_MODE" \
        --arg web_url "" --arg commit_url "" --arg pr_url "" --arg mr_url "" --arg issue_url "" \
        --arg period "$PERIOD_LABEL" \
        --arg since "$SINCE" \
        --arg until "$UNTIL" \
        --arg user "$(_multi_user)" \
        --arg team "$ARG_TEAM" \
        --argjson change "$change_json" \
        --argjson stats "$(_stats_json "$stats")" \
        "$_JQ_RECAP"'
        {repos_count: ($repos | length), period: $period, since: $since, until: $until}
        + (if $user != "" then {user: $user} else {} end)
        + (if $team == "true" then {team: true} else {} end)
        + {stats: ($stats | stats_object
            | if $team == "true" then to_entries
                | .[0:1] + [{key: "contributors", value: ($authors | length)}] + .[1:]
                | from_entries else . end
            | if $change then . + $change else . end)}
        + (if $team == "true" then {contributors: [
            range(0; $authors | length) as $i
            | {user: $authors[$i], aliases: ($aliases[$authors[$i]] // []),
               stats: ($author_stats[$i] | stats_object)}
          ]} else {} end)
        + {repos: $repos}' \
        || die "Could not build the JSON output"
}

# _identity_map <team rows> → "key TAB display name" for every author key of
# the rows. One person shows up under several keys across providers (a GitHub
# login, a GitLab or local commit name): keys are merged (union-find) when they
# share an email or a commit name, or when they are equal once lowercased and
# without ASCII spaces and punctuation. Accents count: "Léa" is not "Lía". A
# GitHub noreply email only stands for its login. A merged person is named
# after their GitHub login if any, else their most used key.
_identity_map() {
    local dir ids="$WORK_DIR/identities.all"
    for dir in "${MULTI_DIRS[@]}"; do cat "$dir/identities"; done > "$ids"
    # Lowercased keys and names, line by line next to the identities
    cut -f1 "$ids" | _lowercase > "$ids.keys"
    cut -f2 "$ids" | _lowercase > "$ids.names"
    {
        printf '%s\n' "$1"
        echo "--identities--"
        cat "$ids"
    } | IDS="$ids" awk -F'\t' -v no_author="$NO_AUTHOR" '
        function find(x) { while (parent[x] != x) x = parent[x]; return x }
        function union(a, b) { a = find(a); b = find(b); if (a != b) parent[b] = a }
        function norm(s) { gsub(/[ -\/:-@\[-`{-~]/, "", s); return s }
        function link(kind, value, key) {
            if (value == "") return
            if ((kind SUBSEP value) in owner) union(owner[kind SUBSEP value], key)
            else owner[kind SUBSEP value] = key
        }
        $0 == "--identities--" { ids = 1; next }
        !ids { if ($0 != "") { count[$4]++; parent[$4] = $4 } next }
        {
            lower_key = lower_name = ""
            getline lower_key < (ENVIRON["IDS"] ".keys")
            getline lower_name < (ENVIRON["IDS"] ".names")
        }
        !($1 in count) { next }
        {
            key = $1
            if ($4 == "1") login[key] = 1
            if ($2 != no_author) { link("name", $2, key); link("norm", norm(lower_name), key) }
            if (key != no_author) link("norm", norm(lower_key), key)
            email = tolower($3)
            if (email ~ /@users\.noreply\.github\.com$/) {
                sub(/@.*/, "", email); sub(/^[0-9]+\+/, "", email)
                link("norm", norm(email), key)
            } else link("email", email, key)
        }
        END {
            for (k in parent) {
                r = find(k); l = (k in login) ? 1 : 0; c = count[k]
                if (!(r in best) || l > best_l[r] || (l == best_l[r] && (c > best_c[r] \
                    || (c == best_c[r] && (k "") < (best[r] ""))))) {
                    best[r] = k; best_l[r] = l; best_c[r] = c
                }
            }
            for (k in parent) print k "\t" best[find(k)]
        }' | sort
}

# _identity_aliases → JSON object: display name → the other keys merged into it
_identity_aliases() {
    if [[ -s "$WORK_DIR/identity.map" ]]; then
        jq -R -s 'split("\n") | map(select(length > 0) | split("\t") | select(.[0] != .[1]))
            | group_by(.[1]) | map({key: .[0][1], value: (map(.[0]) | sort)}) | from_entries' \
            "$WORK_DIR/identity.map" || die "Could not build the JSON output"
    else
        echo '{}'
    fi
}

# recap_multi : recap of every <repo> argument: global stats, then one
# section per repository. Any failing repository stops the whole run.
recap_multi() {
    MULTI_SEEN="$WORK_DIR/seen"
    : > "$MULTI_SEEN"

    local i=0 rc arg dir
    for arg in "${ARG_REPOS[@]}"; do
        i=$((i + 1))
        dir=$(mktemp -d "$WORK_DIR/repo-$i.XXXXXX")
        info "[$i/$ARG_REPO_COUNT] $arg"
        # set -e is turned back on inside: "( ... ) || die" would disable it there
        set +e
        ( set -e; _multi_repo "$arg" "$dir" )
        rc=$?
        set -e
        [[ $rc -eq 0 ]] || die "Could not recap $arg (repository $i of $ARG_REPO_COUNT): no recap was produced"
        [[ -f "$dir/duplicate" ]] || MULTI_DIRS+=("$dir")
    done

    # Arguments that all name the same repository: its own recap
    local output
    if [[ ${#MULTI_DIRS[@]} -eq 1 ]]; then
        output=$(cat "${MULTI_DIRS[0]}/single"; printf x)
        _write_output "${output%x}"
        return 0
    fi

    local all="" stats=""
    all=$(for dir in "${MULTI_DIRS[@]}"; do cat "$dir/rows"; done)
    stats=$(compute_stats "$all")
    # Team: one name per person across repositories (the sections keep their own)
    : > "$WORK_DIR/identity.map"
    if [[ "$ARG_TEAM" == true && -n "$all" ]]; then
        _identity_map "$all" > "$WORK_DIR/identity.map"
        all=$(printf '%s\n' "$all" | awk -F'\t' -v OFS='\t' \
            'NR == FNR { name[$1] = $2; next } ($4 in name) { $4 = name[$4] } { print }' "$WORK_DIR/identity.map" -)
    fi
    case "$ARG_FORMAT" in
        markdown) output=$(format_multi_markdown "$all" "$stats") || exit 1 ;;
        json)     output=$(format_multi_json "$all" "$stats") || exit 1 ;;
        *)        output=$(format_multi_text "$all" "$stats") || exit 1 ;;
    esac
    _write_output "$output"
}

# ==============================================================================
# Main
# ==============================================================================

main() {
    parse_args "$@"

    # Load config
    config_load

    # Handle --init
    if [[ "$ARG_INIT" == true ]]; then
        config_init
        exit 0
    fi

    # Resolve format from config if not set via CLI (before validation, so a
    # bad config value is rejected like a bad -f)
    if [[ -z "$ARG_FORMAT" && -n "${GIT_RECAP_FORMAT:-}" ]]; then
        ARG_FORMAT="$GIT_RECAP_FORMAT"
    fi

    validate_args
    warn_ignored_args
    ARG_MODE="${ARG_MODE:-$DEFAULT_MODE}"
    ARG_FORMAT="${ARG_FORMAT:-$DEFAULT_FORMAT}"

    # Compute period (first: a bad period must fail before any network call)
    compute_period

    WORK_DIR=$(mktemp -d)
    FAILED_TOOL="$WORK_DIR/failed-tool"
    _guard_tools

    if [[ $ARG_REPO_COUNT -gt 1 ]]; then
        recap_multi
    else
        recap_repo
        _write_output "$REPO_OUTPUT"
    fi
}

# _write_output <recap> : to -o's file, or stdout, once the whole recap succeeded
_write_output() {
    _check_tools
    if [[ -n "$ARG_OUTPUT" ]]; then
        _replace_file "$ARG_OUTPUT" "$1" || die "Could not write $ARG_OUTPUT"
        info "Output written to $ARG_OUTPUT"
    else
        printf '%s\n' "$1"
    fi
}

# _repo_key → what identifies the resolved repository (provider, host, path)
_repo_key() {
    if [[ "$REPO_MODE" == "local" ]]; then
        printf 'local\t%s\n' "$LOCAL_REPO_DIR"
    else
        printf '%s\t%s\t%s\n' "$REPO_PROVIDER" "$REPO_HOST" "$REPO_FULL" | tr '[:upper:]' '[:lower:]'
    fi
}

# _drop_counted <rows> : in a multi-repo recap, drops the commits already counted
# in an earlier repository: the same commit (a clone, a worktree or a fork next
# to its origin), or one whose pull request link was counted (the same work
# reached through a mirror, under other hashes). Then records this repository's.
_drop_counted() {
    local seen="${MULTI_SEEN}.commits" prs copies
    [[ -f "$seen" ]] || : > "$seen"
    printf '%s\n' "$1" | SEEN="$seen" NEW="$WORK_DIR/counted" PR_URL="$REPO_PR_URL" MR_URL="$REPO_MR_URL" awk -F'\t' '
        # Link of the last "(#N)" or "(!N)" of a subject (see _pr_ref)
        function pr_link(subject,    ref, prefix) {
            ref = ""
            while (match(subject, /\([#!][0-9]+\)/)) {
                ref = substr(subject, RSTART + 1, RLENGTH - 2)
                subject = substr(subject, RSTART + RLENGTH)
            }
            prefix = substr(ref, 1, 1) == "#" ? ENVIRON["PR_URL"] : ENVIRON["MR_URL"]
            return (ref == "" || prefix == "") ? "" : prefix substr(ref, 2)
        }
        BEGIN {
            while ((getline line < ENVIRON["SEEN"]) > 0) seen[line] = 1
            new = ENVIRON["NEW"]; printf "" > new
        }
        $0 == "" { next }
        {
            # Abbreviated hashes differ in length: the subject tells apart the
            # rare commits whose first seven characters are equal
            commit = "commit\t" substr($1, 1, 7) "\t" $2; pr = pr_link($2)
            if (commit in seen) { copies++; next }
            if (pr != "" && ("pr\t" pr) in seen) { prs++; next }
            print commit > new
            if (pr != "") print "pr\t" pr > new
            print
        }
        END { printf "%d\t%d\n", copies, prs > (new ".dropped") }'
    cat "$WORK_DIR/counted" >> "$seen"
    IFS=$'\t' read -r copies prs < "$WORK_DIR/counted.dropped"
    [[ "$copies" -eq 0 ]] || warn "Skipping $copies commit(s) of $REPO_FULL already in the recap (another copy of the repository)"
    [[ "$prs" -eq 0 ]] || warn "Skipping $prs commit(s) of $REPO_FULL whose pull request is already in the recap (a mirror)"
}

# recap_repo : resolves, fetches and renders ARG_REPO into REPO_COMMITS and
# REPO_OUTPUT. In a multi-repo recap, a repository already seen sets
# REPO_DUPLICATE instead, before anything is fetched.
recap_repo() {
    # Resolve user: CLI flag > config > auto-detect
    if [[ "$ARG_TEAM" == true ]]; then
        # In team mode the user only serves to complete a bare repo name:
        # resolve_repo looks it up on GitHub if it turns out to be needed
        if [[ -n "$ARG_USER" ]]; then
            _set_user "$ARG_USER"
        elif [[ -n "${GIT_RECAP_USER:-}" ]]; then
            _set_user "$(_split_identity_list "$GIT_RECAP_USER")"
        fi
        info "Team mode: all contributors"
    else
        if [[ -n "$ARG_USER" ]]; then
            # Each -u is one identity: a comma belongs to the name ("Doe, Jane")
            _set_user "$ARG_USER"$'\n'"$ARG_USER_ALIASES"
        elif [[ -n "${GIT_RECAP_USER:-}" ]]; then
            _set_user "$(_split_identity_list "$GIT_RECAP_USER")"
        elif _is_github_or_local "$ARG_REPO"; then
            if detect_local_repo_user; then
                USER_DETECTED=true
                # The email stands for a missing name (see _shown_user)
                USER_NAME="${USER_NAME:-$USER_EMAIL}"
            else
                USER_NAME=$(detect_github_user)
            fi
            [[ -n "$USER_NAME" ]] || die "Could not detect GitHub user. Use -u or run --init"
        fi
        # A GitLab user is detected below, once the GitLab host is known (an
        # unsupported host is rejected by resolve_repo first)
        [[ -z "$USER_NAME" ]] || info "User: $(_user_label)"
    fi

    # Resolve repo
    resolve_repo

    if [[ -n "$MULTI_SEEN" ]]; then
        local key
        key=$(_repo_key)
        # The key goes through the environment (awk -v would read its backslashes)
        if KEY="$key" command awk '$0 == ENVIRON["KEY"] { found = 1 } END { exit !found }' "$MULTI_SEEN"; then
            warn "Skipping $REPO_FULL: already in the recap"
            REPO_DUPLICATE=true
            return 0
        fi
        printf '%s\n' "$key" >> "$MULTI_SEEN"
    fi

    # Check deps
    check_dependencies

    if [[ "$ARG_TEAM" == false && -z "$USER_NAME" ]]; then
        USER_NAME=$(detect_gitlab_user)
        if [[ "$USER_NAME" == *$'\n'* ]]; then
            USER_PUBLIC="${USER_NAME#*$'\n'}" USER_NAME="${USER_NAME%%$'\n'*}"
        fi
        [[ "$USER_NAME" != *@* || -n "$USER_PUBLIC" ]] || USER_PUBLIC="$NO_AUTHOR"
        [[ -n "$USER_NAME" ]] || die "Could not detect the GitLab user. Use -u (commit author name or email) or run --init"
        info "User: $(_user_label)"
    fi

    # Detect branch
    detect_default_branch

    # JSON output carries commit bodies (and changed files for local repos);
    # a multi-repo recap also reads the line counts from them
    if [[ "$ARG_FORMAT" == "json" ]] || { [[ -n "$MULTI_SEEN" ]] && command -v jq &>/dev/null; }; then
        DETAILS_FILE="$WORK_DIR/details.jsonl"
        : > "$DETAILS_FILE"
    fi

    # Fetch, then render. Each step runs in $(...): a failure there must stop
    # the script instead of printing an empty recap.
    local commits output
    if [[ "$ARG_TEAM" == true ]]; then
        commits=$(fetch_commits team) || exit 1
    else
        commits=$(fetch_commits) || exit 1
    fi

    [[ -z "$MULTI_SEEN" || -z "$commits" ]] || commits=$(_drop_counted "$commits")

    if [[ -z "$commits" ]]; then
        output=$(format_empty_recap) || exit 1
        # The text and markdown messages end with a blank line
        [[ "$ARG_FORMAT" == "json" ]] || output+=$'\n'
    elif [[ "$ARG_TEAM" == true ]]; then
        output=$(format_team_recap "$commits") || exit 1
    else
        output=$(format_recap "$commits") || exit 1
    fi
    REPO_COMMITS="$commits" REPO_OUTPUT="$output"
}

main "$@"
