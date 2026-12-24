#!/usr/bin/env bash
# ==============================================================================
# Tests for git-recap
# ==============================================================================
# shellcheck disable=SC2005  # echo "$(func)" needed — our printf helpers don't add newlines

set -uo pipefail

# The tests build their own repositories and identities (GH_TOKEN is kept:
# it is the CI credential for the live GitHub tests)
unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_AUTHOR_DATE GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL \
    GIT_COMMITTER_DATE GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_CONFIG_GLOBAL \
    GITLAB_HOST GL_HOST GIT_RECAP_USER GIT_RECAP_FORMAT

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${SCRIPT_DIR}/script.sh"
cli_dir=$(mktemp -d /tmp/git-recap-cli.XXXXXX)
printf '#!/bin/sh\nexec "%s" "%s" "$@"\n' "$BASH" "$SCRIPT" > "$cli_dir/git-recap"
chmod +x "$cli_dir/git-recap"
GIT_RECAP="$cli_dir/git-recap"

PASS=0
FAIL=0
TOTAL=0

# Colors
_green() { printf '\033[32m%s\033[0m' "$*"; }
_red()   { printf '\033[31m%s\033[0m' "$*"; }
_bold()  { printf '\033[1m%s\033[0m' "$*"; }

# ==============================================================================
# Test helpers
# ==============================================================================

assert_eq() {
    local desc="$1" expected="$2" actual="$3"
    TOTAL=$((TOTAL + 1))
    if [[ "$expected" == "$actual" ]]; then
        PASS=$((PASS + 1))
        printf '  %s %s\n' "$(_green "PASS")" "$desc"
    else
        FAIL=$((FAIL + 1))
        printf '  %s %s\n' "$(_red "FAIL")" "$desc"
        printf '    expected: %s\n' "$expected"
        printf '    actual:   %s\n' "$actual"
    fi
}

# assert_same <desc> <output> <output> : equal and not empty (two runs that both
# print nothing are not a match)
assert_same() { assert_eq "$1" "${2:-(some output)}" "$3"; }

assert_contains() {
    local desc="$1" haystack="$2" needle="$3"
    TOTAL=$((TOTAL + 1))
    if [[ "$haystack" == *"$needle"* ]]; then
        PASS=$((PASS + 1))
        printf '  %s %s\n' "$(_green "PASS")" "$desc"
    else
        FAIL=$((FAIL + 1))
        printf '  %s %s\n' "$(_red "FAIL")" "$desc"
        printf '    expected to contain: %s\n' "$needle"
        printf '    actual output: %s\n' "$(echo "$haystack" | head -5)"
    fi
}

assert_not_contains() {
    local desc="$1" haystack="$2" needle="$3"
    TOTAL=$((TOTAL + 1))
    if [[ "$haystack" != *"$needle"* ]]; then
        PASS=$((PASS + 1))
        printf '  %s %s\n' "$(_green "PASS")" "$desc"
    else
        FAIL=$((FAIL + 1))
        printf '  %s %s\n' "$(_red "FAIL")" "$desc"
        printf '    expected NOT to contain: %s\n' "$needle"
    fi
}

assert_exit() {
    local desc="$1" expected_code="$2"
    shift 2
    TOTAL=$((TOTAL + 1))
    "$@" >/dev/null 2>&1
    local actual_code=$?
    if [[ "$actual_code" -eq "$expected_code" ]]; then
        PASS=$((PASS + 1))
        printf '  %s %s\n' "$(_green "PASS")" "$desc"
    else
        FAIL=$((FAIL + 1))
        printf '  %s %s\n' "$(_red "FAIL")" "$desc"
        printf '    expected exit code: %s\n' "$expected_code"
        printf '    actual exit code:   %s\n' "$actual_code"
    fi
}

# ==============================================================================
# gh mock
# ==============================================================================
# Remote tests talk to the GitHub API through gh. A mock serves fixtures for the
# deterministic tests, and replaces the real gh for the whole suite when no
# credentials are available (or with GIT_RECAP_OFFLINE=1).
#
#   GH_MOCK_COMMITS         commits fixture (default: commits.json)
#   GH_MOCK_BRANCHES        branches fixture (default: a single "main")
#   GH_MOCK_DEFAULT_BRANCH  default branch name (default: main)
#   GH_MOCK_FAIL            HTTP status to fail api calls with (e.g. 404)
#   GH_MOCK_FAIL_ON         only fail calls whose path contains this (default: all)
#   GH_MOCK_FAIL_PAGE2      HTTP status of a second page of commits, after the fixture
#   GH_MOCK_STDERR          line printed on stderr by every api call
#   GH_MOCK_AUTH_RC         exit code of `gh auth status` (default: 0); when not 0,
#                           api calls fail like a logged-out gh
#   GH_MOCK_LOGIN           login returned by `gh api user` (default: recaptester)
#   GH_MOCK_NETFAIL         every call fails as if GitHub were unreachable
#   GH_MOCK_LOG             file receiving one line per gh invocation
# A fixture named commits-<branch>.json next to the mock is served for sha=<branch>.

mock_dir=$(mktemp -d /tmp/git-recap-mock.XXXXXX)
mkdir -p "$mock_dir/bin"
cat > "$mock_dir/bin/gh" <<'MOCK_GH'
#!/usr/bin/env bash
dir="$(cd "$(dirname "$0")/.." && pwd)"
[[ -n "${GH_MOCK_LOG:-}" ]] && printf '%s\n' "$1 ${2:-}" >> "$GH_MOCK_LOG"
if [[ -n "${GH_MOCK_NETFAIL:-}" ]]; then
    printf '%s\n' "error connecting to api.github.com" >&2
    exit 1
fi
[[ "$1" == "auth" ]] && exit "${GH_MOCK_AUTH_RC:-0}"
[[ "$1" == "api" ]] || exit 1
if [[ "${GH_MOCK_AUTH_RC:-0}" -ne 0 ]]; then
    printf '%s\n' "To get started with GitHub CLI, please run:  gh auth login" >&2
    exit 4
fi
path="$2"; shift 2
filter="."
while [[ $# -gt 0 ]]; do
    case "$1" in
        --jq) filter="$2"; shift 2 ;;
        *) shift ;;
    esac
done
[[ -n "${GH_MOCK_STDERR:-}" ]] && printf '%s\n' "$GH_MOCK_STDERR" >&2
if [[ -n "${GH_MOCK_FAIL:-}" && "$path" == *"${GH_MOCK_FAIL_ON:-}"* ]]; then
    printf '{"message":"Mock failure","status":"%s"}\n' "$GH_MOCK_FAIL"
    printf 'gh: Mock failure (HTTP %s)\n' "$GH_MOCK_FAIL" >&2
    exit 1
fi
case "$path" in
    user) jq -n -r --arg l "${GH_MOCK_LOGIN:-recaptester}" '{login: $l}' | jq -r "$filter" ;;
    *"/branches"*)
        if [[ -n "${GH_MOCK_BRANCHES:-}" ]]; then
            jq -r "$filter" "$GH_MOCK_BRANCHES"
        else
            printf '%s\n' '[{"name":"main"}]' | jq -r "$filter"
        fi ;;
    *"/commits"*)
        sha=$(printf '%s\n' "$path" | sed -n 's/.*[?&]sha=\([^&]*\).*/\1/p')
        fixture="${GH_MOCK_COMMITS:-$dir/commits.json}"
        [[ -n "$sha" && -f "$dir/commits-$sha.json" ]] && fixture="$dir/commits-$sha.json"
        jq -r "$filter" "$fixture"
        if [[ -n "${GH_MOCK_FAIL_PAGE2:-}" ]]; then
            printf '{"message":"Mock failure","status":"%s"}\n' "$GH_MOCK_FAIL_PAGE2"
            printf 'gh: Mock failure (HTTP %s)\n' "$GH_MOCK_FAIL_PAGE2" >&2
            exit 1
        fi ;;
    *) printf '{"default_branch":"%s"}\n' "${GH_MOCK_DEFAULT_BRANCH:-main}" | jq -r "$filter" ;;
esac
MOCK_GH
chmod +x "$mock_dir/bin/gh"
cat > "$mock_dir/commits.json" <<'FIXTURE'
[
  {"sha": "aaaaaaa1111", "parents": [{"sha": "p0"}], "author": {"login": "recaptester"},
   "commit": {"message": "feat: remote feature\n\nWhy: users asked\twith a tab", "author": {"name": "Recap Tester", "date": "2025-03-02T10:00:00Z"}}},
  {"sha": "bbbbbbb2222", "parents": [{"sha": "p0"}, {"sha": "p1"}], "author": {"login": "recaptester"},
   "commit": {"message": "Merge pull request #1 from x/y", "author": {"name": "Recap Tester", "date": "2025-03-03T10:00:00Z"}}},
  {"sha": "ccccccc3333", "parents": [{"sha": "p0"}], "author": {"login": "semantic-release-bot"},
   "commit": {"message": "chore(release): 1.2.0", "author": {"name": "semantic-release-bot", "date": "2025-03-04T10:00:00Z"}}}
]
FIXTURE

if [[ -n "${GIT_RECAP_OFFLINE:-}" ]] || ! command -v gh &>/dev/null || ! gh auth status &>/dev/null; then
    echo "gh credentials unavailable (or GIT_RECAP_OFFLINE set): remote tests use the gh mock"
    export PATH="$mock_dir/bin:$PATH"
fi

# ==============================================================================
# Unit tests (source script without running main)
# ==============================================================================

echo ""
echo "$(_bold "=== git-recap tests ===")"
echo ""

echo "$(_bold "Unit tests")"
echo ""

# Source the script without set -e and without running main
_GR_TMP=$(mktemp)
sed -e '/^set -euo pipefail$/d' -e '/^main "\$@"$/d' "$SCRIPT" > "$_GR_TMP"
# Sourcing exports LC_ALL=C, the locale the script's functions run in: unit
# tests keep it, CLI tests get the caller's locale back (see "CLI basics")
_GR_LC_ALL="${LC_ALL-__unset__}"
# shellcheck disable=SC1090
source "$_GR_TMP"
rm -f "$_GR_TMP"

# ---------- Dates and periods ----------

echo "$(_bold "  dates")"

assert_eq "_jdn of 2000-01-01" "2451545" "$(_jdn 2000-01-01)"
assert_eq "_from_jdn round trip (leap day)" "2024-02-29" "$(_from_jdn "$(_jdn 2024-02-29)")"
assert_eq "_from_jdn crosses a year" "2026-01-01" "$(_from_jdn $(( $(_jdn 2025-12-31) + 1 )))"
assert_eq "_month_shift back over a year" "2025-11" "$(_month_shift 2026-02 -3)"
assert_eq "_month_shift forward over a year" "2027-01" "$(_month_shift 2026-12 1)"
assert_eq "_month_label" "January 2026" "$(_month_label 2026-01)"
assert_eq "_today is a valid date" "yes" "$(_is_valid_date "$(_today)" && echo yes || echo no)"
assert_eq "_is_valid_date rejects Feb 30" "no" "$(_is_valid_date 2025-02-30 && echo yes || echo no)"
assert_eq "_is_valid_date accepts a leap day" "yes" "$(_is_valid_date 2024-02-29 && echo yes || echo no)"

# _period <today> <period> → SINCE|UNTIL|LABEL as computed on that day
_period() {
    (
        pinned_today="$1"
        # shellcheck disable=SC2329  # called by compute_period
        _today() { echo "$pinned_today"; }
        # shellcheck disable=SC2034
        ARG_SINCE="" ARG_UNTIL="" ARG_PERIOD="$2"
        compute_period 2>/dev/null
        echo "${SINCE}|${UNTIL}|${PERIOD_LABEL}"
    )
}

echo "$(_bold "  _urlencode")"

assert_eq "_urlencode keeps unreserved characters and slashes" "feature/a-b_c.d~1" "$(_urlencode "feature/a-b_c.d~1")"
assert_eq "_urlencode escapes query delimiters" "feature/%23123%20a%26b%2Bc%3Dd%25" "$(_urlencode "feature/#123 a&b+c=d%")"
assert_eq "_urlencode escapes brackets" "dependabot%5Bbot%5D" "$(_urlencode "dependabot[bot]")"
assert_eq "_urlencode escapes UTF-8 bytes" "%C3%A9t%C3%A9" "$(_urlencode "été")"
assert_eq "_urlencode all escapes slashes (GitLab project id)" "a%2Fb.c%2Fd-e" "$(_urlencode "a/b.c/d-e" all)"

echo "$(_bold "  compute_period")"

assert_eq "current-week on a Monday starts that day" \
    "2026-11-09T00:00:00|2026-11-16T00:00:00|Current week" "$(_period 2026-11-09 current-week)"
assert_eq "current-week on a Sunday" \
    "2026-11-09T00:00:00|2026-11-16T00:00:00|Current week" "$(_period 2026-11-15 current-week)"
assert_eq "current-week across a year boundary" \
    "2025-12-29T00:00:00|2026-01-05T00:00:00|Current week" "$(_period 2026-01-01 current-week)"
assert_eq "last-week on a Monday is the previous Mon-Sun" \
    "2026-11-02T00:00:00|2026-11-09T00:00:00|Last week" "$(_period 2026-11-09 last-week)"
assert_eq "last-week midweek" \
    "2026-11-02T00:00:00|2026-11-09T00:00:00|Last week" "$(_period 2026-11-12 last-week)"
assert_eq "current-month in December rolls into next year" \
    "2026-12-01T00:00:00|2027-01-01T00:00:00|December 2026" "$(_period 2026-12-31 current-month)"
assert_eq "last-month on the 31st names the right month" \
    "2026-02-01T00:00:00|2026-03-01T00:00:00|February 2026" "$(_period 2026-03-31 last-month)"
assert_eq "last-month in January is last December" \
    "2025-12-01T00:00:00|2026-01-01T00:00:00|December 2025" "$(_period 2026-01-15 last-month)"
assert_eq "<N> months on the 31st" \
    "2026-02-01T00:00:00|2026-06-01T00:00:00|February 2026 - May 2026" "$(_period 2026-05-31 3)"
assert_eq "<N> with a leading zero is decimal" \
    "2026-03-01T00:00:00|2026-12-01T00:00:00|March 2026 - November 2026" "$(_period 2026-11-10 08)"
assert_eq "current-year" "2026-01-01T00:00:00|2027-01-01T00:00:00|2026" "$(_period 2026-06-01 current-year)"
assert_eq "last-year" "2025-01-01T00:00:00|2026-01-01T00:00:00|2025" "$(_period 2026-06-01 last-year)"
assert_eq "YYYY-MM in December" "2025-12-01T00:00:00|2026-01-01T00:00:00|December 2025" "$(_period 2026-06-01 2025-12)"
assert_eq "YYYY" "2025-01-01T00:00:00|2026-01-01T00:00:00|2025" "$(_period 2026-06-01 2025)"
assert_eq "all" "||All time" "$(_period 2026-06-01 all)"

echo ""

# ---------- resolve_repo (SSH URL) ----------

echo "$(_bold "  resolve_repo (SSH URL)")"

out=$(
    ARG_REPO="git@github.com:maxgfr/subtool.git"
    REPO_MODE="" REPO_FULL="" REPO_NAME="" USER_NAME="test"
    resolve_repo 2>/dev/null
    echo "${REPO_FULL}|${REPO_NAME}|${REPO_MODE}"
)
assert_eq "SSH URL resolves correctly" "maxgfr/subtool|subtool|remote" "$out"

out=$(
    # shellcheck disable=SC2034
    ARG_REPO="git@github.com:owner/repo"
    # shellcheck disable=SC2034
    REPO_MODE="" REPO_FULL="" REPO_NAME="" USER_NAME="test"
    resolve_repo 2>/dev/null
    echo "${REPO_FULL}|${REPO_NAME}|${REPO_MODE}"
)
assert_eq "SSH URL without .git resolves" "owner/repo|repo|remote" "$out"

# _resolve <repo arg> [user] [gh login] → REPO_FULL|REPO_NAME|REPO_WEB_URL, or "died"
_resolve() {
    (
        gh_login="${3:-}"
        # shellcheck disable=SC2329  # called by resolve_repo
        detect_github_user() { [[ -z "$gh_login" ]] || echo "$gh_login"; }
        # shellcheck disable=SC2034
        ARG_REPO="$1" USER_NAME="${2:-}" REPO_MODE="" REPO_FULL="" REPO_NAME=""
        resolve_repo 2>/dev/null
        echo "${REPO_FULL}|${REPO_NAME}|${REPO_WEB_URL}"
    ) || echo "died"
}
assert_eq "browser URL keeps owner/repo only" "maxgfr/subtool|subtool|https://github.com/maxgfr/subtool" "$(_resolve "https://github.com/maxgfr/subtool/tree/main/src")"
assert_eq "URL with .git and trailing slash" "maxgfr/subtool|subtool|https://github.com/maxgfr/subtool" "$(_resolve "https://github.com/maxgfr/subtool.git/")"
assert_eq "repo name with dots" "maxgfr/my.repo-1|my.repo-1|https://github.com/maxgfr/my.repo-1" "$(_resolve "maxgfr/my.repo-1")"
assert_eq "bare name uses the user" "me/thing|thing|https://github.com/me/thing" "$(_resolve "thing" "me")"
assert_eq "bare name without a user is rejected" "died" "$(_resolve "thing")"
assert_eq "bare name falls back to the gh login" "ghme/thing|thing|https://github.com/ghme/thing" "$(_resolve "thing" "" "ghme")"
assert_eq "extra path segments are rejected" "died" "$(_resolve "owner/repo/extra")"
assert_eq "characters GitHub does not allow are rejected" "died" "$(_resolve "owner/re po?x=1")"
assert_eq "missing absolute path is not a GitHub repo" "died" "$(_resolve "/no/such/path")"
assert_eq "missing relative path is not a GitHub repo" "died" "$(_resolve "./nope")"
assert_eq "GitLab browser URL keeps nested groups up to /-/" "a/b/c/proj|proj|https://gitlab.example.org/a/b/c/proj" \
    "$(_resolve "https://gitlab.example.org/a/b/c/proj/-/tree/main")"
assert_eq "GitLab URL with .git and trailing slash" "group/proj|proj|https://gitlab.com/group/proj" \
    "$(_resolve "https://gitlab.com/group/proj.git/")"
assert_eq "GitLab SSH URL" "group/sub/proj|proj|https://gitlab.com/group/sub/proj" "$(_resolve "git@gitlab.com:group/sub/proj.git")"
assert_eq "GitLab URL needs a group and a project" "died" "$(_resolve "https://gitlab.example.org/proj")"
assert_eq "GitLab URL with characters GitLab does not allow is rejected" "died" "$(_resolve "https://gitlab.example.org/a/b%20c")"
assert_eq "GitLab commit links use /-/commit/" "https://gitlab.com/group/proj/-/commit/" \
    "$( (ARG_REPO="https://gitlab.com/group/proj"; resolve_repo 2>/dev/null; echo "$REPO_COMMIT_URL") )"
# shellcheck disable=SC2034  # read by resolve_repo
assert_eq "GitHub commit links use /commit/" "https://github.com/owner/repo/commit/" \
    "$( (ARG_REPO="owner/repo"; resolve_repo 2>/dev/null; echo "$REPO_COMMIT_URL") )"

echo ""

# ---------- compute_stats ----------

echo "$(_bold "  compute_stats")"

input=$'abc1234\tfirst commit\t2026-03-01\nabc1235\tsecond commit\t2026-03-01\nabc1236\tthird commit\t2026-03-15'
out=$(compute_stats "$input")
assert_contains "stats total=3" "$out" "3|"
assert_contains "stats first date" "$out" "2026-03-01"
assert_contains "stats last date" "$out" "2026-03-15"
assert_contains "stats busiest day is 2026-03-01" "$out" "|2026-03-01|"
assert_contains "stats busiest count is 2" "$out" "|2|"
assert_contains "stats active days=2" "$out" "|2|"
assert_contains "stats avg per day=1.5" "$out" "|1.5"

assert_eq "stats, every field" "3|2026-03-01|2026-03-15|2026-03-01|2|2|1.5|Sunday|1" "$out"

# Ties: the latest day wins, and the first weekday of the week (Sunday first)
input=$'abc1234\tone\t2026-03-03\nabc1235\ttwo\t2026-03-02'
assert_eq "stats tie-breaking and a two-day streak" "2|2026-03-02|2026-03-03|2026-03-03|1|2|1.0|Monday|2" "$(compute_stats "$input")"

# Streaks across a year boundary and a leap day, input in any order
input=$'a1\tx\t2024-02-29\na2\tx\t2023-12-31\na3\tx\t2024-03-01\na4\tx\t2024-01-01\na5\tx\t2024-02-28'
assert_eq "stats streak over a leap day" "5|2023-12-31|2024-03-01|2024-03-01|1|5|1.0|Sunday|3" "$(compute_stats "$input")"

# Single commit
input=$'abc1234\tonly commit\t2026-05-10'
out=$(compute_stats "$input")
assert_contains "single commit total=1" "$out" "1|"
assert_contains "single commit date" "$out" "2026-05-10"
assert_contains "single commit active days=1" "$out" "|1|"
assert_contains "single commit avg per day=1.0" "$out" "|1.0"

echo ""

# ==============================================================================
# Integration tests
# ==============================================================================

if [[ "$_GR_LC_ALL" == "__unset__" ]]; then unset LC_ALL; else export LC_ALL="$_GR_LC_ALL"; fi

echo "$(_bold "CLI basics")"

# 1. --help
out=$("$GIT_RECAP" --help 2>/dev/null)
assert_exit "--help exits 0" 0 "$GIT_RECAP" --help
assert_contains "--help shows usage" "$out" "Usage:"
assert_contains "--help shows options" "$out" "# Options"
assert_not_contains "--help no longer documents --provider" "$out" "--provider"
assert_contains "--help points to the agent skill" "$out" "npx skills add maxgfr/git-recap"
assert_contains "--help shows json format" "$out" "json"
assert_contains "--help shows SSH example" "$out" "git@github.com"

# 2. --version
out=$("$GIT_RECAP" --version 2>/dev/null)
assert_exit "--version exits 0" 0 "$GIT_RECAP" --version
assert_contains "--version shows version" "$out" "git-recap"

# 3. No arguments
assert_exit "no arguments exits 1" 1 "$GIT_RECAP"
err=$("$GIT_RECAP" 2>&1 || true)
assert_contains "no arguments shows error" "$err" "Missing required argument"

# 4. Invalid mode
assert_exit "invalid mode exits 1" 1 "$GIT_RECAP" -m invalid somerepo
err=$("$GIT_RECAP" -m invalid somerepo 2>&1 || true)
assert_contains "invalid mode shows error" "$err" "Invalid mode"

# 5. Invalid format
assert_exit "invalid format exits 1" 1 "$GIT_RECAP" -f xml somerepo
err=$("$GIT_RECAP" -f xml somerepo 2>&1 || true)
assert_contains "invalid format shows error" "$err" "Invalid format"

# 6. Removed AI flags point to the agent skill
for removed_flag in --provider --model --lang --voice; do
    assert_exit "$removed_flag exits 1" 1 "$GIT_RECAP" "$removed_flag" value somerepo
    err=$("$GIT_RECAP" "$removed_flag" value somerepo 2>&1 || true)
    assert_contains "$removed_flag error mentions the agent skill" "$err" "agent skill"
done

# 7. --no-ai stays accepted for compatibility
assert_exit "--no-ai with --help exits 0" 0 "$GIT_RECAP" --no-ai --help

echo ""

# ---------- Repo resolution ----------

echo "$(_bold "Repo resolution")"

# 10. owner/repo format
out=$("$GIT_RECAP" -m commits -u testuser maxgfr/subtool 2>&1 || true)
assert_contains "owner/repo resolves correctly" "$out" "Repo: maxgfr/subtool"

# 11. URL format
out=$("$GIT_RECAP" -m commits -u testuser https://github.com/maxgfr/subtool 2>&1 || true)
assert_contains "URL resolves correctly" "$out" "Repo: maxgfr/subtool"

# 12. Repo name only (prefixed with username)
out=$("$GIT_RECAP" -m commits -u maxgfr mytestrepo 2>&1 || true)
assert_contains "repo name prefixed with user" "$out" "Repo: maxgfr/mytestrepo"

# 13. SSH URL
out=$("$GIT_RECAP" -m commits -u testuser git@github.com:maxgfr/subtool.git 2>&1 || true)
assert_contains "SSH URL resolves correctly" "$out" "Repo: maxgfr/subtool"

# 14. Local repository without an origin uses its current branch
local_repo=$(mktemp -d /tmp/git-recap-local.XXXXXX)
git -C "$local_repo" init -q -b master
git -C "$local_repo" config user.name "Recap Tester"
git -C "$local_repo" config user.email "recap@example.invalid"
git -C "$local_repo" commit -q --allow-empty -m "feat: local-only commit"
out=$("$GIT_RECAP" --no-ai -m commits -p all -u "Recap Tester" "$local_repo" 2>&1)
assert_contains "local repo without origin is accepted" "$out" "Local repo:"
assert_contains "local repo uses current branch" "$out" "Branch: master"
assert_contains "local repo returns its commits" "$out" "local-only commit"

mkdir -p "$local_repo/empty-home"
out=$(HOME="$local_repo/empty-home" "$GIT_RECAP" --no-ai -m commits -p all "$local_repo" 2>&1)
assert_contains "local repo infers author from repository config" "$out" "User: Recap Tester"
assert_contains "local repo without GitHub identity returns commits" "$out" "local-only commit"

mkdir -p "$local_repo/docs"
out=$("$GIT_RECAP" --no-ai -m commits -p all -u "Recap Tester" "$local_repo/docs" 2>&1)
assert_contains "local repo subdirectory resolves to repository root" "$out" "Local repo: $(basename "$local_repo")"
out=$("$GIT_RECAP" --no-ai -f markdown -m commits -p all -u "Recap Tester" "$local_repo" 2>&1)
assert_not_contains "local-only markdown hash has no fabricated GitHub link" "$out" "https://github.com/$(basename "$local_repo")/commit/"

# 15. Git worktrees are recognized as local repositories
worktree_repo=$(mktemp -d /tmp/git-recap-worktree-base.XXXXXX)
worktree_path=$(mktemp -d /tmp/git-recap-worktree.XXXXXX)
rmdir "$worktree_path"
git -C "$worktree_repo" init -q -b main
git -C "$worktree_repo" config user.name "Recap Tester"
git -C "$worktree_repo" config user.email "recap@example.invalid"
git -C "$worktree_repo" commit -q --allow-empty -m "feat: base commit"
git -C "$worktree_repo" worktree add -q -b feature "$worktree_path"
git -C "$worktree_path" commit -q --allow-empty -m "feat: worktree commit"
out=$("$GIT_RECAP" --no-ai -m commits -p all -u "Recap Tester" "$worktree_path" 2>&1)
assert_contains "worktree is accepted as a local repo" "$out" "Local repo:"
assert_contains "worktree uses its current branch" "$out" "Branch: feature"
assert_contains "worktree returns its commits" "$out" "worktree commit"

rm -rf "$local_repo"
git -C "$worktree_repo" worktree remove --force "$worktree_path"
rm -rf "$worktree_repo"

echo ""

# ---------- Period computation ----------

echo "$(_bold "Period computation")"

# 16. current period
out=$("$GIT_RECAP" -m commits -p current -u testuser maxgfr/subtool 2>&1 || true)
current_month=$(LC_ALL=C date +"%B %Y")
assert_contains "period current shows current month" "$out" "$current_month"

# 17. last period
out=$("$GIT_RECAP" -m commits -p last -u testuser maxgfr/subtool 2>&1 || true)
last_month=$(_month_label "$(_month_shift "$(date +%Y-%m)" -1)")
assert_contains "period last shows last month" "$out" "$last_month"

# 18. YYYY-MM period
out=$("$GIT_RECAP" -m commits -p 2026-01 -u testuser maxgfr/subtool 2>&1 || true)
assert_contains "YYYY-MM period: correct SINCE" "$out" "2026-01-01"
assert_contains "YYYY-MM period: correct UNTIL" "$out" "2026-02-01"

# 19. Numeric month (december rollover)
out=$("$GIT_RECAP" -m commits -p 12 -u testuser maxgfr/subtool 2>&1 || true)
assert_contains "numeric period shows Period:" "$out" "Period:"

echo ""

# ---------- Fetch commits (integration) ----------

echo "$(_bold "Fetch commits (integration)")"

# 20. Fetch commits from maxgfr/subtool
out=$("$GIT_RECAP" -m commits -p 2025-01 -u maxgfr maxgfr/subtool 2>&1)
if [[ "$out" == *"Commits"* ]] || [[ "$out" == *"No commits"* ]]; then
    TOTAL=$((TOTAL + 1))
    PASS=$((PASS + 1))
    printf '  %s %s\n' "$(_green "PASS")" "fetch commits returns data or empty"
else
    TOTAL=$((TOTAL + 1))
    FAIL=$((FAIL + 1))
    printf '  %s %s\n' "$(_red "FAIL")" "fetch commits returns data or empty"
    printf '    output: %s\n' "$(echo "$out" | head -5)"
fi

echo ""

# ---------- No built-in AI ----------

echo "$(_bold "No built-in AI")"

noai_dir=$(mktemp -d /tmp/git-recap-noai.XXXXXX)
mkdir -p "$noai_dir/bin" "$noai_dir/repo" "$noai_dir/home"
git -C "$noai_dir/repo" init -q -b main
git -C "$noai_dir/repo" config user.name "Recap Tester"
git -C "$noai_dir/repo" config user.email "recap@example.invalid"
git -C "$noai_dir/repo" commit -q --allow-empty -m "feat: first raw message"
git -C "$noai_dir/repo" commit -q --allow-empty -m "fix: second raw message"

# Fake AI CLIs record any invocation
for ai_cli in claude codex; do
    printf '#!/usr/bin/env bash\ntouch "%s/%s-called"\necho "AI OUTPUT"\n' "$noai_dir" "$ai_cli" > "$noai_dir/bin/$ai_cli"
    chmod +x "$noai_dir/bin/$ai_cli"
done
printf '%s\n' 'GIT_RECAP_PROVIDER="claude"' 'GIT_RECAP_MODEL="sonnet"' 'GIT_RECAP_LANG="fr"' 'GIT_RECAP_VOICE="we"' > "$noai_dir/home/.git-recaprc"

out=$(HOME="$noai_dir/home" PATH="$noai_dir/bin:$PATH" \
    "$GIT_RECAP" -m all -p all -u "Recap Tester" "$noai_dir/repo" 2>&1)
assert_eq "claude CLI is never called" "no" "$([[ -e "$noai_dir/claude-called" ]] && echo yes || echo no)"
assert_eq "codex CLI is never called" "no" "$([[ -e "$noai_dir/codex-called" ]] && echo yes || echo no)"
assert_not_contains "no AI output in recap" "$out" "AI OUTPUT"
assert_not_contains "no Summary section without the skill" "$out" "--- Summary ---"
assert_contains "raw commit messages are used as bullets" "$out" "• fix: second raw message"
assert_not_contains "text output does not print a Unicode escape literally" "$out" '\u2022'
assert_not_contains "legacy AI config keys are ignored silently" "$out" "Ignoring unrecognized config line"

out=$("$GIT_RECAP" -f json -m all -p all -u "Recap Tester" "$noai_dir/repo" 2>/dev/null)
assert_eq "json bullets are raw commit messages" "fix: second raw message|feat: first raw message" "$(echo "$out" | jq -r '.bullets | join("|")')"
assert_eq "json has no summary field" "false" "$(echo "$out" | jq 'has("summary")')"

out=$("$GIT_RECAP" --team -f json -m all -p all "$noai_dir/repo" 2>/dev/null)
assert_eq "team json has no team_summary field" "false" "$(echo "$out" | jq 'has("team_summary")')"
assert_eq "team json contributors have no summary field" "false" "$(echo "$out" | jq '.contributors[0] | has("summary")')"

out_noai=$("$GIT_RECAP" --no-ai -m all -p all -u "Recap Tester" "$noai_dir/repo" 2>/dev/null)
out_default=$("$GIT_RECAP" -m all -p all -u "Recap Tester" "$noai_dir/repo" 2>/dev/null)
assert_same "--no-ai is a no-op" "$out_default" "$out_noai"

rm -rf "$noai_dir"

echo ""

# ---------- Recap data ----------

echo "$(_bold "Recap data")"

data_dir=$(mktemp -d /tmp/git-recap-data.XXXXXX)
data_repo="$data_dir/repo"
mkdir -p "$data_repo"
git -C "$data_repo" init -q -b main
git -C "$data_repo" config user.email "recap@example.invalid"

# _data_commit <date> <author> <subject> [body]
_data_commit() {
    local date="$1" author="$2" subject="$3" body="${4:-}"
    local msg_args=(-m "$subject")
    [[ -n "$body" ]] && msg_args+=(-m "$body")
    printf '%s\n' "$subject" >> "$data_repo/notes.txt"
    git -C "$data_repo" add notes.txt
    GIT_AUTHOR_DATE="${date}T12:00:00" GIT_COMMITTER_DATE="${date}T12:00:00" \
        git -C "$data_repo" -c user.name="$author" commit -q "${msg_args[@]}"
}
_data_commit 2025-01-10 "Recap Tester" "feat: add login page" $'Adds the OAuth flow.\n\nCloses #12'
_data_commit 2025-01-20 "Recap Tester" "chore(release): 1.0.0"
_data_commit 2025-01-21 "semantic-release-bot" "docs: update changelog"
_data_commit 2025-01-22 "dependabot[bot]" "build(deps): bump foo"
_data_commit 2025-02-10 "Jane Doe" "fix: crash on save"
_data_commit 2025-02-11 "Recap Tester" "feat: export csv"

# Team mode: author names with spaces, bots and release commits skipped
out=$("$GIT_RECAP" --team -f json -m all -p all "$data_repo" 2>/dev/null)
assert_eq "team keeps full author names with spaces" "Jane Doe,Recap Tester" "$(echo "$out" | jq -r '[.contributors[].user] | sort | join(",")')"
assert_eq "team author with spaces gets its commits" "2" "$(echo "$out" | jq '.contributors[] | select(.user == "Recap Tester") | .bullets | length')"
assert_eq "bots and release commits are skipped" "3" "$(echo "$out" | jq '.global_stats.total_commits')"
assert_eq "team global stats include lines added" "3" "$(echo "$out" | jq '.global_stats.lines_added')"

out=$("$GIT_RECAP" --team --all-commits -f json -m all -p all "$data_repo" 2>/dev/null)
assert_eq "--all-commits keeps bots and release commits" "6" "$(echo "$out" | jq '.global_stats.total_commits')"

out=$("$GIT_RECAP" --team --exclude-author "jane*" -f json -m all -p all "$data_repo" 2>/dev/null)
assert_eq "--exclude-author removes matching authors" "Recap Tester" "$(echo "$out" | jq -r '[.contributors[].user] | join(",")')"

out=$("$GIT_RECAP" --team -m all -p all "$data_repo" 2>&1)
assert_contains "team text ranks authors with spaces" "$out" "Recap Tester"
assert_contains "skipped commits are reported on stderr" "$out" "Skipped 3"

# Single mode JSON: release commit skipped, body + numstat present
out=$("$GIT_RECAP" -f json -m all -p all -u "Recap Tester" "$data_repo" 2>/dev/null)
assert_eq "single mode skips release commits" "feat: export csv|feat: add login page" "$(echo "$out" | jq -r '[.commits[].message] | join("|")')"
assert_eq "json commit carries its body" $'Adds the OAuth flow.\n\nCloses #12' "$(echo "$out" | jq -r '.commits[] | select(.message == "feat: add login page") | .body')"
assert_eq "json commit without body has empty body" "" "$(echo "$out" | jq -r '.commits[0].body')"
assert_eq "json commit lists changed files" "notes.txt:1:0" "$(echo "$out" | jq -r '.commits[0].files[0] | "\(.path):\(.additions):\(.deletions)"')"
assert_eq "json stats include change totals" "2|0|1" "$(echo "$out" | jq -r '.stats | "\(.lines_added)|\(.lines_deleted)|\(.files_changed)"')"

out=$("$GIT_RECAP" -m all -p all -u "Recap Tester" "$data_repo" 2>/dev/null)
assert_not_contains "text output does not include commit bodies" "$out" "OAuth flow"

# Custom date range
out=$("$GIT_RECAP" -f json -m commits --since 2025-01-01 --until 2025-01-31 -u "Recap Tester" "$data_repo" 2>/dev/null)
assert_eq "--since/--until selects the range" "feat: add login page" "$(echo "$out" | jq -r '[.commits[].message] | join("|")')"
assert_eq "--since/--until period label" "2025-01-01 → 2025-01-31" "$(echo "$out" | jq -r '.period')"
out=$("$GIT_RECAP" -f json -m commits --until 2025-01-10 -u "Recap Tester" "$data_repo" 2>/dev/null)
assert_eq "--until is inclusive" "1" "$(echo "$out" | jq '.commits | length')"
out=$("$GIT_RECAP" -f json -m commits --since 2025-02-11 -u "Recap Tester" "$data_repo" 2>/dev/null)
assert_eq "--since alone runs until today" "feat: export csv" "$(echo "$out" | jq -r '[.commits[].message] | join("|")')"
# _title <options...> → the title line, without the period label
_title() { "$GIT_RECAP" -u "Recap Tester" "$@" "$data_repo" 2>/dev/null | sed -n '1s/ - .*//p'; }
assert_eq "title of a custom range" "=== Recap" "$(_title --since 2025-01-06 --until 2025-01-17)"
assert_eq "title of a single day" "=== Daily Recap" "$(_title --since 2025-01-10 --until 2025-01-10)"
assert_eq "title of an open range" "# Recap" "$(_title -f markdown --since 2025-01-06)"
assert_eq "title of all commits" "# Recap" "$(_title -f markdown -p all)"
assert_eq "title of a week" "=== Weekly Recap|=== Weekly Recap" "$(_title -p current-week)|$(_title -p last-week)"
assert_eq "title of a month" "=== Monthly Recap|# Monthly Recap" "$(_title -p last-month)|$(_title -f markdown -p 2025-01)"
assert_eq "title of several months" "=== Recap" "$(_title -p 3)"
assert_eq "title of a year" "# Yearly Recap|=== Yearly Recap" "$(_title -f markdown -p 2025)|$(_title -p last-year)"
assert_eq "title of a team recap" "=== Team Recap" "$("$GIT_RECAP" --team -p current-week "$data_repo" 2>/dev/null | sed -n '1s/ - .*//p')"
assert_exit "-p with --since exits 1" 1 "$GIT_RECAP" -p all --since 2025-01-01 "$data_repo"
assert_exit "invalid --since date exits 1" 1 "$GIT_RECAP" --since 2025-13 "$data_repo"
assert_exit "--since after --until exits 1" 1 "$GIT_RECAP" --since 2025-02-01 --until 2025-01-01 "$data_repo"

# Remote mode through the gh mock: body kept, merges and release commits skipped
out=$(PATH="$mock_dir/bin:$PATH" \
    "$GIT_RECAP" -f json -m all -p 2025-03 -u recaptester mock/repo 2>/dev/null)
assert_eq "remote skips merges and release commits" "aaaaaaa" "$(echo "$out" | jq -r '[.commits[].hash] | join(",")')"
assert_eq "remote commit carries its body" $'Why: users asked\twith a tab' "$(echo "$out" | jq -r '.commits[0].body')"
assert_eq "remote commit has no file list" "false" "$(echo "$out" | jq '.commits[0] | has("files")')"
out=$(PATH="$mock_dir/bin:$PATH" \
    "$GIT_RECAP" --team -f json -m all -p 2025-03 mock/repo 2>/dev/null)
assert_eq "remote team skips bot authors" "recaptester" "$(echo "$out" | jq -r '[.contributors[].user] | join(",")')"

rm -rf "$data_dir"

echo ""

# ---------- Regression tests ----------

echo "$(_bold "Regressions")"

reg_dir=$(mktemp -d /tmp/git-recap-reg.XXXXXX)
reg_home="$reg_dir/home"
reg_repo="$reg_dir/repo"
mkdir -p "$reg_home"

# _reg_init <dir> : empty repository with a fixed identity
_reg_init() {
    mkdir -p "$1"
    git -C "$1" init -q -b main
    git -C "$1" config user.name "Recap Tester"
    git -C "$1" config user.email "recap@example.invalid"
    git -C "$1" config commit.gpgsign false
}

# _reg_commit <dir> <date> <author> <subject> [body]
_reg_commit() {
    local dir="$1" date="$2" author="$3" subject="$4" body="${5:-}"
    local msg_args=(-m "$subject")
    [[ -n "$body" ]] && msg_args+=(-m "$body")
    GIT_AUTHOR_DATE="${date}T12:00:00" GIT_COMMITTER_DATE="${date}T12:00:00" \
        git -C "$dir" -c user.name="$author" commit -q --allow-empty --allow-empty-message "${msg_args[@]}"
}

_reg_init "$reg_repo"
_reg_commit "$reg_repo" 2025-01-10 "Recap Tester" "feat: first"
_reg_commit "$reg_repo" 2025-01-11 "Jane Doe" "fix: second"

# Config: an invalid format from ~/.git-recaprc is rejected like an invalid -f
mkdir -p "$reg_dir/badhome"
printf '%s\n' 'GIT_RECAP_FORMAT="xml"' > "$reg_dir/badhome/.git-recaprc"
assert_exit "invalid config format exits 1 (single)" 1 env HOME="$reg_dir/badhome" "$GIT_RECAP" -p all -u "Recap Tester" "$reg_repo"
assert_exit "invalid config format exits 1 (team)" 1 env HOME="$reg_dir/badhome" "$GIT_RECAP" --team -p all "$reg_repo"
err=$(HOME="$reg_dir/badhome" "$GIT_RECAP" --team -p all "$reg_repo" 2>&1 || true)
assert_contains "invalid config format is reported" "$err" "Invalid format: xml"
out=$(HOME="$reg_dir/badhome" "$GIT_RECAP" --team -f text -p all "$reg_repo" 2>/dev/null)
assert_contains "-f overrides an invalid config format" "$out" "Team Recap"

# Periods and dates are range-checked, before anything else runs
assert_exit "-p with month 13 exits 1" 1 env HOME="$reg_home" "$GIT_RECAP" -p 2026-13 -u x "$reg_repo"
assert_exit "-p with month 00 exits 1" 1 env HOME="$reg_home" "$GIT_RECAP" -p 2026-00 -u x "$reg_repo"
assert_exit "--since with month 13 exits 1" 1 env HOME="$reg_home" "$GIT_RECAP" --since 2025-13-01 -u x "$reg_repo"
assert_exit "--until on Feb 30 exits 1" 1 env HOME="$reg_home" "$GIT_RECAP" --until 2025-02-30 -u x "$reg_repo"
assert_exit "--since on a leap day exits 0" 0 env HOME="$reg_home" "$GIT_RECAP" --since 2024-02-29 -u x "$reg_repo"
err=$(HOME="$reg_home" "$GIT_RECAP" -p 2026-13 -u x "$reg_repo" 2>&1 || true)
assert_contains "invalid month is reported" "$err" "Invalid period: 2026-13"
assert_not_contains "invalid period fails before the repo is resolved" "$err" "Local repo"

# Tabs and empty subjects do not shift columns (local)
_reg_init "$reg_dir/odd"
_reg_commit "$reg_dir/odd" 2025-01-12 "Recap Tester" $'fix:\tindent with\ttabs'
_reg_commit "$reg_dir/odd" 2025-01-13 "dependabot[bot]" ""
_reg_commit "$reg_dir/odd" 2025-01-14 "Recap Tester" ""
out=$(HOME="$reg_home" "$GIT_RECAP" --team -f json -p all "$reg_dir/odd" 2>/dev/null)
assert_eq "tab in a subject does not invent a contributor" "Recap Tester" "$(echo "$out" | jq -r '[.contributors[].user] | join(",")')"
assert_eq "tab in a subject becomes a space" "fix: indent with tabs" "$(echo "$out" | jq -r '.contributors[0].commits[1].message')"
assert_eq "tab in a subject keeps the date column" "2025-01-12" "$(echo "$out" | jq -r '.contributors[0].commits[1].date')"
assert_eq "empty subject gets a placeholder" "(no commit message)|2025-01-14" "$(echo "$out" | jq -r '.contributors[0].commits[0] | "\(.message)|\(.date)"')"
assert_eq "empty subject does not shield a bot from the filter" "2" "$(echo "$out" | jq '.global_stats.total_commits')"
assert_eq "stats ignore tabs in subjects" "2025-01-12|2025-01-14" "$(echo "$out" | jq -r '.global_stats | "\(.first_date)|\(.last_date)"')"
out=$(HOME="$reg_home" "$GIT_RECAP" -p all -m commits -u "Recap Tester" "$reg_dir/odd" 2>/dev/null)
assert_contains "text lists the tabbed subject under its date" "$out" "  fix: indent with tabs"

# A commit that is not valid UTF-8 (legacy Latin-1 history) does not truncate the recap.
# git commit would re-encode it, so the commits are written with fast-import; \351 is a Latin-1 "é".
_reg_init "$reg_dir/latin1"
{
    printf 'commit refs/heads/main\nmark :1\n'
    printf 'author Recap Tester <recap@example.invalid> 1736510400 +0000\n'
    printf 'committer Recap Tester <recap@example.invalid> 1736510400 +0000\n'
    printf 'data 13\nfeat: before\n'
    printf 'commit refs/heads/main\nmark :2\n'
    printf 'author Ren\351 Latin <rene@example.invalid> 1736596800 +0000\n'
    printf 'committer Ren\351 Latin <rene@example.invalid> 1736596800 +0000\n'
    printf 'data 20\nfix: caf\351 in latin1\nfrom :1\n'
    printf 'commit refs/heads/main\nmark :3\n'
    printf 'author Recap Tester <recap@example.invalid> 1736683200 +0000\n'
    printf 'committer Recap Tester <recap@example.invalid> 1736683200 +0000\n'
    printf 'data 12\nfeat: after\nfrom :2\n'
} | git -C "$reg_dir/latin1" fast-import --quiet
for latin1_locale in en_US.UTF-8 C; do
    out=$(HOME="$reg_home" LC_ALL="$latin1_locale" "$GIT_RECAP" --team -p all "$reg_dir/latin1" 2>/dev/null)
    assert_contains "non-UTF-8 commit ($latin1_locale): stats count every commit" "$out" "Total commits:   3"
    assert_contains "non-UTF-8 commit ($latin1_locale): period covers every commit" "$out" "Period:          2025-01-10 → 2025-01-12"
    assert_contains "non-UTF-8 commit ($latin1_locale): two contributors" "$out" "Contributors:    2"
    assert_contains "non-UTF-8 commit ($latin1_locale): bullets after it are kept" "$out" "• feat: before"
    out=$(HOME="$reg_home" LC_ALL="$latin1_locale" "$GIT_RECAP" -p all -u "Recap Tester" "$reg_dir/latin1" 2>/dev/null)
    assert_contains "non-UTF-8 commit ($latin1_locale): single-user recap is complete" "$out" "Total commits:   2"
    out=$(HOME="$reg_home" LC_ALL="$latin1_locale" "$GIT_RECAP" -f json -p all -u "Latin" "$reg_dir/latin1" 2>/dev/null)
    assert_eq "non-UTF-8 commit ($latin1_locale): JSON is produced" "1" "$(echo "$out" | jq '.commits | length' 2>/dev/null)"
    out=$(HOME="$reg_home" LC_ALL="$latin1_locale" "$GIT_RECAP" --team --exclude-author "recap*" -p all "$reg_dir/latin1" 2>/dev/null)
    assert_contains "non-UTF-8 author ($latin1_locale): --exclude-author filters the others" "$out" "Contributors:    1"
done

# Pipes in subjects and author names do not add markdown table columns
_reg_init "$reg_dir/pipes"
_reg_commit "$reg_dir/pipes" 2025-01-12 "Pipe|Name" "feat: support a|b syntax"
out=$(HOME="$reg_home" "$GIT_RECAP" -f markdown -p all -m commits -u "Pipe" "$reg_dir/pipes" 2>/dev/null)
assert_contains "markdown commit table escapes pipes" "$out" '| feat: support a\|b syntax |'
out=$(HOME="$reg_home" "$GIT_RECAP" --team -f markdown -p all "$reg_dir/pipes" 2>/dev/null)
assert_contains "team markdown ranking escapes pipes" "$out" '| 1 | Pipe\|Name | 1 | 100% |'
assert_contains "team markdown commit table escapes pipes" "$out" '| feat: support a\|b syntax |'
assert_contains "markdown lists keep the raw subject" "$out" '- feat: support a|b syntax'
out=$(HOME="$reg_home" "$GIT_RECAP" -p all -m commits -u "Pipe" "$reg_dir/pipes" 2>/dev/null)
assert_contains "text output keeps pipes as they are" "$out" 'feat: support a|b syntax'

# --exclude-author globs match characters, not bytes, in a UTF-8 locale
_reg_init "$reg_dir/accents"
_reg_commit "$reg_dir/accents" 2025-01-10 "Élodie Été" "feat: one"
_reg_commit "$reg_dir/accents" 2025-01-11 "Recap Tester" "feat: two"
# (not `locale -a | grep -q`: grep closing the pipe early makes locale die of
# SIGPIPE, and under pipefail the check failed and the tests were skipped)
utf8_locales=$(locale -a 2>/dev/null || true)
has_en_utf8=no
while IFS= read -r utf8_locale; do
    case "$utf8_locale" in en_US.UTF-8|en_US.utf8) has_en_utf8=yes ;; esac
done <<< "$utf8_locales"
if [[ "$has_en_utf8" == yes ]]; then
    out=$(HOME="$reg_home" LC_ALL=en_US.UTF-8 "$GIT_RECAP" --team --exclude-author "?lodie*" -f json -p all "$reg_dir/accents" 2>/dev/null)
    assert_eq "--exclude-author ? matches an accented letter" "Recap Tester" "$(echo "$out" | jq -r '[.contributors[].user] | join(",")')"
    out=$(HOME="$reg_home" LC_ALL=en_US.UTF-8 "$GIT_RECAP" --team --exclude-author "élodie*" -f json -p all "$reg_dir/accents" 2>/dev/null)
    assert_eq "--exclude-author folds accented capitals" "Recap Tester" "$(echo "$out" | jq -r '[.contributors[].user] | join(",")')"
else
    echo "  SKIP: en_US.UTF-8 locale not installed, skipping accented --exclude-author tests"
fi

# One author that is not valid UTF-8 does not stop accent folding for the others
_reg_init "$reg_dir/mixed"
{
    printf 'commit refs/heads/main\nmark :1\n'
    printf 'author Fran\347ois <f@example.invalid> 1736510400 +0000\n'
    printf 'committer Fran\347ois <f@example.invalid> 1736510400 +0000\n'
    printf 'data 10\nfeat: one\n'
    printf 'commit refs/heads/main\nmark :2\n'
    printf 'author ZO\303\213 Q <z@example.invalid> 1736596800 +0000\n'
    printf 'committer ZO\303\213 Q <z@example.invalid> 1736596800 +0000\n'
    printf 'data 10\nfeat: two\nfrom :1\n'
} | git -C "$reg_dir/mixed" fast-import --quiet
if [[ "$has_en_utf8" == yes ]]; then
    out=$(HOME="$reg_home" LC_ALL=en_US.UTF-8 "$GIT_RECAP" --team --exclude-author "zoë*" -p all "$reg_dir/mixed" 2>/dev/null)
    assert_contains "accent folding survives a non-UTF-8 author" "$out" "Contributors:    1"
fi

# Options without a value exit 1 (Bash 3.2 used to exit 0)
assert_exit "-u without a value exits 1" 1 "$GIT_RECAP" -u
assert_exit "--exclude-author without a value exits 1" 1 "$GIT_RECAP" --team -p all "$reg_repo" --exclude-author
assert_exit "-p with an empty value exits 1" 1 "$GIT_RECAP" -p "" "$reg_repo"

# -u is matched literally, not as a regex
out=$(HOME="$reg_home" "$GIT_RECAP" --all-commits -f json -p all -u "dependabot[bot]" "$reg_dir/odd" 2>/dev/null)
assert_eq "-u with brackets matches the literal author" "1" "$(echo "$out" | jq '.commits | length')"

# Options that have no effect are reported
err=$(HOME="$reg_home" "$GIT_RECAP" --exclude-author "x*" -p all -u "Recap Tester" "$reg_repo" 2>&1 >/dev/null)
assert_contains "--exclude-author without --team warns" "$err" "--exclude-author only applies to --team"
err=$(HOME="$reg_home" "$GIT_RECAP" --all-branches -b main -p all -u "Recap Tester" "$reg_repo" 2>&1 >/dev/null)
assert_contains "-b with --all-branches warns" "$err" "-b/--branch is ignored with --all-branches"

# Renamed files are reported under their new path
_reg_init "$reg_dir/rename"
mkdir -p "$reg_dir/rename/src/old"
printf 'a\nb\nc\nd\n' > "$reg_dir/rename/src/old/file.txt"
printf 'x\n' > "$reg_dir/rename/top.txt"
git -C "$reg_dir/rename" add . && git -C "$reg_dir/rename" commit -q -m "feat: add files"
git -C "$reg_dir/rename" mv src/old src/new
git -C "$reg_dir/rename" mv top.txt moved.txt
git -C "$reg_dir/rename" commit -q -m "refactor: rename"
out=$(HOME="$reg_home" "$GIT_RECAP" -f json -p all -u "Recap Tester" "$reg_dir/rename" 2>/dev/null)
assert_eq "renamed paths keep their new name" "moved.txt,src/new/file.txt" "$(echo "$out" | jq -r '[.commits[0].files[].path] | sort | join(",")')"
printf 'z\n' > "$reg_dir/rename/x => y.txt"
git -C "$reg_dir/rename" add . && git -C "$reg_dir/rename" commit -q -m "feat: odd name"
out=$(HOME="$reg_home" "$GIT_RECAP" -f json -p all -u "Recap Tester" "$reg_dir/rename" 2>/dev/null)
assert_eq "a file named with \" => \" keeps its name" "x => y.txt" "$(echo "$out" | jq -r '.commits[0].files[0].path')"
assert_eq "renamed files keep their line counts" "0|0" "$(echo "$out" | jq -r '.commits[1].files[0] | "\(.additions)|\(.deletions)"')"
# A subject that looks like an echo option is still printed
_reg_init "$reg_dir/dash"
_reg_commit "$reg_dir/dash" 2025-01-12 "Recap Tester" "-n"
out=$(HOME="$reg_home" "$GIT_RECAP" -p all -m bullets -u "Recap Tester" "$reg_dir/dash" 2>/dev/null)
assert_contains "text bullet for a subject named -n" "$out" "  • -n"
out=$(HOME="$reg_home" "$GIT_RECAP" -f markdown -p all -m bullets -u "Recap Tester" "$reg_dir/dash" 2>/dev/null)
assert_contains "markdown bullet for a subject named -n" "$out" "- -n"
out=$(HOME="$reg_home" "$GIT_RECAP" --team -p all -m bullets "$reg_dir/dash" 2>/dev/null)
assert_contains "team bullet for a subject named -n" "$out" "    • -n"

# --exclude-author takes a literal name as well as a glob, in any case
out=$(HOME="$reg_home" "$GIT_RECAP" --team --all-commits -f json -p all "$reg_dir/odd" 2>/dev/null)
assert_eq "--all-commits keeps the bot" "Recap Tester,dependabot[bot]" "$(echo "$out" | jq -r '[.contributors[].user] | sort | join(",")')"
out=$(HOME="$reg_home" "$GIT_RECAP" --team --all-commits --exclude-author 'Dependabot[bot]' -f json -p all "$reg_dir/odd" 2>/dev/null)
assert_eq "--exclude-author matches a name with brackets literally" "Recap Tester" "$(echo "$out" | jq -r '[.contributors[].user] | join(",")')"
out=$(HOME="$reg_home" "$GIT_RECAP" --team --all-commits --exclude-author 'RECAP*' -f json -p all "$reg_dir/odd" 2>/dev/null)
assert_eq "--exclude-author still matches globs case-insensitively" "dependabot[bot]" "$(echo "$out" | jq -r '[.contributors[].user] | join(",")')"

# Large recaps: JSON is built without putting commit data on a command line
# (2500 commits is past the 1 MB argument limit on macOS, far past Linux's 128 KB per argument)
_reg_init "$reg_dir/large"
LC_ALL=C awk 'BEGIN {
    body = ""
    while (length(body) < 400) body = body "Explains at length why the change was needed. "
    for (i = 1; i <= 2500; i++) {
        msg = "feat: change number " i "\n\n" body "\n"
        printf "commit refs/heads/main\nmark :%d\n", i
        printf "author Recap Tester <recap@example.invalid> %d +0000\n", 1735732800 + i * 3600
        printf "committer Recap Tester <recap@example.invalid> %d +0000\n", 1735732800 + i * 3600
        printf "data %d\n%s", length(msg), msg
        if (i > 1) printf "from :%d\n", i - 1
        content = "line " i "\n"
        printf "M 100644 inline file%d.txt\ndata %d\n%s\n", i % 20, length(content), content
    }
}' | git -C "$reg_dir/large" fast-import --quiet
out=$(HOME="$reg_home" "$GIT_RECAP" -f json -p all -u "Recap Tester" "$reg_dir/large" 2>/dev/null)
assert_eq "large single JSON exits 0" "0" "$?"
assert_eq "large single JSON lists every commit" "2500" "$(echo "$out" | jq '.commits | length' 2>/dev/null)"
assert_eq "large single JSON keeps bodies and files" "true" "$(echo "$out" | jq '.commits[0] | (.body | length > 100) and (.files | length == 1)' 2>/dev/null)"
out=$(HOME="$reg_home" "$GIT_RECAP" --team -f json -p all "$reg_dir/large" 2>/dev/null)
assert_eq "large team JSON lists every commit" "2500" "$(echo "$out" | jq '.contributors[0].commits | length' 2>/dev/null)"
assert_eq "large team JSON totals match" "2500|2500" "$(echo "$out" | jq -r '"\(.global_stats.total_commits)|\(.contributors[0].stats.total_commits)"' 2>/dev/null)"

# Team sections for authors whose name has a backslash or looks like a number
_reg_init "$reg_dir/names"
_reg_commit "$reg_dir/names" 2025-01-10 'CORP\jsmith' "feat: one"
_reg_commit "$reg_dir/names" 2025-01-11 'CORP\jsmith' "feat: two"
_reg_commit "$reg_dir/names" 2025-01-12 '0123' "feat: three"
_reg_commit "$reg_dir/names" 2025-01-13 '123' "feat: four"
out=$(HOME="$reg_home" "$GIT_RECAP" --team -f json -p all "$reg_dir/names" 2>/dev/null)
assert_eq "author with a backslash keeps its commits" "2" "$(echo "$out" | jq '.contributors[] | select(.user == "CORP\\jsmith") | .commits | length')"
assert_eq "numeric-looking authors are not merged" "feat: three|feat: four" \
    "$(echo "$out" | jq -r '[(.contributors[] | select(.user == "0123") | .commits[].message), (.contributors[] | select(.user == "123") | .commits[].message)] | join("|")')"
out=$(HOME="$reg_home" "$GIT_RECAP" --team -p all "$reg_dir/names" 2>/dev/null)
assert_contains "team text counts the commits of an author with a backslash" "$out" '▶ CORP\jsmith (2 commits)'
out=$(HOME="$reg_home" "$GIT_RECAP" --team -f markdown -p all "$reg_dir/names" 2>/dev/null)
assert_contains "team markdown counts the commits of an author with a backslash" "$out" '## CORP\jsmith (2 commits)'

# Backslashes, tabs and CRLF in remote subjects, authors and bodies
cat > "$mock_dir/commits-odd.json" <<'FIXTURE'
[
  {"sha": "fffffff6666", "parents": [{"sha": "p0"}], "author": null,
   "commit": {"message": "fix: handle C:\\temp\\new\tpath\r\n\r\nBody line\r\nwith a \\n literal", "author": {"name": "CORP\\jsmith", "date": "2025-03-06T10:00:00Z"}}},
  {"sha": "9999999aaaa", "parents": [{"sha": "p0"}], "author": {"login": "recaptester"},
   "commit": {"message": "", "author": {"name": "Recap Tester", "date": "2025-03-05T10:00:00Z"}}}
]
FIXTURE
out=$(PATH="$mock_dir/bin:$PATH" HOME="$reg_home" "$GIT_RECAP" -b odd -f json -p all -u recaptester mock/repo 2>/dev/null)
assert_eq "remote subject keeps single backslashes" 'fix: handle C:\temp\new path' "$(echo "$out" | jq -r '.commits[0].message')"
assert_eq "remote body is decoded once" $'Body line\nwith a \\n literal' "$(echo "$out" | jq -r '.commits[0].body')"
assert_eq "remote empty message gets a placeholder" "(no commit message)" "$(echo "$out" | jq -r '.commits[1].message')"
out=$(PATH="$mock_dir/bin:$PATH" HOME="$reg_home" "$GIT_RECAP" --team -b odd -f json -p all mock/repo 2>/dev/null)
assert_eq "remote author keeps single backslashes" 'CORP\jsmith' "$(echo "$out" | jq -r '.contributors[] | select(.user | startswith("CORP")) | .user')"

# A path that is not a repository is an error, not a GitHub lookup
mkdir -p "$reg_dir/plain"
err=$(cd "$reg_dir/plain" && PATH="$mock_dir/bin:$PATH" HOME="$reg_home" "$GIT_RECAP" -p all -u recaptester . 2>&1)
assert_eq "\".\" outside a repository exits 1" "1" "$?"
assert_contains "\".\" outside a repository is reported" "$err" "Not a git repository: ."
assert_not_contains "\".\" outside a repository is not sent to GitHub" "$err" "Repo:"
err=$(PATH="$mock_dir/bin:$PATH" HOME="$reg_home" "$GIT_RECAP" -p all -u recaptester /no/such/path 2>&1)
assert_contains "missing path is reported" "$err" "Not a git repository: /no/such/path"

# Local branches: unknown or option-like names fail instead of "No commits found"
assert_exit "unknown local branch exits 1" 1 env HOME="$reg_home" "$GIT_RECAP" -b does-not-exist -p all -u "Recap Tester" "$reg_repo"
err=$(HOME="$reg_home" "$GIT_RECAP" -b does-not-exist -p all -u "Recap Tester" "$reg_repo" 2>&1 || true)
assert_contains "unknown local branch is reported" "$err" "Branch not found"
assert_exit "branch starting with a dash exits 1" 1 env HOME="$reg_home" "$GIT_RECAP" -b -1 -p all -u "Recap Tester" "$reg_repo"
assert_exit "option-like branch exits 1" 1 env HOME="$reg_home" "$GIT_RECAP" -b "--output=$reg_dir/pwned" -p all -u "Recap Tester" "$reg_repo"
assert_eq "option-like branch never reaches git" "no" "$([[ -e "$reg_dir/pwned" ]] && echo yes || echo no)"

# A branch named like a path is not ambiguous
mkdir -p "$reg_repo/docs"
git -C "$reg_repo" branch docs
out=$(HOME="$reg_home" "$GIT_RECAP" -b docs -p all -m commits -u "Recap Tester" "$reg_repo" 2>/dev/null)
assert_contains "branch named like a directory is read" "$out" "feat: first"
rmdir "$reg_repo/docs"
git -C "$reg_repo" branch -q -D docs

# origin's default branch without a local copy falls back to origin/<branch>
git -C "$reg_repo" branch dev
git clone -q --branch dev "$reg_repo" "$reg_dir/clone" 2>/dev/null
out=$(HOME="$reg_home" "$GIT_RECAP" -p all -m commits -u "Recap Tester" "$reg_dir/clone" 2>&1)
assert_contains "default branch without local copy uses origin/<branch>" "$out" "Branch: origin/main"
assert_contains "default branch without local copy returns commits" "$out" "feat: first"
git -C "$reg_repo" branch -q -D dev

# A repository without commits is an empty recap, not an error
_reg_init "$reg_dir/empty"
assert_exit "repository without commits exits 0" 0 env HOME="$reg_home" "$GIT_RECAP" -p all -u "Recap Tester" "$reg_dir/empty"
out=$(HOME="$reg_home" "$GIT_RECAP" -p all -u "Recap Tester" "$reg_dir/empty" 2>/dev/null)
assert_contains "repository without commits reports none" "$out" "No commits found"

# --all-branches walks branches, not the stash
_reg_init "$reg_dir/stash"
printf 'one\n' > "$reg_dir/stash/tracked.txt"
git -C "$reg_dir/stash" add tracked.txt
git -C "$reg_dir/stash" commit -q -m "feat: tracked file"
printf 'two\n' >> "$reg_dir/stash/tracked.txt"
printf 'new\n' > "$reg_dir/stash/untracked.txt"
git -C "$reg_dir/stash" stash push -q -u -m "wip"
out=$(HOME="$reg_home" "$GIT_RECAP" --all-branches -p all -m commits -u "Recap Tester" "$reg_dir/stash" 2>/dev/null)
assert_contains "--all-branches lists branch commits" "$out" "feat: tracked file"
assert_not_contains "--all-branches skips stash index commits" "$out" "index on main"
assert_not_contains "--all-branches skips stash untracked commits" "$out" "untracked files on main"

# --all-branches includes a detached HEAD
git -C "$reg_dir/stash" checkout -q --detach
_reg_commit "$reg_dir/stash" 2025-02-01 "Recap Tester" "feat: detached work"
out=$(HOME="$reg_home" "$GIT_RECAP" --all-branches -p all -m commits -u "Recap Tester" "$reg_dir/stash" 2>/dev/null)
assert_contains "--all-branches lists commits of a detached HEAD" "$out" "feat: detached work"
git -C "$reg_dir/stash" checkout -q main

# -b must name commits: a tree or a blob is rejected instead of an empty recap
assert_exit "-b with a tree exits 1" 1 env HOME="$reg_home" "$GIT_RECAP" -b 'HEAD^{tree}' -p all -u "Recap Tester" "$reg_dir/stash"
assert_exit "-b with a blob exits 1" 1 env HOME="$reg_home" "$GIT_RECAP" -b 'HEAD:tracked.txt' -p all -u "Recap Tester" "$reg_dir/stash"
assert_exit "-b with a range to an unknown end exits 1" 1 env HOME="$reg_home" "$GIT_RECAP" -b 'main..nope' -p all -u "Recap Tester" "$reg_dir/stash"

# -b accepts any revision, ranges included
_reg_commit "$reg_dir/stash" 2025-02-02 "Recap Tester" "feat: second on main"
out=$(HOME="$reg_home" "$GIT_RECAP" -b "main~1..main" -p all -m commits -u "Recap Tester" "$reg_dir/stash" 2>/dev/null)
assert_contains "-b with a range lists its commits" "$out" "feat: second on main"
assert_not_contains "-b with a range stops at its start" "$out" "feat: tracked file"

# -b takes every revision form git does
out=$(HOME="$reg_home" "$GIT_RECAP" -b 'HEAD^!' -p all -m commits -u "Recap Tester" "$reg_dir/stash" 2>/dev/null)
assert_contains "-b HEAD^! lists that commit" "$out" "feat: second on main"
assert_not_contains "-b HEAD^! lists only that commit" "$out" "feat: tracked file"
out=$(HOME="$reg_home" "$GIT_RECAP" -b ':/tracked file' -p all -m commits -u "Recap Tester" "$reg_dir/stash" 2>/dev/null)
assert_contains "-b :/text finds the commit by message" "$out" "feat: tracked file"
out=$(HOME="$reg_home" "$GIT_RECAP" -b ':/tracked file..main' -p all -m commits -u "Recap Tester" "$reg_dir/stash" 2>/dev/null)
assert_contains "-b :/text..main is a range" "$out" "feat: second on main"

# An annotated tag is a revision like another, alone or in a range, and a tag of
# a tag too; a tag of a tree is not
git -C "$reg_dir/stash" -c tag.gpgsign=false tag -a v1 -m "version 1" main~1
git -C "$reg_dir/stash" -c tag.gpgsign=false tag -a v1-again -m "version 1 again" v1 2>/dev/null
git -C "$reg_dir/stash" -c tag.gpgsign=false tag -a tree -m "a tree" 'main^{tree}'
_tag_list() { HOME="$reg_home" "$GIT_RECAP" -b "$1" -p all --team -f json "$reg_dir/stash" 2>/dev/null | jq -r '[.contributors[].commits[].message] | join(",")'; }
assert_eq "-b with an annotated tag" "feat: tracked file" "$(_tag_list v1)"
assert_eq "-b with a tag of a tag" "feat: tracked file" "$(_tag_list v1-again)"
assert_eq "-b with a range from an annotated tag" "feat: second on main" "$(_tag_list v1..main)"
assert_eq "-b with a tag of a tree is rejected" "" "$(_tag_list tree)"
assert_exit "-b with a tag of a tree exits 1" 1 env HOME="$reg_home" "$GIT_RECAP" -b tree -p all --team "$reg_dir/stash"
assert_eq "--all-branches reads annotated tags" "feat: second on main,feat: tracked file" \
    "$(HOME="$reg_home" "$GIT_RECAP" --all-branches -p all --team -f json "$reg_dir/stash" 2>/dev/null | jq -r '[.contributors[].commits[].message] | sort | unique | map(select(. != "feat: detached work")) | join(",")')"

# A tag with the name of the default branch does not stand in for it
cp -R "$reg_dir/stash" "$reg_dir/same-name"
git -C "$reg_dir/same-name" tag main main~1
_same_name() { HOME="$reg_home" "$GIT_RECAP" -p all --team -f json "$reg_dir/same-name" 2>/dev/null | jq -r '[.contributors[].commits[].message] | sort | join(",")'; }
assert_eq "the default branch is read, not a tag of the same name" "feat: second on main,feat: tracked file" "$(_same_name)"
git -C "$reg_dir/same-name" remote add origin "$reg_dir/none"
git -C "$reg_dir/same-name" update-ref refs/remotes/origin/main refs/heads/main
git -C "$reg_dir/same-name" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
git -C "$reg_dir/same-name" checkout -q --detach refs/heads/main
git -C "$reg_dir/same-name" branch -q -D main
git -C "$reg_dir/same-name" tag origin/main refs/tags/main
assert_eq "nor is the default branch of origin" "feat: second on main,feat: tracked file" "$(_same_name)"

# File names with control characters, leading newlines or tabs are kept as they are
_reg_init "$reg_dir/ctrl"
{
    printf 'commit refs/heads/main\nmark :1\n'
    printf 'author Recap Tester <recap@example.invalid> 1736510400 +0000\n'
    printf 'committer Recap Tester <recap@example.invalid> 1736510400 +0000\n'
    printf 'data 10\nfeat: one\n'
    printf 'M 100644 inline "rs\\036name.txt"\ndata 2\na\n'
    printf 'M 100644 inline "us\\037name.txt"\ndata 2\nb\n'
    printf 'M 100644 inline "tab\\tname.txt"\ndata 2\nc\n'
    printf 'commit refs/heads/main\nmark :2\n'
    printf 'author Recap Tester <recap@example.invalid> 1736596800 +0000\n'
    printf 'committer Recap Tester <recap@example.invalid> 1736596800 +0000\n'
    printf 'data 10\nfeat: two\nfrom :1\n'
    printf 'R "us\\037name.txt" "\\nlead.txt"\n'
} | git -C "$reg_dir/ctrl" fast-import --quiet
out=$(HOME="$reg_home" "$GIT_RECAP" -f json -p all -u "Recap Tester" "$reg_dir/ctrl" 2>/dev/null)
assert_eq "control characters in file names are kept" '["rs\u001ename.txt","tab\tname.txt","us\u001fname.txt"]' \
    "$(echo "$out" | jq -c '[.commits[1].files[].path] | sort')"
assert_eq "a rename to a name starting with a newline keeps it" '"\nlead.txt"' "$(echo "$out" | jq -c '.commits[0].files[0].path')"

# Changed files keep non-ASCII names readable
printf 'x\n' > "$reg_dir/stash/数据.txt"
git -C "$reg_dir/stash" add .
git -C "$reg_dir/stash" commit -q -m "feat: unicode path"
out=$(HOME="$reg_home" "$GIT_RECAP" -f json -p all -u "Recap Tester" "$reg_dir/stash" 2>/dev/null)
assert_eq "non-ASCII file names are not C-quoted" "数据.txt" "$(echo "$out" | jq -r '.commits[0].files[0].path')"

# GitHub API failures are reported, in every mode, instead of "No commits found"
_mock_run() { env -u GH_TOKEN -u GITHUB_TOKEN PATH="$mock_dir/bin:$PATH" HOME="$reg_home" "$GIT_RECAP" "$@"; }
for api_mode in "" "--all-branches" "--team" "--team --all-branches"; do
    # shellcheck disable=SC2086  # api_mode holds zero or more flags
    err=$(GH_MOCK_FAIL=404 _mock_run $api_mode -p all -u recaptester mock/repo 2>&1 >/dev/null)
    assert_eq "404 exits 1 (${api_mode:-single branch})" "1" "$?"
    assert_contains "404 is reported (${api_mode:-single branch})" "$err" "Repository not found: mock/repo"
    assert_not_contains "404 body does not leak into diagnostics (${api_mode:-single branch})" "$err" '{"message"'
done
err=$(GH_MOCK_FAIL=403 _mock_run -p all -u recaptester mock/repo 2>&1 >/dev/null)
assert_contains "403 is reported as access denied" "$err" "Access denied"
err=$(GH_MOCK_FAIL=500 _mock_run --all-branches -p all -u recaptester mock/repo 2>&1 >/dev/null)
assert_eq "500 exits 1" "1" "$?"
assert_contains "500 is reported" "$err" "GitHub API error"
err=$(GH_MOCK_FAIL=404 GH_MOCK_FAIL_ON=commits _mock_run -b nope -p all -u recaptester mock/repo 2>&1 >/dev/null)
assert_contains "404 with -b mentions the branch" "$err" "(branch: nope)"
out=$(GH_MOCK_FAIL=409 GH_MOCK_FAIL_ON=commits _mock_run -p all -u recaptester mock/repo 2>/dev/null)
assert_eq "empty remote repository exits 0" "0" "$?"
assert_contains "empty remote repository reports no commits" "$out" "No commits found"

# ...but only for its first page of commits: anything else is a failure
for page2 in 409 500; do
    out=$(GH_MOCK_FAIL_PAGE2="$page2" _mock_run -p all -u recaptester mock/repo 2>/dev/null)
    assert_eq "gh: a failed second page exits 1 ($page2)" "1:" "$?:$out"
done
: > "$mock_dir/no-content.json"
err=$(GH_MOCK_COMMITS="$mock_dir/no-content.json" _mock_run -p all -u recaptester mock/repo 2>&1 >/dev/null)
assert_eq "gh: a page without content exits 1" "1" "$?"
assert_contains "gh: a page without content is reported" "$err" "GitHub API error: empty answer"
rm -f "$mock_dir/no-content.json"

# Branch and author reach the API percent-encoded ("#" would cut the query short)
TZ=UTC GH_MOCK_LOG="$reg_dir/gh.log" _mock_run -b "feature/#123" -p 2025-03 -u "Jane Doe" mock/repo >/dev/null 2>&1
assert_contains "branch is percent-encoded in the query" "$(cat "$reg_dir/gh.log")" "sha=feature/%23123&"
assert_contains "author is percent-encoded in the query" "$(cat "$reg_dir/gh.log")" "author=Jane%20Doe&"
assert_contains "the rest of the query survives" "$(cat "$reg_dir/gh.log")" "since=2025-03-01T00:00:00Z"

# Several identities: one commits request per identity, each commit listed once
rm -f "$reg_dir/gh.log"
out=$(GH_MOCK_LOG="$reg_dir/gh.log" _mock_run -f json -m commits -p 2025-03 -u recaptester -u "Recap Tester" mock/repo 2>"$reg_dir/ids.err")
assert_eq "remote: one commits request per identity" "2" "$(grep -c '/commits' "$reg_dir/gh.log")"
assert_contains "remote: second identity is queried" "$(cat "$reg_dir/gh.log")" "author=Recap%20Tester&"
assert_eq "remote: a commit found under two identities is listed once" "1" "$(printf '%s\n' "$out" | jq '.commits | length')"
assert_contains "remote: the other identities are reported" "$(cat "$reg_dir/ids.err")" "User: recaptester (+1 other identity)"

cat > "$mock_dir/same-prefix.json" <<'FIXTURE'
[
  {"sha": "abcdef01111", "parents": [{"sha": "p0"}], "author": {"login": "recaptester"},
   "commit": {"message": "feat: one\n\nFirst body", "author": {"name": "Recap Tester", "date": "2025-03-02T10:00:00Z"}}},
  {"sha": "abcdef02222", "parents": [{"sha": "p0"}], "author": {"login": "recaptester"},
   "commit": {"message": "feat: two\n\nSecond body", "author": {"name": "Recap Tester", "date": "2025-03-01T10:00:00Z"}}}
]
FIXTURE
assert_eq "remote: two commits with the same short hash are both kept" "feat: one,feat: two" \
    "$(GH_MOCK_COMMITS="$mock_dir/same-prefix.json" _mock_run -f json -p 2025-03 -u recaptester -u "Recap Tester" mock/repo 2>/dev/null \
        | jq -r '[.commits[].message] | join(",")')"
assert_eq "remote: they keep their own body, link and hash" \
    "abcdef01 First body /commit/abcdef01,abcdef02 Second body /commit/abcdef02" \
    "$(GH_MOCK_COMMITS="$mock_dir/same-prefix.json" _mock_run -f json -p 2025-03 -u recaptester mock/repo 2>/dev/null \
        | jq -r '[.commits[] | "\(.hash) \(.body) \(.url | sub(".*(?=/commit/)"; ""))"] | join(",")')"
rm -f "$mock_dir/same-prefix.json"

# gh is only called when its answer is needed
rm -f "$reg_dir/gh.log"
GH_MOCK_LOG="$reg_dir/gh.log" _mock_run --team -p all "$reg_repo" >/dev/null 2>&1
assert_eq "team recap of a local repo never calls gh" "no" "$([[ -s "$reg_dir/gh.log" ]] && echo yes || echo no)"
rm -f "$reg_dir/gh.log"
GH_MOCK_LOG="$reg_dir/gh.log" _mock_run --team -p all mock/repo >/dev/null 2>&1
assert_eq "team recap of owner/repo: default branch and commits only" "api repos/mock/repo|api repos/mock/repo/commits" \
    "$(sed 's/?.*//' "$reg_dir/gh.log" | tr '\n' '|' | sed 's/|$//')"
rm -f "$reg_dir/gh.log"
GH_MOCK_LOG="$reg_dir/gh.log" _mock_run -p all mock/repo >/dev/null 2>&1
assert_eq "user detection is a single call, without an auth check" "api user|api repos/mock/repo|api repos/mock/repo/commits" \
    "$(sed 's/?.*//' "$reg_dir/gh.log" | tr '\n' '|' | sed 's/|$//')"
out=$(_mock_run --team -p all barename 2>&1)
assert_contains "team recap of a bare repo name looks the user up" "$out" "Repo: recaptester/barename (using user: recaptester)"
err=$(GH_MOCK_AUTH_RC=1 _mock_run -p all -u recaptester mock/repo 2>&1 >/dev/null)
assert_eq "logged-out gh exits 1" "1" "$?"
assert_contains "logged-out gh is reported as such" "$err" "gh is not authenticated"

# A failed user lookup is not taken as a login (gh prints the error body on stdout)
err=$(GH_MOCK_FAIL=401 GH_MOCK_FAIL_ON=user _mock_run -p all mock/repo 2>&1 >/dev/null)
assert_eq "failed user lookup exits 1" "1" "$?"
assert_contains "failed user lookup is reported" "$err" "Could not detect GitHub user"
assert_not_contains "failed user lookup does not leak the error body" "$err" "Mock failure"
err=$(GH_MOCK_FAIL=401 GH_MOCK_FAIL_ON=user _mock_run --team -p all barename 2>&1 >/dev/null)
assert_contains "team bare name with a failed user lookup says why" "$err" "without a GitHub user"

# Logins with an underscore (Enterprise Managed Users) are accepted
out=$(GH_MOCK_LOGIN="mona_octo" _mock_run -p all mock/repo 2>&1 >/dev/null)
assert_contains "login with an underscore is detected" "$out" "User: mona_octo"

# A 401 with GH_TOKEN set points at the token
err=$(GH_MOCK_FAIL=401 PATH="$mock_dir/bin:$PATH" HOME="$reg_home" GH_TOKEN=revoked "$GIT_RECAP" -p all -u recaptester mock/repo 2>&1 >/dev/null)
assert_contains "401 with GH_TOKEN set points at the token" "$err" "Check GH_TOKEN"
err=$(GH_MOCK_FAIL=401 _mock_run -p all -u recaptester mock/repo 2>&1 >/dev/null)
assert_contains "401 through gh without a token points at gh auth login" "$err" "Run: gh auth login"

# A network failure shows the real error, not only an authentication hint
err=$(GH_MOCK_NETFAIL=1 _mock_run -p all -u recaptester mock/repo 2>&1 >/dev/null)
assert_eq "network failure exits 1" "1" "$?"
assert_contains "network failure shows the real error" "$err" "error connecting to api.github.com"

# gh warnings on stderr are not parsed as commits
out=$(GH_MOCK_STDERR="warning: something on stderr" _mock_run -f json -p all -u recaptester mock/repo 2>/dev/null)
assert_eq "gh stderr does not become a commit" "aaaaaaa" "$(echo "$out" | jq -r '[.commits[].hash] | join(",")')"

# Remote --all-branches: each commit once, newest day first across branches
cat > "$mock_dir/branches.json" <<'FIXTURE'
[{"name": "main"}, {"name": "dev"}]
FIXTURE
cat > "$mock_dir/commits-main.json" <<'FIXTURE'
[
  {"sha": "1111111aaaa", "parents": [{"sha": "p0"}], "author": {"login": "recaptester"},
   "commit": {"message": "feat: newest on main", "author": {"name": "Recap Tester", "date": "2025-03-04T10:00:00Z"}}},
  {"sha": "2222222bbbb", "parents": [{"sha": "p0"}], "author": {"login": "recaptester"},
   "commit": {"message": "feat: shared base", "author": {"name": "Recap Tester", "date": "2025-03-02T10:00:00Z"}}}
]
FIXTURE
cat > "$mock_dir/commits-dev.json" <<'FIXTURE'
[
  {"sha": "3333333cccc", "parents": [{"sha": "p0"}], "author": {"login": "recaptester"},
   "commit": {"message": "feat: only on dev\n\nDev body", "author": {"name": "Recap Tester", "date": "2025-03-03T10:00:00Z"}}},
  {"sha": "2222222bbbb", "parents": [{"sha": "p0"}], "author": {"login": "recaptester"},
   "commit": {"message": "feat: shared base", "author": {"name": "Recap Tester", "date": "2025-03-02T10:00:00Z"}}}
]
FIXTURE
out=$(GH_MOCK_BRANCHES="$mock_dir/branches.json" _mock_run --all-branches -f json -p all -u recaptester mock/repo 2>/dev/null)
assert_eq "remote --all-branches dedupes and sorts by date" "1111111,3333333,2222222" "$(echo "$out" | jq -r '[.commits[].hash] | join(",")')"
assert_eq "remote --all-branches keeps commit bodies" "Dev body" "$(echo "$out" | jq -r '.commits[1].body')"
out=$(GH_MOCK_BRANCHES="$mock_dir/branches.json" _mock_run --all-branches -p all -m commits -u recaptester mock/repo 2>/dev/null)
assert_eq "remote --all-branches prints each date once" "1" "$(echo "$out" | grep -c '^  2025-03-02$')"
rm -f "$mock_dir/branches.json" "$mock_dir/commits-main.json" "$mock_dir/commits-dev.json"

# curl fallback (no gh on PATH): a sandboxed PATH with a curl mock
#   CURL_MOCK_STATUS  HTTP status to answer with (default: 200)
#   CURL_MOCK_LOG     file receiving one line per URL requested
# The commits endpoint is served in two pages; the default branch is "trunk".
nogh_bin="$reg_dir/nogh-bin"
mkdir -p "$nogh_bin"
for tool in bash env git jq sed cut tr awk sort uniq wc head tail cat mktemp rm basename date; do
    ln -s "$(command -v "$tool")" "$nogh_bin/$tool"
done
cat > "$nogh_bin/curl" <<'MOCK_CURL'
#!/usr/bin/env bash
body=/dev/null headers=/dev/null url=""
[[ -n "${CURL_MOCK_ARGV:-}" ]] && printf '%s\n' "$*" >> "$CURL_MOCK_ARGV"
while [[ $# -gt 0 ]]; do
    case "$1" in
        -H) [[ "$2" == @* && -n "${CURL_MOCK_HEADERS:-}" ]] && cat "${2#@}" >> "$CURL_MOCK_HEADERS"; shift 2 ;;
        -o) body="$2"; shift 2 ;;
        -D) headers="$2"; shift 2 ;;
        -w) shift 2 ;;
        -*) shift ;;
        *) url="$1"; shift ;;
    esac
done
[[ -n "${CURL_MOCK_LOG:-}" ]] && printf '%s\n' "$url" >> "$CURL_MOCK_LOG"
status="${CURL_MOCK_STATUS:-200}"
: > "$headers"
if [[ "$status" != 200 ]]; then
    printf '%s\n' '{"message":"API rate limit exceeded"}' > "$body"
elif [[ "$url" == *"/branches"* ]]; then
    printf '%s\n' '[{"name":"trunk"}]' > "$body"
elif [[ "$url" == *"/commits"*"page=2"* ]]; then
    printf '%s\n' '[{"sha": "eeeeeee5555", "parents": [{"sha": "p0"}], "author": {"login": "recaptester"},
        "commit": {"message": "fix: second page", "author": {"name": "Recap Tester", "date": "2025-03-01T10:00:00Z"}}}]' > "$body"
elif [[ "$url" == *"/commits"* ]]; then
    printf '%s\n' '[{"sha": "aaaaaaa1111", "parents": [{"sha": "p0"}], "author": {"login": "recaptester"},
        "commit": {"message": "feat: first page\n\nPage body", "author": {"name": "Recap Tester", "date": "2025-03-02T10:00:00Z"}}}]' > "$body"
    printf 'link: <%s&page=2>; rel="next"\r\n' "$url" > "$headers"
else
    printf '%s\n' '{"default_branch":"trunk"}' > "$body"
fi
printf '%s' "$status"
MOCK_CURL
chmod +x "$nogh_bin/curl"
_curl_run() { PATH="$nogh_bin" HOME="$reg_home" "$GIT_RECAP" "$@"; }

out=$(CURL_MOCK_LOG="$reg_dir/curl.log" _curl_run -f json -p all -u recaptester mock/repo 2>"$reg_dir/curl.err")
assert_contains "curl fallback is used without gh" "$(cat "$reg_dir/curl.err")" "(curl)"
assert_eq "curl fallback follows pagination" "aaaaaaa,eeeeeee" "$(echo "$out" | jq -r '[.commits[].hash] | join(",")')"
assert_eq "curl fallback keeps commit bodies" "Page body" "$(echo "$out" | jq -r '.commits[0].body')"
assert_contains "curl fallback asks for the default branch" "$(cat "$reg_dir/curl.log")" "sha=trunk&"
out=$(CURL_MOCK_LOG="$reg_dir/curl-all.log" _curl_run --all-branches -f json -p all -u recaptester mock/repo 2>/dev/null)
assert_eq "curl fallback supports --all-branches" "2" "$(echo "$out" | jq '.commits | length')"
assert_not_contains "curl fallback never sends a placeholder branch" "$(cat "$reg_dir/curl-all.log")" "__all__"
err=$(CURL_MOCK_STATUS=403 _curl_run -p all -u recaptester mock/repo 2>&1 >/dev/null)
assert_eq "curl fallback exits 1 on an HTTP error" "1" "$?"
assert_contains "curl fallback reports the HTTP error" "$err" "Access denied"
err=$(CURL_MOCK_STATUS=404 _curl_run --team -p all mock/repo 2>&1 >/dev/null)
assert_contains "curl fallback reports a missing repository" "$err" "Repository not found: mock/repo"

# --init validates its answers and copes with end of input
_init_run() { PATH="$mock_dir/bin:$PATH" HOME="$reg_dir/inithome" "$GIT_RECAP" --init; }
mkdir -p "$reg_dir/inithome"
err=$(printf 'me\nxml\n' | _init_run 2>&1)
assert_eq "--init rejects an unknown format" "1" "$?"
assert_contains "--init reports the unknown format" "$err" "Invalid format: xml"
assert_eq "--init writes nothing after a bad answer" "no" "$([[ -e "$reg_dir/inithome/.git-recaprc" ]] && echo yes || echo no)"
err=$(printf 'a"b\ntext\n' | _init_run 2>&1)
assert_eq "--init rejects a username with a double quote" "1" "$?"
printf 'me\nmarkdown\n' | _init_run >/dev/null 2>&1
assert_eq "--init saves valid answers" 'GIT_RECAP_USER="me"|GIT_RECAP_FORMAT="markdown"' \
    "$(grep -v '^#' "$reg_dir/inithome/.git-recaprc" | tr '\n' '|' | sed 's/|$//')"
# An existing configuration is never lost: end of input leaves the file alone, an
# empty answer keeps the current value, and an answer only changes its own line
_init_config() { cat "$reg_dir/inithome/.git-recaprc"; }
init_config=$(printf '%s\n' '# mine' 'GIT_RECAP_USER="me, Other Name"' 'GIT_RECAP_VOICE="we"' 'GIT_RECAP_FORMAT="markdown"')
printf '%s\n' "$init_config" > "$reg_dir/inithome/.git-recaprc"
_init_run </dev/null >/dev/null 2>&1
assert_eq "--init at end of input exits 0" "0" "$?"
assert_eq "--init at end of input keeps the existing file" "$init_config" "$(_init_config)"
PATH="$nogh_bin" HOME="$reg_dir/inithome" "$GIT_RECAP" --init </dev/null >/dev/null 2>&1
assert_eq "--init at end of input keeps the existing file without gh" "$init_config" "$(_init_config)"
err=$(printf '\n\n' | _init_run 2>&1)
assert_eq "--init with empty answers keeps the existing values" "$init_config" "$(_init_config)"
assert_contains "--init shows the current user" "$err" "GitHub username [me, Other Name]: "
assert_contains "--init shows the current format" "$err" "[markdown]: "
printf 'you\n' | _init_run >/dev/null 2>&1
assert_eq "--init changes the setting that is answered only" "${init_config/me, Other Name/you}" "$(_init_config)"
printf '\njson' | _init_run >/dev/null 2>&1
assert_contains "--init reads a last answer without a newline" "$(_init_config)" 'GIT_RECAP_FORMAT="json"'
printf 'GIT_RECAP_FORMAT="markdown"\n' > "$reg_dir/inithome/.git-recaprc"
_init_run </dev/null >/dev/null 2>&1
assert_eq "--init at end of input does not complete an existing file" 'GIT_RECAP_FORMAT="markdown"' "$(_init_config)"
rm -f "$reg_dir/inithome/.git-recaprc"
_init_run </dev/null >/dev/null 2>&1
assert_eq "--init at end of input without a file saves the defaults" 'GIT_RECAP_USER="recaptester"|GIT_RECAP_FORMAT="text"' \
    "$(grep -v '^#' "$reg_dir/inithome/.git-recaprc" | tr '\n' '|' | sed 's/|$//')"
rm -f "$reg_dir/inithome/.git-recaprc"
err=$(PATH="$nogh_bin" HOME="$reg_dir/inithome" "$GIT_RECAP" --init </dev/null 2>&1)
assert_contains "--init at end of input without a detectable user says why it stops" "$err" "Username is required"

# curl fallback authenticates with GH_TOKEN, without putting it on the command line
rm -f "$reg_dir/curl.argv" "$reg_dir/curl.headers"
GH_TOKEN="secret-token-123" CURL_MOCK_ARGV="$reg_dir/curl.argv" CURL_MOCK_HEADERS="$reg_dir/curl.headers" \
    _curl_run -p all -u recaptester mock/repo >/dev/null 2>&1
assert_contains "curl fallback sends GH_TOKEN" "$(cat "$reg_dir/curl.headers")" "Authorization: Bearer secret-token-123"
assert_not_contains "curl fallback keeps the token off the command line" "$(cat "$reg_dir/curl.argv")" "secret-token-123"
rm -f "$reg_dir/curl.headers"
env -u GH_TOKEN -u GITHUB_TOKEN CURL_MOCK_HEADERS="$reg_dir/curl.headers" \
    PATH="$nogh_bin" HOME="$reg_home" "$GIT_RECAP" -p all -u recaptester mock/repo >/dev/null 2>&1
assert_not_contains "curl fallback sends no token when none is set" "$(cat "$reg_dir/curl.headers" 2>/dev/null)" "Authorization"

# Team mode with a bare repo name needs a user to build owner/repo
err=$(_curl_run --team -p all barename 2>&1 >/dev/null)
assert_eq "bare repo name without a user exits 1" "1" "$?"
assert_contains "bare repo name without a user is reported" "$err" "without a GitHub user"

# GitLab: a sandboxed PATH (no gh, no glab) with a curl mock of the API v4
#   GL_MOCK_STATUS          HTTP status to answer with (default: 200)
#   GL_MOCK_DEFAULT_BRANCH  default branch of the project, as JSON (default: "main")
#   GL_MOCK_LOG             file receiving one line per URL requested
#   GL_MOCK_ARGV            file receiving the argv of every call
#   GL_MOCK_HEADERS         file receiving the header files passed with -H @file
# Commits of main come in two pages (normal commit with a body, merge, release
# commit; then a second author); dev shares one commit with main.
gl_bin="$reg_dir/gl-bin"
mkdir -p "$gl_bin"
for tool in bash env git jq sed cut tr awk sort uniq wc head tail cat mktemp rm basename date; do
    ln -s "$(command -v "$tool")" "$gl_bin/$tool"
done
cat > "$gl_bin/curl" <<'MOCK_CURL'
#!/usr/bin/env bash
body=/dev/null headers=/dev/null url=""
[[ -n "${GL_MOCK_ARGV:-}" ]] && printf '%s\n' "$*" >> "$GL_MOCK_ARGV"
while [[ $# -gt 0 ]]; do
    case "$1" in
        -H) [[ "$2" == @* && -n "${GL_MOCK_HEADERS:-}" ]] && cat "${2#@}" >> "$GL_MOCK_HEADERS"; shift 2 ;;
        -o) body="$2"; shift 2 ;;
        -D) headers="$2"; shift 2 ;;
        -w) shift 2 ;;
        -*) shift ;;
        *) url="$1"; shift ;;
    esac
done
[[ -n "${GL_MOCK_LOG:-}" ]] && printf '%s\n' "$url" >> "$GL_MOCK_LOG"
status="${GL_MOCK_STATUS:-200}"
: > "$headers"
path="${url%%\?*}"
if [[ "$status" != 200 ]]; then
    printf '%s\n' '{"message":"404 Project Not Found"}' > "$body"
elif [[ "$path" == */api/v4/user ]]; then
    printf '%s\n' '{"name":"Gitlab Tester","email":"","commit_email":"gl@example.org"}' > "$body"
elif [[ "$path" == */repository/branches ]]; then
    printf '%s\n' '[{"name":"main"},{"name":"dev"}]' > "$body"
elif [[ "$path" == */repository/commits && "$url" == *"page=2"* ]]; then
    printf '%s\n' '[{"id": "3333333cccc", "parent_ids": ["p0"], "author_name": "Jane Doe",
        "authored_date": "2025-03-01T09:00:00.000+01:00", "message": "fix: second gitlab page\n"}]' > "$body"
elif [[ "$path" == */repository/commits && "$url" == *"ref_name=dev"* ]]; then
    printf '%s\n' '[{"id": "4444444dddd", "parent_ids": ["p0"], "author_name": "Gitlab Tester",
        "authored_date": "2025-03-05T10:00:00.000+01:00", "message": "feat: dev only"},
      {"id": "1111111aaaa", "parent_ids": ["p0"], "author_name": "Gitlab Tester",
        "authored_date": "2025-03-02T10:00:00.000+01:00", "message": "feat: gitlab feature\n\nGitLab body"}]' > "$body"
elif [[ "$path" == */repository/commits ]]; then
    printf '%s\n' '[{"id": "1111111aaaa", "parent_ids": ["p0"], "author_name": "Gitlab Tester",
        "authored_date": "2025-03-02T10:00:00.000+01:00", "message": "feat: gitlab feature\n\nGitLab body"},
      {"id": "2222222bbbb", "parent_ids": ["p0", "p1"], "author_name": "Gitlab Tester",
        "authored_date": "2025-03-03T10:00:00.000+01:00", "message": "Merge branch '\''x'\'' into '\''main'\''"},
      {"id": "5555555eeee", "parent_ids": ["p0"], "author_name": "Release Bot",
        "authored_date": "2025-03-04T10:00:00.000+01:00", "message": "chore(release): 1.2.0"}]' > "$body"
    printf 'link: <%s&page=2>; rel="next", <%s&page=1>; rel="first"\r\n' "$url" "$url" > "$headers"
else
    printf '{"default_branch": %s}\n' "${GL_MOCK_DEFAULT_BRANCH:-\"main\"}" > "$body"
fi
printf '%s' "$status"
MOCK_CURL
chmod +x "$gl_bin/curl"
gl_url="https://gitlab.example.org/a/b/c/proj/-/tree/main"
_gl_run() { env -u GITLAB_TOKEN -u GL_TOKEN PATH="$gl_bin" HOME="$reg_home" "$GIT_RECAP" "$@"; }

out=$(GL_MOCK_LOG="$reg_dir/gl.log" _gl_run -f json -p all -u "Gitlab Tester" "$gl_url" 2>"$reg_dir/gl.err")
assert_contains "GitLab URL resolves its nested project" "$(cat "$reg_dir/gl.err")" "Repo: a/b/c/proj (GitLab: gitlab.example.org)"
assert_contains "GitLab fetch says which API it uses" "$(cat "$reg_dir/gl.err")" "(gitlab api (gitlab.example.org))"
assert_contains "GitLab asks the project for its default branch" "$(cat "$reg_dir/gl.log")" \
    "https://gitlab.example.org/api/v4/projects/a%2Fb%2Fc%2Fproj"
assert_contains "GitLab lists commits of the encoded project, filtered by author" "$(cat "$reg_dir/gl.log")" \
    "https://gitlab.example.org/api/v4/projects/a%2Fb%2Fc%2Fproj/repository/commits?ref_name=main&author=Gitlab%20Tester&per_page=100"
assert_eq "GitLab rows skip merges and release commits, and follow pagination" "1111111,3333333" \
    "$(echo "$out" | jq -r '[.commits[].hash] | join(",")')"
assert_eq "GitLab rows keep the authored date" "2025-03-02" "$(echo "$out" | jq -r '.commits[0].date')"
assert_eq "GitLab rows keep commit bodies" "GitLab body" "$(echo "$out" | jq -r '.commits[0].body')"
assert_eq "GitLab JSON names the project by its full path" "a/b/c/proj|proj" "$(echo "$out" | jq -r '"\(.repo)|\(.repo_name)"')"

rm -f "$reg_dir/gl.log"
GL_MOCK_LOG="$reg_dir/gl.log" _gl_run -p all -u "Gitlab Tester" git@gitlab.com:group/proj.git >/dev/null 2>"$reg_dir/gl.err"
assert_eq "GitLab SSH URL exits 0" "0" "$?"
assert_contains "GitLab SSH URL resolves" "$(cat "$reg_dir/gl.err")" "Repo: group/proj (GitLab: gitlab.com)"
assert_contains "GitLab SSH URL calls the host's API" "$(cat "$reg_dir/gl.log")" "https://gitlab.com/api/v4/projects/group%2Fproj/repository/commits?"

out=$(_gl_run --team -f json -p all "$gl_url" 2>/dev/null)
assert_eq "GitLab --team groups commits by author name" "Gitlab Tester,Jane Doe" \
    "$(echo "$out" | jq -r '[.contributors[].user] | sort | join(",")')"

rm -f "$reg_dir/gl.log"
out=$(GL_MOCK_LOG="$reg_dir/gl.log" _gl_run --all-branches -f json -p all -u "Gitlab Tester" "$gl_url" 2>/dev/null)
assert_eq "GitLab --all-branches lists each commit once, newest first" "4444444,1111111,3333333" \
    "$(echo "$out" | jq -r '[.commits[].hash] | join(",")')"
assert_contains "GitLab --all-branches reads the branch list" "$(cat "$reg_dir/gl.log")" "/repository/branches?per_page=100"
assert_not_contains "GitLab --all-branches never sends a placeholder branch" "$(cat "$reg_dir/gl.log")" "__all__"

# Credentials: GITLAB_TOKEN, GL_TOKEN, then glab's token, always in a header file
rm -f "$reg_dir/gl.argv" "$reg_dir/gl.headers"
GITLAB_TOKEN="gl-secret-123" GL_MOCK_ARGV="$reg_dir/gl.argv" GL_MOCK_HEADERS="$reg_dir/gl.headers" \
    PATH="$gl_bin" HOME="$reg_home" "$GIT_RECAP" -p all -u "Gitlab Tester" "$gl_url" >/dev/null 2>&1
assert_contains "GitLab sends GITLAB_TOKEN" "$(cat "$reg_dir/gl.headers")" "Authorization: Bearer gl-secret-123"
assert_not_contains "GitLab keeps the token off the command line" "$(cat "$reg_dir/gl.argv")" "gl-secret-123"
rm -f "$reg_dir/gl.headers"
env -u GITLAB_TOKEN GL_TOKEN="gl-other-456" GL_MOCK_HEADERS="$reg_dir/gl.headers" \
    PATH="$gl_bin" HOME="$reg_home" "$GIT_RECAP" -p all -u "Gitlab Tester" "$gl_url" >/dev/null 2>&1
assert_contains "GitLab falls back to GL_TOKEN" "$(cat "$reg_dir/gl.headers")" "Authorization: Bearer gl-other-456"
rm -f "$reg_dir/gl.headers"
GL_MOCK_HEADERS="$reg_dir/gl.headers" _gl_run -p all -u "Gitlab Tester" "$gl_url" >/dev/null 2>&1
assert_not_contains "GitLab sends no token when none is found" "$(cat "$reg_dir/gl.headers" 2>/dev/null)" "Authorization"
glab_bin="$reg_dir/glab-bin"
mkdir -p "$glab_bin"
printf '#!/usr/bin/env bash\n[[ "$*" == "config get token --host gitlab.example.org" ]] && echo glab-token-789\n' > "$glab_bin/glab"
chmod +x "$glab_bin/glab"
rm -f "$reg_dir/gl.headers"
env -u GITLAB_TOKEN -u GL_TOKEN GL_MOCK_HEADERS="$reg_dir/gl.headers" \
    PATH="$glab_bin:$gl_bin" HOME="$reg_home" "$GIT_RECAP" -p all -u "Gitlab Tester" "$gl_url" >/dev/null 2>&1
assert_contains "GitLab reuses the glab token of the host" "$(cat "$reg_dir/gl.headers")" "Authorization: Bearer glab-token-789"

# Credentials go to the host they were given for and to no other. This curl logs
# "<host> auth|anonymous" per request. The commits of first.invalid (or
# api.github.com) have a second page, given by LEAK_LINK, and LEAK_REDIRECT is
# where the project itself redirects. With -L it follows a redirect as curl did
# before 7.58: with every header. FAIL_PAGE2 is the answer of the second page.
leak_bin="$reg_dir/leak-bin"
mkdir -p "$leak_bin"
for tool in bash env git jq sed cut tr awk sort uniq wc head tail cat mktemp rm basename date cp mv; do
    ln -s "$(command -v "$tool")" "$leak_bin/$tool"
done
cat > "$leak_bin/curl" <<'MOCK_CURL'
#!/usr/bin/env bash
body=/dev/null headers=/dev/null url="" auth=anonymous format="" follow=false redirect="" status=200
while [[ $# -gt 0 ]]; do
    case "$1" in
        -H) [[ "$2" == @* && -s "${2#@}" ]] && auth=auth; shift 2 ;;
        -o) body="$2"; shift 2 ;;
        -D) headers="$2"; shift 2 ;;
        -w) format="$2"; shift 2 ;;
        -L) follow=true; shift ;;
        -*) shift ;;
        *) url="$1"; shift ;;
    esac
done
request() { local host="${url#*://}"; printf '%s %s\n' "${host%%/*}" "$auth" >> "$LEAK_LOG"; }
request
if [[ -n "${LEAK_REDIRECT:-}" && "$url" != *redirected* && "$url" != *"/commits"* ]]; then
    if [[ "$follow" == true ]]; then url="$LEAK_REDIRECT"; request
    else status=302 redirect="$LEAK_REDIRECT"; fi
fi
: > "$headers"
if [[ "$status" == 302 ]]; then
    : > "$body"
elif [[ "$url" == *"page=2"* || "$url" == *second-page* ]]; then
    printf '%s\n' '[{"id": "2222222bbbb", "sha": "2222222bbbb", "parent_ids": ["p0"], "parents": [{}], "author_name": "A",
        "authored_date": "2025-03-02T10:00:00Z", "message": "feat: second", "author": null,
        "commit": {"message": "feat: second", "author": {"name": "A", "date": "2025-03-02T10:00:00Z"}}}]' > "$body"
    case "${FAIL_PAGE2:-}" in
        "") ;;
        empty) : > "$body" ;;
        blank) echo > "$body" ;;
        truncated) printf '[{"id": "2222' > "$body" ;;
        object) echo '{}' > "$body" ;;
        *) status="$FAIL_PAGE2"; echo '{"message": "page failed"}' > "$body" ;;
    esac
elif [[ "$url" == *"/commits"* ]]; then
    printf '%s\n' '[{"id": "1111111aaaa", "sha": "1111111aaaa", "parent_ids": ["p0"], "parents": [{}], "author_name": "A",
        "authored_date": "2025-03-03T10:00:00Z", "message": "feat: first", "author": null,
        "commit": {"message": "feat: first", "author": {"name": "A", "date": "2025-03-03T10:00:00Z"}}}]' > "$body"
    printf 'link: <%s>; rel="next"\r\n' "${LEAK_LINK:-$url&page=2}" > "$headers"
else
    echo '{"default_branch": "main"}' > "$body"
fi
format="${format//'%{http_code}'/$status}"
printf '%s' "${format//'%{redirect_url}'/$redirect}"
MOCK_CURL
chmod +x "$leak_bin/curl"
_leak_run() {
    rm -f "$reg_dir/leak.log"
    env -u GH_TOKEN -u GITHUB_TOKEN -u GITLAB_TOKEN -u GL_TOKEN -u GITLAB_HOST -u GL_HOST PATH="$leak_bin" HOME="$reg_home" \
        LEAK_LOG="$reg_dir/leak.log" "$@" 2>"$reg_dir/leak.err"
}
_leak_hosts() { sort -u "$reg_dir/leak.log" | tr '\n' ',' | sed 's/,$//'; }
leak_repo="https://first.invalid/g/p"
_leak_run GITLAB_TOKEN=dummy LEAK_LINK="https://second.invalid/second-page" "$GIT_RECAP" --team -p all "$leak_repo" >/dev/null
assert_eq "GitLab: a next page on another host is not sent the token" "first.invalid auth,second.invalid anonymous" "$(_leak_hosts)"
_leak_run GH_TOKEN=dummy LEAK_LINK="https://second.invalid/second-page" "$GIT_RECAP" --team -p all o/p >/dev/null
assert_eq "GitHub: a next page on another host is not sent the token" "api.github.com auth,second.invalid anonymous" "$(_leak_hosts)"
for leak_url in "https://first.invalid@second.invalid/second-page" "https://first.invalid.second.invalid/second-page" \
    "https://first.invalid:8443/second-page" 'https://first.invalid\@second.invalid/second-page' "http://second.invalid/second-page"; do
    _leak_run GITLAB_TOKEN=dummy LEAK_LINK="$leak_url" "$GIT_RECAP" --team -p all "$leak_repo" >/dev/null
    assert_eq "GitLab: the token stays on its host with $leak_url" "first.invalid auth" "$(grep ' auth$' "$reg_dir/leak.log" | sort -u)"
done
_leak_run GITLAB_TOKEN=dummy LEAK_REDIRECT="https://second.invalid/redirected" "$GIT_RECAP" --team -p all "$leak_repo" >/dev/null
assert_eq "GitLab: a redirect to another host is not sent the token" "first.invalid auth,second.invalid anonymous" "$(_leak_hosts)"
out=$(_leak_run GITLAB_TOKEN=dummy LEAK_REDIRECT="https://first.invalid/redirected" "$GIT_RECAP" --team -p all "$leak_repo")
assert_contains "GitLab: a redirect on the same host is followed" "$out" "feat: second"
assert_eq "GitLab: a redirect on the same host keeps the token" "first.invalid auth" "$(_leak_hosts)"
out=$(_leak_run GITLAB_TOKEN=dummy LEAK_LINK="http://First.invalid:443/second-page" "$GIT_RECAP" --team -p all "$leak_repo")
assert_contains "GitLab: an http:// page link of the same host is read over https" "$out" "feat: second"
_leak_run GITLAB_TOKEN=dummy LEAK_REDIRECT="https://first.invalid/project" "$GIT_RECAP" --team -p all "$leak_repo" >/dev/null
assert_eq "GitLab: a redirect loop exits 1" "1" "$?"

# One GITLAB_TOKEN is for one GitLab host: GITLAB_HOST, else the only one given
_leak_run GITLAB_TOKEN=dummy "$GIT_RECAP" --team -p all "$leak_repo" https://gitlab.com/g/q >/dev/null
assert_eq "GITLAB_TOKEN is sent to none of several GitLab hosts" "first.invalid anonymous,gitlab.com anonymous" "$(_leak_hosts)"
assert_contains "GITLAB_TOKEN kept back is reported" "$(cat "$reg_dir/leak.err")" "GITLAB_TOKEN not sent to gitlab.com"
_leak_run GITLAB_TOKEN=dummy GITLAB_HOST=https://first.invalid "$GIT_RECAP" --team -p all "$leak_repo" https://gitlab.com/g/q >/dev/null
assert_eq "GITLAB_HOST names the host of GITLAB_TOKEN" "first.invalid auth,gitlab.com anonymous" "$(_leak_hosts)"
_leak_run GITLAB_TOKEN=dummy "$GIT_RECAP" --team -p all "$leak_repo" https://first.invalid/g/q >/dev/null
assert_eq "GITLAB_TOKEN is sent for every project of one host" "first.invalid auth" "$(_leak_hosts)"
cat > "$leak_bin/glab" <<'MOCK_GLAB'
#!/usr/bin/env bash
echo "${GITLAB_TOKEN:-${GITLAB_ACCESS_TOKEN:-${OAUTH_TOKEN:-}}}"
MOCK_GLAB
chmod +x "$leak_bin/glab"
_leak_run GITLAB_TOKEN=dummy GITLAB_ACCESS_TOKEN=dummy OAUTH_TOKEN=dummy GITLAB_HOST=gitlab.com "$GIT_RECAP" --team -p all "$leak_repo" >/dev/null
assert_eq "glab does not hand over a token of the environment" "first.invalid anonymous" "$(_leak_hosts)"
rm -f "$leak_bin/glab"

# A page that fails, or has no content, after a good one: an error, and the
# report of the last run is still there
_kept() { printf 'exit %s, %s' "$1" "$(head -1 "$2")"; }
for leak_target in "$leak_repo" o/p; do
    for page2 in 409 500 empty blank truncated object; do
        echo "previous report" > "$reg_dir/report"
        _leak_run FAIL_PAGE2="$page2" "$GIT_RECAP" --team -p all -f json -o "$reg_dir/report" "$leak_target" >/dev/null
        assert_eq "a failed second page keeps the report ($leak_target, $page2)" "exit 1, previous report" "$(_kept $? "$reg_dir/report")"
    done
done
_leak_run "$GIT_RECAP" --team -p all -m commits -o "$reg_dir/report" "$leak_repo" >/dev/null
assert_eq "a recap that succeeds replaces the report" "0 1" "$? $(grep -c 'feat: second' "$reg_dir/report")"
_leak_run LEAK_REDIRECT="https://second.invalid/redirected?page=2" "$GIT_RECAP" --team -p all "$leak_repo" >/dev/null
assert_eq "GitLab: an answer that is not a project exits 1" "1" "$?"

# A text tool that fails anywhere stops the run: its empty output is not a recap
_reg_init "$reg_dir/tools-a"
_reg_commit "$reg_dir/tools-a" 2025-01-10 "Recap Tester" "feat: one"
_reg_init "$reg_dir/tools-b"
_reg_commit "$reg_dir/tools-b" 2025-01-11 "Recap Tester" "feat: two"
_failing_tool() {
    local tool="$1"; shift
    mkdir -p "$reg_dir/fail-$tool"
    printf '#!/bin/sh\necho "%s: broken" >&2\nexit 2\n' "$tool" > "$reg_dir/fail-$tool/$tool"
    chmod +x "$reg_dir/fail-$tool/$tool"
    echo "previous report" > "$reg_dir/report"
    HOME="$reg_home" PATH="$reg_dir/fail-$tool:$PATH" "$GIT_RECAP" -p all -o "$reg_dir/report" "$@" >/dev/null 2>"$reg_dir/tool.err"
    _kept $? "$reg_dir/report"
}
for tool in sort awk cut wc tr; do
    assert_eq "a failing $tool keeps the report" "exit 1, previous report" "$(_failing_tool "$tool" -u "Recap Tester" "$reg_dir/tools-a")"
    assert_eq "a failing $tool keeps the report (team, several repos)" "exit 1, previous report" \
        "$(_failing_tool "$tool" --team "$reg_dir/tools-a" "$reg_dir/tools-b")"
done
_failing_tool sort -u "Recap Tester" "$reg_dir/tools-a" >/dev/null
assert_not_contains "a failing sort is not reported as no commits" "$(cat "$reg_dir/tool.err")" "No commits found"
assert_eq "a failing jq keeps the report" "exit 1, previous report" "$(_failing_tool jq -f json -u "Recap Tester" "$reg_dir/tools-a")"

# A branch whose commit is missing is an error, not a branch without commits
_reg_init "$reg_dir/broken"
_reg_commit "$reg_dir/broken" 2025-01-10 "Recap Tester" "feat: lost"
rm -f "$reg_dir/broken/.git/objects/$(git -C "$reg_dir/broken" rev-parse HEAD | sed 's#^..#&/#')"
assert_exit "a repository that cannot be read exits 1" 1 env HOME="$reg_home" "$GIT_RECAP" -p all -u "Recap Tester" "$reg_dir/broken"

# -o keeps the permissions of the file, writes through a link, and leaves nothing behind
_o_run() { HOME="$reg_home" "$GIT_RECAP" -p all -u "Recap Tester" -o "$1" "$reg_dir/tools-a" >/dev/null 2>&1; }
mkdir -p "$reg_dir/out"
echo old > "$reg_dir/out/target"; chmod 640 "$reg_dir/out/target"; ln -s target "$reg_dir/out/link"
_o_run "$reg_dir/out/target"
assert_eq "-o keeps the permissions of the file" "$reg_dir/out/target" "$(find "$reg_dir/out/target" -perm 640)"
echo old > "$reg_dir/out/target"
_o_run "$reg_dir/out/link"
assert_eq "-o writes through a symbolic link" "yes 1" \
    "$([[ -L "$reg_dir/out/link" ]] && echo yes) $(grep -c '• feat: one' "$reg_dir/out/target")"
(umask 022; _o_run "$reg_dir/out/new")
assert_eq "-o creates a file with the usual permissions" "$reg_dir/out/new" "$(find "$reg_dir/out/new" -perm 644)"
assert_eq "-o leaves no temporary file" "" "$(find "$reg_dir/out" -name '.*')"
_o_run "$reg_dir/out"
assert_eq "-o on a directory exits 1" "1" "$?"

# User: the token owner's commit email, else the global git email
rm -f "$reg_dir/gl.log"
err=$(GITLAB_TOKEN="gl-secret-123" GL_MOCK_LOG="$reg_dir/gl.log" PATH="$gl_bin" HOME="$reg_home" \
    "$GIT_RECAP" -p all "$gl_url" 2>&1 >/dev/null)
assert_contains "GitLab user defaults to the token owner's commit email" "$err" "User: gl@example.org"
assert_contains "GitLab filters by that email" "$(cat "$reg_dir/gl.log")" "author=gl%40example.org"
mkdir -p "$reg_dir/glhome"
printf '[user]\n\temail = global@example.org\n' > "$reg_dir/glhome/.gitconfig"
err=$(env -u GITLAB_TOKEN -u GL_TOKEN PATH="$gl_bin" HOME="$reg_dir/glhome" "$GIT_RECAP" -p all "$gl_url" 2>&1 >/dev/null)
assert_contains "GitLab user without a token is the global git email" "$err" "User: global@example.org"
mkdir -p "$reg_dir/glhome-empty"
err=$(env -u GITLAB_TOKEN -u GL_TOKEN PATH="$gl_bin" HOME="$reg_dir/glhome-empty" "$GIT_RECAP" -p all "$gl_url" 2>&1 >/dev/null)
assert_eq "GitLab without any user exits 1" "1" "$?"
assert_contains "GitLab without any user says how to set one" "$err" "Could not detect the GitLab user"

# Errors
err=$(GL_MOCK_STATUS=401 _gl_run -p all -u x "$gl_url" 2>&1 >/dev/null)
assert_eq "GitLab exits 1 on an HTTP error" "1" "$?"
assert_contains "GitLab 401 points to GITLAB_TOKEN and glab" "$err" \
    "GitLab rejected the credentials for gitlab.example.org. Set GITLAB_TOKEN (scope read_api) or run: glab auth login --hostname gitlab.example.org"
out=$(GL_MOCK_STATUS=409 _gl_run --team -p all "$gl_url" 2>/dev/null)
assert_eq "GitLab 409 is an error (only GitHub answers it for an empty repository)" "1:" "$?:$out"
err=$(GL_MOCK_STATUS=404 _gl_run --team -p all "$gl_url" 2>&1 >/dev/null)
assert_contains "GitLab 404 reports a missing (or private) project" "$err" \
    "Project not found: a/b/c/proj on gitlab.example.org (private projects need GITLAB_TOKEN)"
err=$(GL_MOCK_STATUS=429 _gl_run --team -p all "$gl_url" 2>&1 >/dev/null)
assert_contains "GitLab 429 reports a rate limit" "$err" "Access denied (rate limit or permissions)"
err=$(_gl_run --team -p all "https://gitlab.example.org/lonely" 2>&1 >/dev/null)
assert_eq "GitLab URL without a group exits 1" "1" "$?"
assert_contains "GitLab URL without a group is reported" "$err" "Invalid GitLab project"

# An empty project has no default branch: empty recap, no commits request
rm -f "$reg_dir/gl.log"
out=$(GL_MOCK_DEFAULT_BRANCH=null GL_MOCK_LOG="$reg_dir/gl.log" _gl_run --team -p all "$gl_url" 2>/dev/null)
assert_eq "GitLab empty project exits 0" "0" "$?"
assert_contains "GitLab empty project gives an empty recap" "$out" "No commits found"
assert_not_contains "GitLab empty project lists no commits" "$(cat "$reg_dir/gl.log")" "/repository/commits"

# A local clone of a GitLab project links its commits to GitLab
_reg_init "$reg_dir/glrepo"
_reg_commit "$reg_dir/glrepo" 2025-01-10 "Recap Tester" "feat: local gitlab commit"
git -C "$reg_dir/glrepo" remote add origin git@gitlab.example.org:a/b/proj.git
out=$(HOME="$reg_home" "$GIT_RECAP" -f markdown -m commits -p all -u "Recap Tester" "$reg_dir/glrepo" 2>/dev/null)
assert_contains "local GitLab clone links commits with /-/commit/" "$out" \
    "](https://gitlab.example.org/a/b/proj/-/commit/$(git -C "$reg_dir/glrepo" log -1 --format=%h))"
git -C "$reg_dir/glrepo" remote set-url origin https://github.com/owner/proj.git
out=$(HOME="$reg_home" "$GIT_RECAP" -f markdown -m commits -p all -u "Recap Tester" "$reg_dir/glrepo" 2>/dev/null)
assert_contains "local GitHub clone links commits with /commit/" "$out" "](https://github.com/owner/proj/commit/"
git -C "$reg_dir/glrepo" remote set-url origin git@bitbucket.org:team/proj.git
out=$(HOME="$reg_home" "$GIT_RECAP" -f markdown -m commits -p all -u "Recap Tester" "$reg_dir/glrepo" 2>"$reg_dir/bb.err")
assert_contains "local clone from an unsupported host is still read" "$out" "feat: local gitlab commit"
assert_not_contains "local clone from an unsupported host has no commit links" "$out" "]("
assert_contains "local clone from an unsupported host is named after its directory" "$(cat "$reg_dir/bb.err")" "Local repo: glrepo"

# Pull and merge request references: the last "(#N)" / "(!N)" of a subject,
# linked to the provider's pull or merge request page
_reg_init "$reg_dir/prrepo"
_reg_commit "$reg_dir/prrepo" 2025-01-10 "Recap Tester" "fix: ticket then pull request (#40) (#42)"
_reg_commit "$reg_dir/prrepo" 2025-01-11 "Recap Tester" "feat: gitlab merge request (!7)"
_reg_commit "$reg_dir/prrepo" 2025-01-12 "Recap Tester" "chore: no reference"
git -C "$reg_dir/prrepo" remote add origin https://github.com/owner/proj.git
_pr_json() {
    HOME="$reg_home" "$GIT_RECAP" -f json -m commits -p all -u "Recap Tester" "$reg_dir/prrepo" 2>/dev/null \
        | jq -r "$1"
}
assert_eq "JSON has the repository web URL" "https://github.com/owner/proj" "$(_pr_json '.url')"
assert_eq "JSON commits link to their commit page" \
    "https://github.com/owner/proj/commit/$(git -C "$reg_dir/prrepo" log -1 --format=%h)" "$(_pr_json '.commits[0].url')"
assert_eq "JSON pr is the last reference of the subject" "#42|42|https://github.com/owner/proj/pull/42" \
    "$(_pr_json '.commits[] | select(.message | startswith("fix:")) | .pr | "\(.ref)|\(.number)|\(.url)"')"
assert_eq "JSON pr is absent without a reference" "null" \
    "$(_pr_json '.commits[] | select(.message | startswith("chore:")) | .pr')"
assert_eq "GitHub repo has no link for a merge request reference" "!7|null" \
    "$(_pr_json '.commits[] | select(.message | startswith("feat:")) | .pr | "\(.ref)|\(.url)"')"
out=$(HOME="$reg_home" "$GIT_RECAP" -f markdown -m commits -p all -u "Recap Tester" "$reg_dir/prrepo" 2>/dev/null)
assert_contains "markdown commit table has a PR column" "$out" "| Date | Hash | PR | Message |"
assert_contains "markdown PR column links the pull request" "$out" "| [#42](https://github.com/owner/proj/pull/42) | fix:"
assert_contains "markdown PR column is empty without a reference" "$out" "|  | chore: no reference |"

git -C "$reg_dir/prrepo" remote set-url origin git@gitlab.example.org:a/b/proj.git
assert_eq "GitLab repo links merge requests" "https://gitlab.example.org/a/b/proj/-/merge_requests/7" \
    "$(_pr_json '.commits[] | select(.message | startswith("feat:")) | .pr.url')"
assert_eq "GitLab repo does not link #N (a GitLab issue)" "null" \
    "$(_pr_json '.commits[] | select(.message | startswith("fix:")) | .pr.url')"
git -C "$reg_dir/prrepo" remote add github git@github.com:owner/mirror.git
assert_eq "GitLab mirror links #N to its GitHub remote" "https://github.com/owner/mirror/pull/42" \
    "$(_pr_json '.commits[] | select(.message | startswith("fix:")) | .pr.url')"
out=$(HOME="$reg_home" "$GIT_RECAP" -f markdown -m commits -p all -u "Recap Tester" "$reg_dir/prrepo" 2>/dev/null)
assert_contains "GitLab mirror markdown links both kinds" "$out" \
    "[!7](https://gitlab.example.org/a/b/proj/-/merge_requests/7)"

# Ticket references: a "#N" right after the conventional prefix and the
# earlier "(#N)" of the subject, linked to issues; a color code is not one
_reg_init "$reg_dir/issuerepo"
_reg_commit "$reg_dir/issuerepo" 2025-01-10 "Recap Tester" "fix(banner): #12 — text in #161616 (#40) (#42)"
git -C "$reg_dir/issuerepo" remote add origin https://github.com/owner/proj.git
_issue_json() {
    HOME="$reg_home" "$GIT_RECAP" -f json -m commits -p all -u "Recap Tester" "$@" "$reg_dir/issuerepo" 2>/dev/null \
        | jq -r '.commits[0] | "\(.pr.ref) \(.pr.url)|" + ([.issues[] | "\(.ref) \(.url)"] | join(","))'
}
assert_eq "JSON issues are the other references, linked to issues" \
    "#42 https://github.com/owner/proj/pull/42|#12 https://github.com/owner/proj/issues/12,#40 https://github.com/owner/proj/issues/40" \
    "$(_issue_json)"

# --pr-repo and git config git-recap.prRepo name the GitHub repository of "#N"
git -C "$reg_dir/issuerepo" remote set-url origin git@gitlab.example.org:a/proj.git
assert_eq "GitLab repo links #N to its own issues only" "#42 null|#12 https://gitlab.example.org/a/proj/-/issues/12,#40 https://gitlab.example.org/a/proj/-/issues/40" \
    "$(_issue_json)"
assert_eq "--pr-repo links #N to that GitHub repository" \
    "#42 https://github.com/up/stream/pull/42|#12 https://github.com/up/stream/issues/12,#40 https://github.com/up/stream/issues/40" \
    "$(_issue_json --pr-repo up/stream)"
git -C "$reg_dir/issuerepo" config git-recap.prRepo cfg/repo
assert_eq "git config git-recap.prRepo links #N to that repository" "#42 https://github.com/cfg/repo/pull/42" \
    "$(_issue_json | cut -d'|' -f1)"
assert_eq "--pr-repo wins over git config" "#42 https://github.com/up/stream/pull/42" \
    "$(_issue_json --pr-repo up/stream | cut -d'|' -f1)"
git -C "$reg_dir/issuerepo" config git-recap.prRepo "not a repo"
err=$(HOME="$reg_home" "$GIT_RECAP" -f json -p all -u "Recap Tester" "$reg_dir/issuerepo" 2>&1 >/dev/null)
assert_contains "invalid git config git-recap.prRepo is reported" "$err" "Ignoring git config git-recap.prRepo"
assert_exit "--pr-repo must be owner/repo" 1 "$GIT_RECAP" -p all --pr-repo "bad" "$reg_dir/issuerepo"
assert_exit "--pr-repo takes a single repository" 1 "$GIT_RECAP" -p all --pr-repo up/stream "$reg_dir/issuerepo" "$reg_dir/prrepo"

# Several identities of the user: repeated -u, or a comma list in the config
_reg_init "$reg_dir/idrepo"
_reg_commit "$reg_dir/idrepo" 2025-01-10 "Recap Tester" "feat: as login"
_reg_commit "$reg_dir/idrepo" 2025-01-11 "Recap Work" "feat: as work identity"
_reg_commit "$reg_dir/idrepo" 2025-01-12 "Someone Else" "feat: not mine"
_id_count() {
    "$GIT_RECAP" -f json -m commits -p all "$@" "$reg_dir/idrepo" 2>/dev/null | jq '.commits | length'
}
assert_eq "one -u finds one identity" "1" "$(HOME="$reg_home" _id_count -u "Recap Tester")"
assert_eq "repeated -u finds every identity" "2" "$(HOME="$reg_home" _id_count -u "Recap Tester" -u "Recap Work")"
mkdir -p "$reg_dir/idhome"
printf '%s\n' 'GIT_RECAP_USER="Recap Tester, Recap Work"' > "$reg_dir/idhome/.git-recaprc"
assert_eq "config GIT_RECAP_USER takes a comma list" "2" "$(HOME="$reg_dir/idhome" _id_count)"
assert_eq "JSON user is the first identity" "Recap Tester" \
    "$(HOME="$reg_dir/idhome" "$GIT_RECAP" -f json -p all "$reg_dir/idrepo" 2>/dev/null | jq -r '.user')"

# A comma inside a name: -u is one identity, and quotes keep a name of the
# config list in one piece
_reg_init "$reg_dir/commarepo"
_reg_commit "$reg_dir/commarepo" 2025-01-10 "Doe, Jane" "feat: by doe"
_reg_commit "$reg_dir/commarepo" 2025-01-11 "Jane Smith" "feat: by smith"
_reg_commit "$reg_dir/commarepo" 2025-01-12 "Recap Tester" "feat: by tester"
_reg_commit "$reg_dir/commarepo" 2025-01-13 "O'Brien, Pat" "feat: by pat"
_comma_list() {
    HOME="$reg_dir/idhome" "$GIT_RECAP" -f json -p all "$@" "$reg_dir/commarepo" 2>/dev/null | jq -r '[.commits[]?.message[9:]] | sort | join(",")'
}
_comma_config() { printf 'GIT_RECAP_USER="%s"\n' "$1" > "$reg_dir/idhome/.git-recaprc"; _comma_list; }
assert_eq "-u keeps a name with a comma in one piece" "doe" "$(_comma_list -u "Doe, Jane")"
assert_eq "-u with a comma can be repeated" "doe,tester" "$(_comma_list -u "Doe, Jane" -u "Recap Tester")"
assert_eq "config: single quotes keep the comma of a name" "doe,tester" "$(_comma_config "Recap Tester, 'Doe, Jane'")"
assert_eq "config: double quotes keep the comma of a name" "doe,tester" "$(_comma_config '"Doe, Jane" , Recap Tester')"
assert_eq "config: a quoted name may hold a quote" "doe,pat" "$(_comma_config "'O'Brien, Pat','Doe, Jane'")"
assert_eq "config: a quote inside a plain name is part of it" "smith,tester" "$(_comma_config "No'One, Jane Smith, Recap Tester")"
assert_eq "config: a plain comma separates" "doe,smith" "$(_comma_config "Doe, Jane Smith")"
err=$(HOME="$reg_home" "$GIT_RECAP" -p all -u " " "$reg_dir/commarepo" 2>&1)
assert_eq "a blank -u is not everybody" "1" "$?"
assert_contains "a blank -u is reported" "$err" "The user given by -u or GIT_RECAP_USER is empty"

# Without -u, the user is who git config names, never the author of the last commit
_detect_list() {
    HOME="$reg_home" PATH="$1" "$GIT_RECAP" -f json -p all "$reg_dir/detect" 2>"$reg_dir/detect.err" \
        | jq -r '"\(.user): " + ([.commits[]?.message] | sort | join(","))'
}
git init -q -b main "$reg_dir/detect"
for detect_row in "mine 2025-01-10 Recap Tester recap@example.invalid" "other 2025-01-11 Jane Doe jane@example.invalid" \
    "near 2025-01-12 Not Me notrecap@example.invalid"; do
    IFS=' ' read -r subject day first last email <<< "$detect_row"
    GIT_AUTHOR_DATE="${day}T12:00:00" GIT_COMMITTER_DATE="${day}T12:00:00" git -C "$reg_dir/detect" \
        -c user.name="$first $last" -c user.email="$email" -c commit.gpgsign=false commit -q --allow-empty -m "$subject"
done
git -C "$reg_dir/detect" config user.email "recap@example.invalid"
assert_eq "only user.email set: its commits, under their name" "Recap Tester: mine" "$(_detect_list "$PATH")"
git -C "$reg_dir/detect" config user.email "nobody@example.invalid"
assert_eq "only user.email set, without commits: nobody else's" "(unknown): " "$(_detect_list "$PATH")"
assert_not_contains "only user.email set: the email is not printed in the recap" \
    "$(HOME="$reg_home" "$GIT_RECAP" -p all "$reg_dir/detect" 2>/dev/null)" "nobody@example.invalid"
git -C "$reg_dir/detect" config --unset user.email
git -C "$reg_dir/detect" config user.name "Jane Doe"
assert_eq "only user.name set: its commits" "Jane Doe: other" "$(_detect_list "$PATH")"
git -C "$reg_dir/detect" config --unset user.name
assert_eq "no identity in git config: nothing is guessed" "" "$(_detect_list "$nogh_bin")"
assert_contains "no identity in git config is reported" "$(cat "$reg_dir/detect.err")" "Could not detect GitHub user"

# Multi-repo: a pull request already counted through a mirror is not counted
# again. The mirror holds it under another hash: only its link tells
_reg_init "$reg_dir/mirror-a"
_reg_commit "$reg_dir/mirror-a" 2025-01-10 "Recap Tester" "feat: shared work (#5)"
_reg_commit "$reg_dir/mirror-a" 2025-01-11 "Recap Tester" "feat: only on a (#6)"
git -C "$reg_dir/mirror-a" remote add origin https://github.com/o/p.git
_reg_init "$reg_dir/mirror-b"
_reg_commit "$reg_dir/mirror-b" 2025-01-09 "Recap Tester" "chore: import"
_reg_commit "$reg_dir/mirror-b" 2025-01-10 "Recap Tester" "feat: shared work (#5)"
_reg_commit "$reg_dir/mirror-b" 2025-01-12 "Recap Tester" "feat: no pull request"
git -C "$reg_dir/mirror-b" remote add origin git@gitlab.example.org:g/p.git
git -C "$reg_dir/mirror-b" remote add github https://github.com/o/p.git
out=$(HOME="$reg_home" "$GIT_RECAP" -f json -p all -u "Recap Tester" "$reg_dir/mirror-a" "$reg_dir/mirror-b" 2>"$reg_dir/mirror.err")
assert_eq "multi-repo: the mirrored pull request has two hashes" "2" \
    "$(for mirror in a b; do git -C "$reg_dir/mirror-$mirror" log --format=%H --grep='(#5)' --fixed-strings; done | sort -u | wc -l | tr -d ' ')"
assert_eq "multi-repo: mirrored pull request counted once" "4" "$(printf '%s\n' "$out" | jq '.stats.total_commits')"
assert_eq "multi-repo: the mirror keeps its own commits" "feat: no pull request,chore: import" \
    "$(printf '%s\n' "$out" | jq -r '.repos[1].commits | map(.message) | join(",")')"
assert_contains "multi-repo: skipped mirror commits are reported" "$(cat "$reg_dir/mirror.err")" \
    "Skipping 1 commit(s) of g/p whose pull request is already in the recap (a mirror)"
git -C "$reg_dir/mirror-b" remote remove github
assert_eq "multi-repo: without a link to the pull request, both commits count" "5" \
    "$(HOME="$reg_home" "$GIT_RECAP" -f json -p all -u "Recap Tester" "$reg_dir/mirror-a" "$reg_dir/mirror-b" 2>/dev/null | jq '.stats.total_commits')"

_reg_init "$reg_dir/norefs"
_reg_commit "$reg_dir/norefs" 2025-01-10 "Recap Tester" "feat: plain"
out=$(HOME="$reg_home" "$GIT_RECAP" -f markdown -m commits -p all -u "Recap Tester" "$reg_dir/norefs" 2>/dev/null)
assert_contains "markdown has no PR column without references" "$out" "| Date | Hash | Message |"
assert_eq "JSON has no url without a web URL" "null" \
    "$(HOME="$reg_home" "$GIT_RECAP" -f json -p all -u "Recap Tester" "$reg_dir/norefs" 2>/dev/null | jq -r '.url')"

# A local branch behind its upstream is reported, with the revision to pass
git clone -q "$reg_dir/norefs" "$reg_dir/behind" 2>/dev/null
_reg_commit "$reg_dir/norefs" 2025-01-11 "Recap Tester" "feat: pushed later"
git -C "$reg_dir/behind" fetch -q origin
err=$(HOME="$reg_home" "$GIT_RECAP" -p all -u "Recap Tester" "$reg_dir/behind" 2>&1 >/dev/null)
assert_contains "behind branch is reported" "$err" "main is 1 commit(s) behind origin/main"
err=$(HOME="$reg_home" "$GIT_RECAP" -p all -u "Recap Tester" "$reg_dir/norefs" 2>&1 >/dev/null)
assert_not_contains "up-to-date branch is not reported" "$err" "behind"
err=$(_gl_run -p all https://codeberg.org/a/b 2>&1 >/dev/null)
assert_eq "remote repo on an unsupported host exits 1" "1" "$?"
assert_contains "remote repo on an unsupported host is reported" "$err" \
    "Unsupported host: codeberg.org (git-recap reads GitHub and GitLab repositories; clone it and pass the local path)"

# Live: a public gitlab.com project, read without a token (no glab on PATH).
# Skipped offline or when gitlab.com cannot be reached.
gl_live_url="https://gitlab.com/gitlab-org/gitlab-runner"
if [[ -z "${GIT_RECAP_OFFLINE:-}" ]] && command -v curl &>/dev/null \
    && curl -sS -f -o /dev/null --max-time 15 "https://gitlab.com/api/v4/projects/gitlab-org%2Fgitlab-runner" 2>/dev/null; then
    live_bin="$reg_dir/live-bin"
    mkdir -p "$live_bin"
    for tool in bash env git jq sed cut tr awk sort uniq wc head tail cat mktemp rm basename date curl; do
        ln -s "$(command -v "$tool")" "$live_bin/$tool"
    done
    out=$(env -u GITLAB_TOKEN -u GL_TOKEN PATH="$live_bin" HOME="$reg_home" \
        "$GIT_RECAP" --team -f json --since 2025-01-06 --until 2025-01-10 "$gl_live_url" 2>"$reg_dir/live.err")
    assert_eq "live GitLab public project exits 0" "0" "$?"
    assert_eq "live GitLab public project lists commits" "true" "$(echo "$out" | jq '.global_stats.total_commits > 0' 2>/dev/null)"
else
    echo "  SKIP: gitlab.com unreachable or offline, skipping the live GitLab public project"
fi

# ---------- Several repositories ----------

echo ""
echo "$(_bold "Periods, time zones and duplicates")"

# _acc_commit <dir> <author date> <committer date> <subject> [author] [email]
_acc_commit() {
    GIT_AUTHOR_DATE="$2" GIT_COMMITTER_DATE="$3" git -C "$1" -c user.name="${5:-Recap Tester}" \
        -c user.email="${6:-recap@example.invalid}" commit -q --allow-empty -m "$4"
}
# _acc_list <options...> → "date subject" of every commit, joined with "|"
_acc_list() {
    HOME="$reg_home" "$GIT_RECAP" -f json "$@" 2>"$reg_dir/acc.err" \
        | jq -r '[(.commits // [])[] | "\(.date) \(.message)"] | join("|")'
}

# A commit made at midnight belongs to the month that starts, not to both
_reg_init "$reg_dir/midnight"
_acc_commit "$reg_dir/midnight" 2025-12-01T00:00:00 2025-12-01T00:00:00 "feat: midnight"
assert_eq "midnight commit is not in the month that ends" "" "$(_acc_list -p 2025-11 "$reg_dir/midnight")"
assert_eq "midnight commit is in the month that starts" "2025-12-01 feat: midnight" "$(_acc_list -p 2025-12 "$reg_dir/midnight")"

# One commit with an old date (wrong clock, rebase that keeps dates) on top of
# the history does not hide the commits below it (needs git 2.37)
_reg_init "$reg_dir/skew"
_acc_commit "$reg_dir/skew" 2025-11-10T12:00:00 2025-11-10T12:00:00 "feat: real"
_acc_commit "$reg_dir/skew" 2020-01-01T12:00:00 2020-01-01T12:00:00 "fix: wrong clock"
if git -C "$reg_dir/skew" log -n 0 --since-as-filter=2020-01-01 &>/dev/null; then
    assert_eq "an old-dated commit does not end the search" "2025-11-10 feat: real" "$(_acc_list -p 2025-11 "$reg_dir/skew")"
else
    echo "  SKIP: git has no --since-as-filter"
fi

# Days are those of the reader, like the period bounds
_reg_init "$reg_dir/zones"
_acc_commit "$reg_dir/zones" 2025-12-01T00:30:00+0900 2025-12-01T00:30:00+0900 "feat: from tokyo"
assert_eq "local: the day shown is in the period" "2025-11-30 feat: from tokyo" "$(TZ=Europe/Paris _acc_list -p 2025-11 "$reg_dir/zones")"
cat > "$mock_dir/commits-zones.json" <<'FIXTURE'
[{"sha": "e000001aaaa", "parents": [{"sha": "p0"}], "author": {"login": "recaptester"},
  "commit": {"message": "feat: just after midnight", "author": {"name": "Recap Tester", "date": "2025-11-30T23:30:00Z"}}}]
FIXTURE
rm -f "$reg_dir/gh.log"
out=$(TZ=Europe/Paris GH_MOCK_LOG="$reg_dir/gh.log" GH_MOCK_COMMITS="$mock_dir/commits-zones.json" \
    _mock_run -f json -p 2025-12 -u recaptester mock/repo 2>/dev/null)
assert_eq "remote: the day shown is the reader's" "2025-12-01" "$(echo "$out" | jq -r '.commits[0].date')"
assert_contains "remote: the period starts at the reader's midnight" "$(cat "$reg_dir/gh.log")" "since=2025-11-30T23:00:00Z&until=2025-12-31T22:59:59Z"
rm -f "$mock_dir/commits-zones.json"
assert_eq "remote: a GitLab offset is converted too" "2025-03-02|2025-02-28" "$(printf '%s' \
    '[{"id":"1111111a","parent_ids":[],"author_name":"A","authored_date":"2025-03-02T10:00:00.000+01:00","message":"x"},
      {"id":"2222222b","parent_ids":[],"author_name":"A","authored_date":"2025-03-01T00:30:00.000+09:00","message":"y"}]' \
    | TZ=UTC jq -r "$(_gl_commit_jq)" | cut -f3 | tr '\n' '|' | sed 's/|$//')"

# Rebased commits keep their author date: one heading per day, newest first
_reg_init "$reg_dir/order"
_acc_commit "$reg_dir/order" 2025-11-10T12:00:00 2025-11-20T12:00:00 "one"
_acc_commit "$reg_dir/order" 2025-11-12T12:00:00 2025-11-20T12:00:01 "two"
_acc_commit "$reg_dir/order" 2025-11-10T13:00:00 2025-11-20T12:00:02 "three"
assert_eq "each day has one heading, newest first" "  2025-11-12|  2025-11-10" \
    "$(HOME="$reg_home" "$GIT_RECAP" -m commits -p 2025-11 "$reg_dir/order" 2>/dev/null | grep -E '^  2025-[0-9-]+$' | tr '\n' '|' | sed 's/|$//')"

# --all-branches: a commit rebased or cherry-picked onto another branch counts
# once; two commits of one branch in the same second are two commits
_reg_init "$reg_dir/copies"
_acc_commit "$reg_dir/copies" 2025-11-01T12:00:00 2025-11-01T12:00:00 "chore: base"
git -C "$reg_dir/copies" checkout -q -b topic
echo x > "$reg_dir/copies/x"; git -C "$reg_dir/copies" add x
_acc_commit "$reg_dir/copies" 2025-11-02T12:00:00 2025-11-02T12:00:00 "feat: x"
git -C "$reg_dir/copies" checkout -q main
_acc_commit "$reg_dir/copies" 2025-11-03T12:00:00 2025-11-03T12:00:00 "fix: twin"
_acc_commit "$reg_dir/copies" 2025-11-03T12:00:00 2025-11-03T12:00:00 "fix: twin"
GIT_COMMITTER_DATE=2025-11-04T12:00:00 git -C "$reg_dir/copies" cherry-pick topic >/dev/null
assert_eq "--all-branches counts a rebased commit once" "2025-11-03 fix: twin|2025-11-03 fix: twin|2025-11-02 feat: x|2025-11-01 chore: base" \
    "$(_acc_list --all-branches -p 2025-11 "$reg_dir/copies")"
assert_contains "--all-branches reports the copy" "$(cat "$reg_dir/acc.err")" "Skipped 1 commit(s) that are rebased or cherry-picked copies"
assert_eq "--all-branches keeps the newer copy" "$(git -C "$reg_dir/copies" rev-parse --short main)" \
    "$(HOME="$reg_home" "$GIT_RECAP" -f json --all-branches -p 2025-11 "$reg_dir/copies" 2>/dev/null | jq -r '.commits[] | select(.message == "feat: x") | .hash')"

# ...while commits that only look alike are kept: same author, second and
# subject on two branches, but another change
_reg_init "$reg_dir/alike"
seq 1 40 > "$reg_dir/alike/list"; printf 'x\000\001' > "$reg_dir/alike/bin"; git -C "$reg_dir/alike" add .
_acc_commit "$reg_dir/alike" 2025-11-01T12:00:00 2025-11-01T12:00:00 "chore: base"
# _alike <branch> <subject> <shell command changing files> : a branch from main with one commit
_alike() {
    git -C "$reg_dir/alike" checkout -q -b "$1" main
    (cd "$reg_dir/alike" && eval "$3" && git add .)
    _acc_commit "$reg_dir/alike" 2025-11-02T12:00:00 "2025-11-0$((RANDOM % 7 + 3))T12:00:00" "$2"
}
_alike file-a "feat: file" 'echo same > a'
_alike file-b "feat: file" 'echo same > b'
_alike line-a "fix: line" 'sed "s/^20$/twenty/" list > l && mv l list'
_alike line-b "fix: line" 'sed "s/^20$/vingt/" list > l && mv l list'
_alike bin-a "fix: binary" 'printf "y\\000\\001" > bin'
_alike bin-b "fix: binary" 'printf "z\\000\\001" > bin'
git -C "$reg_dir/alike" checkout -q main
alike_all="2025-11-02 feat: file|2025-11-02 feat: file|2025-11-02 fix: binary|2025-11-02 fix: binary|2025-11-02 fix: line|2025-11-02 fix: line|2025-11-01 chore: base"
_alike_list() { _acc_list --all-branches -p 2025-11 "$reg_dir/alike" | tr '|' '\n' | sort -r | sort -s -k1,1r -k2 | tr '\n' '|' | sed 's/|$//'; }
assert_eq "--all-branches keeps commits that share author, second and subject only" "$alike_all" "$(_alike_list)"
# The same change next to other lines, further down, is still a copy
{ echo zero; sed 's/^19$/nineteen/' "$reg_dir/alike/list"; } > "$reg_dir/alike/l" && mv "$reg_dir/alike/l" "$reg_dir/alike/list"
git -C "$reg_dir/alike" add list
_acc_commit "$reg_dir/alike" 2025-11-03T12:00:00 2025-11-03T12:00:00 "fix: around"
git -C "$reg_dir/alike" checkout -q -b rebased
sed 's/^20$/twenty/' "$reg_dir/alike/list" > "$reg_dir/alike/l" && mv "$reg_dir/alike/l" "$reg_dir/alike/list"
git -C "$reg_dir/alike" add list
_acc_commit "$reg_dir/alike" 2025-11-02T12:00:00 2025-11-09T12:00:00 "fix: line"
assert_eq "--all-branches counts a rebased commit once when the lines around it changed" "2025-11-03 fix: around|$alike_all" "$(_alike_list)"
assert_contains "--all-branches reports that copy only" "$(cat "$reg_dir/acc.err")" "Skipped 1 commit(s) that are rebased"
# Commits that change nothing: once per branch line, twice on the same line
_reg_init "$reg_dir/empties"
_acc_commit "$reg_dir/empties" 2025-11-01T12:00:00 2025-11-01T12:00:00 "chore: base"
git -C "$reg_dir/empties" checkout -q -b topic
_acc_commit "$reg_dir/empties" 2025-11-02T12:00:00 2025-11-02T12:00:00 "ci: run"
git -C "$reg_dir/empties" checkout -q main
_acc_commit "$reg_dir/empties" 2025-11-02T12:00:00 2025-11-03T12:00:00 "ci: run"
_acc_commit "$reg_dir/empties" 2025-11-02T12:00:00 2025-11-03T12:00:01 "ci: run"
git -C "$reg_dir/empties" merge -q --no-ff -m "Merge topic" topic -s ours 2>/dev/null
assert_eq "--all-branches: an empty commit and its copies" "2025-11-02 ci: run|2025-11-02 ci: run|2025-11-01 chore: base" \
    "$(_acc_list --all-branches -p 2025-11 "$reg_dir/empties")"

# Two copies of one repository in a multi-repo recap: each commit counts once
git clone -q "$reg_dir/copies" "$reg_dir/copies2"
out=$(HOME="$reg_home" "$GIT_RECAP" -f json -p 2025-11 -u "Recap Tester" "$reg_dir/copies" "$reg_dir/copies2" 2>"$reg_dir/acc.err")
assert_eq "multi-repo counts a commit of two clones once" "4|4,0" \
    "$(echo "$out" | jq -r '"\(.stats.total_commits)|\([.repos[].commits | length] | join(","))"')"
assert_contains "multi-repo reports the commits of the second clone" "$(cat "$reg_dir/acc.err")" "Skipping 4 commit(s) of copies2 already in the recap"

# The detected user is matched exactly: by name or email, never as a substring
_reg_init "$reg_dir/max"
git -C "$reg_dir/max" config user.name "Max [x]"
git -C "$reg_dir/max" config user.email "max@example.invalid"
_acc_commit "$reg_dir/max" 2025-11-02T12:00:00 2025-11-02T12:00:00 "feat: mine" "Max [x]" max@home.invalid
_acc_commit "$reg_dir/max" 2025-11-03T12:00:00 2025-11-03T12:00:00 "feat: other name" "Maxime" max@example.invalid
_acc_commit "$reg_dir/max" 2025-11-04T12:00:00 2025-11-04T12:00:00 "feat: not mine" "Max [x] Power" power@example.invalid
_acc_commit "$reg_dir/max" 2025-11-05T12:00:00 2025-11-05T12:00:00 "feat: not mine either" "Climax" climax@example.invalid
assert_eq "detected user: exact name or email" "2025-11-03 feat: other name|2025-11-02 feat: mine" "$(_acc_list -p 2025-11 "$reg_dir/max")"
assert_eq "-u stays a substring" "3" "$(HOME="$reg_home" "$GIT_RECAP" -f json -p 2025-11 -u Max "$reg_dir/max" 2>/dev/null | jq '.commits | length')"

# Line counts do not depend on the user's git config
_reg_init "$reg_dir/renames"
printf 'a\nb\nc\n' > "$reg_dir/renames/a"; git -C "$reg_dir/renames" add a
_acc_commit "$reg_dir/renames" 2025-11-02T12:00:00 2025-11-02T12:00:00 "feat: add"
git -C "$reg_dir/renames" mv a b
_acc_commit "$reg_dir/renames" 2025-11-03T12:00:00 2025-11-03T12:00:00 "refactor: rename"
for acc_config in diff.renames log.showRoot; do
    git -C "$reg_dir/renames" config "$acc_config" false
    assert_eq "line counts with $acc_config=false" "3|0" \
        "$(HOME="$reg_home" "$GIT_RECAP" -f json -p 2025-11 "$reg_dir/renames" 2>/dev/null | jq -r '.stats | "\(.lines_added)|\(.lines_deleted)"')"
    git -C "$reg_dir/renames" config --unset "$acc_config"
done

# A shallow clone is reported: "No commits found" would be a guess there
git clone -q --depth 1 "file://$reg_dir/renames" "$reg_dir/shallow"
err=$(HOME="$reg_home" "$GIT_RECAP" -p 2025-11 -u "Recap Tester" "$reg_dir/shallow" 2>&1 >/dev/null)
assert_contains "a shallow clone is reported" "$err" "is a shallow clone"

# A detected GitLab email filters the commits but is not printed in the recap
for acc_format in text markdown json; do
    out=$(GITLAB_TOKEN="gl-secret-123" PATH="$gl_bin" HOME="$reg_home" "$GIT_RECAP" -f "$acc_format" -p all "$gl_url" "$reg_dir/skew" 2>/dev/null)
    assert_not_contains "detected GitLab email stays out of the recap ($acc_format)" "$out" "gl@example.org"
    assert_contains "detected GitLab user is named instead ($acc_format)" "$out" "Gitlab Tester"
done

# GitHub answers an empty list for an author it does not know
printf '[]\n' > "$mock_dir/commits-none.json"
err=$(GH_MOCK_COMMITS="$mock_dir/commits-none.json" _mock_run -p all -u "Full Name" mock/repo 2>&1 >/dev/null)
assert_contains "a full name on GitHub is reported" "$err" '"Full Name" is not a GitHub login or email'
err=$(GH_MOCK_COMMITS="$mock_dir/commits-none.json" GH_MOCK_FAIL=404 GH_MOCK_FAIL_ON=users/ _mock_run -p all -u no-such-user mock/repo 2>&1 >/dev/null)
assert_contains "an unknown GitHub login is reported" "$err" 'GitHub has no user "no-such-user"'
err=$(GH_MOCK_COMMITS="$mock_dir/commits-none.json" _mock_run -p all -u recaptester mock/repo 2>&1 >/dev/null)
assert_not_contains "a known GitHub login without commits is not" "$err" "GitHub has no user"
rm -f "$mock_dir/commits-none.json"

echo ""
echo "$(_bold "Multi-repo")"

# m1: two commits of Recap Tester (one changes a file) and one of Jane Doe;
# m2: one of each; m3: no commit at all. Jane has her own email (a shared
# email would make them one person in a multi-repo team recap).
multi_m1="$reg_dir/m1" multi_m2="$reg_dir/m2" multi_m3="$reg_dir/m3"
_reg_init "$multi_m1"
_reg_commit "$multi_m1" 2025-01-10 "Recap Tester" "feat: m1 first"
printf 'a\nb\n' > "$multi_m1/file.txt"
git -C "$multi_m1" add file.txt
GIT_AUTHOR_DATE="2025-01-11T12:00:00" GIT_COMMITTER_DATE="2025-01-11T12:00:00" git -C "$multi_m1" commit -q -m "feat: m1 file"
GIT_AUTHOR_EMAIL="jane@example.invalid" _reg_commit "$multi_m1" 2025-01-11 "Jane Doe" "fix: m1 by jane"
_reg_init "$multi_m2"
_reg_commit "$multi_m2" 2025-01-12 "Recap Tester" "feat: m2 only"
GIT_AUTHOR_EMAIL="jane@example.invalid" _reg_commit "$multi_m2" 2025-01-12 "Jane Doe" "docs: m2 by jane"
_reg_init "$multi_m3"
_multi() { HOME="$reg_home" "$GIT_RECAP" "$@"; }
_multi_sole() { _multi "$@" -p all -u "Recap Tester"; }

# Text: global stats over both, per-repo table, sections in argument order
out=$(_multi_sole "$multi_m1" "$multi_m2" 2>"$reg_dir/multi.err")
assert_eq "multi-repo exits 0" "0" "$?"
assert_eq "multi-repo text title" "=== Recap - 2 repos - All time ===" "$(echo "$out" | head -1)"
assert_contains "multi-repo total is the sum of the repos" "$out" "  Total commits:   3"
assert_contains "multi-repo text counts the repos" "$out" "  Repositories:    2"
assert_contains "multi-repo text sums the line counts" "$out" "  Lines added:     +2"
assert_contains "multi-repo text table: first repo" "$out" "  1. m1                             local      2 commits (67%)"
assert_contains "multi-repo text table: second repo" "$out" "  2. m2                             local      1 commits (33%)"
assert_eq "multi-repo text sections in argument order" "--- m1 ---|--- m2 ---" \
    "$(echo "$out" | grep -E '^--- m[0-9] ---$' | tr '\n' '|' | sed 's/|$//')"
assert_contains "multi-repo text section has its mini stats" "$out" "  2 commits, 2 active days, 2025-01-10 → 2025-01-11, +2/-0 lines in 1 files"
assert_contains "multi-repo text section lists its commits" "$out" "    • feat: m2 only"
assert_not_contains "multi-repo keeps the user filter per repo" "$out" "m1 by jane"
assert_contains "multi-repo progress names each repo" "$(cat "$reg_dir/multi.err")" ":: [2/2] $multi_m2"
assert_not_contains "multi-repo shows no user line when it is the same everywhere" "$out" "User: "

# Markdown
out=$(_multi_sole -f markdown "$multi_m1" "$multi_m2" 2>/dev/null)
assert_eq "multi-repo markdown title" "# Recap - 2 repos - All time" "$(echo "$out" | head -1)"
assert_contains "multi-repo markdown global stats" "$out" "| Total commits | 3 |"
assert_contains "multi-repo markdown table" "$out" "| 2 | m2 | local | 1 | 33% |"
assert_eq "multi-repo markdown sections in order, headings demoted" "## m1|### Changes|### Commits|## m2|### Changes|### Commits" \
    "$(echo "$out" | grep -E '^## m[0-9]$|^### ' | tr '\n' '|' | sed 's/|$//')"
out=$(_multi_sole -f markdown -m summary "$multi_m1" "$multi_m2" 2>/dev/null)
assert_not_contains "multi-repo summary mode: no bullets" "$out" "### Changes"
assert_contains "multi-repo summary mode: the section's mini stats line" "$out" $'## m2\n\n1 commits, 1 active days, 2025-01-12 → 2025-01-12'

# JSON: global document, and repos[i] is the single-repo document
out=$(_multi_sole -f json "$multi_m1" "$multi_m2" 2>/dev/null)
assert_eq "multi-repo json globals" "2|All time|Recap Tester|3|2" \
    "$(echo "$out" | jq -r '"\(.repos_count)|\(.period)|\(.user)|\(.stats.total_commits)|\(.stats.lines_added)"')"
for multi_i in 1 2; do
    multi_one=$(_multi_sole -f json "$reg_dir/m$multi_i" 2>/dev/null | jq -S -c .)
    assert_same "multi-repo json repos[$((multi_i - 1))] equals the single-repo json" "$multi_one" \
        "$(echo "$out" | jq -S -c ".repos[$((multi_i - 1))]")"
done
out=$(_multi --team -f json -p all "$multi_m1" "$multi_m2" 2>/dev/null)
assert_same "multi-repo team json repos[1] equals the single-repo json" \
    "$(_multi --team -f json -p all "$multi_m2" 2>/dev/null | jq -S -c .)" "$(echo "$out" | jq -S -c '.repos[1]')"

# Team: the same author is merged across repos
assert_eq "multi-repo team merges an author across repos" "Recap Tester:3,Jane Doe:2" \
    "$(echo "$out" | jq -r '[.contributors[] | "\(.user):\(.stats.total_commits)"] | join(",")')"
assert_eq "multi-repo team global stats" "5|2" "$(echo "$out" | jq -r '"\(.stats.total_commits)|\(.stats.contributors)"')"
out=$(_multi --team -p all "$multi_m1" "$multi_m2" 2>/dev/null)
assert_eq "multi-repo team text title" "=== Team Recap - 2 repos - All time ===" "$(echo "$out" | head -1)"
assert_contains "multi-repo team text global contributors" "$out" $'--- Contributors ---\n\n  1. Recap Tester           3 commits (60%)\n  2. Jane Doe               2 commits (40%)'
out=$(_multi --team -f markdown -p all "$multi_m1" "$multi_m2" 2>/dev/null)
assert_contains "multi-repo team markdown: contributors of a section one level down" "$out" $'## m2\n\n2 commits, 2 contributors, 1 active days, 2025-01-12 → 2025-01-12, +0/-0 lines in 0 files\n\n### Contributors'
assert_contains "multi-repo team markdown: author subsections one level down" "$out" "#### Changes"

# A repo with zero commits keeps its row and section
out=$(_multi_sole -f markdown "$multi_m1" "$multi_m3" 2>/dev/null)
assert_eq "multi-repo with an empty repo exits 0" "0" "$?"
assert_contains "multi-repo empty repo row" "$out" "| 2 | m3 | local | 0 | 0% |"
assert_contains "multi-repo empty repo section" "$out" $'## m3\n\nNo commits found for **Recap Tester** during this period.'
out=$(_multi_sole -f json "$multi_m1" "$multi_m3" 2>/dev/null)
assert_eq "multi-repo empty repo in json" "2|0" "$(echo "$out" | jq -r '"\(.stats.total_commits)|\(.repos[1].commits | length)"')"

# No commits anywhere: the repo list with zeros, no error
out=$(_multi -p 2020-01 -u "Recap Tester" "$multi_m1" "$multi_m2" 2>/dev/null)
assert_eq "multi-repo all empty exits 0" "0" "$?"
assert_contains "multi-repo all empty says so" "$out" $'=== Monthly Recap - 2 repos - January 2020 ===\n\nNo commits found for Recap Tester during this period.'
assert_contains "multi-repo all empty lists the repos" "$out" "  2. m2                             local      0 commits (0%)"
out=$(_multi -f json --team -p 2020-01 "$multi_m1" "$multi_m2" 2>/dev/null)
assert_eq "multi-repo all empty json" "2|0|0" "$(echo "$out" | jq -r '"\(.repos | length)|\(.stats.total_commits)|\(.contributors | length)"')"

# A repo given twice is fetched once; all arguments naming one repo give its own recap
rm -f "$reg_dir/gh.log"
out=$(GH_MOCK_LOG="$reg_dir/gh.log" _mock_run -f json -p all -u recaptester mock/repo "$multi_m1" https://github.com/Mock/Repo 2>"$reg_dir/multi.err")
assert_eq "multi-repo duplicate is fetched once" "1" "$(grep -c '/commits' "$reg_dir/gh.log")"
assert_eq "multi-repo duplicate is listed once" "2|mock/repo,m1" "$(echo "$out" | jq -r '"\(.repos_count)|\([.repos[].repo] | join(","))"')"
assert_contains "multi-repo duplicate is reported" "$(cat "$reg_dir/multi.err")" "Skipping Mock/Repo: already in the recap"
assert_same "multi-repo of one repo twice is its single-repo recap" "$(_multi_sole -f markdown "$multi_m1" 2>/dev/null)" \
    "$(_multi_sole -f markdown "$multi_m1" "$multi_m1/." 2>/dev/null)"

# Mixed providers in one run: each section links with its own commit URL
# (the gh mock, then the GitLab curl mock; the gh mock also needs dirname)
mixed_bin="$reg_dir/mixed-bin"
mkdir -p "$mixed_bin"
ln -s "$(command -v dirname)" "$mixed_bin/dirname"
out=$(env -u GH_TOKEN -u GITHUB_TOKEN -u GITLAB_TOKEN -u GL_TOKEN PATH="$mock_dir/bin:$mixed_bin:$gl_bin" HOME="$reg_home" \
    "$GIT_RECAP" -f markdown -m commits -p all -u "Recap Tester" "$multi_m2" mock/repo "$gl_url" 2>"$reg_dir/multi.err")
assert_eq "multi-repo mixed providers exits 0" "0" "$?"
assert_contains "multi-repo mixed table" "$out" "| 3 | [a/b/c/proj](https://gitlab.example.org/a/b/c/proj) | gitlab | 2 | 50% |"
multi_gh=$(echo "$out" | awk '/^## \[mock\/repo\]/ {on = 1; next} /^## / {on = 0} on')
multi_gl=$(echo "$out" | awk '/^## \[a\/b\/c\/proj\]/ {on = 1; next} /^## / {on = 0} on')
assert_contains "multi-repo GitHub section links with /commit/" "$multi_gh" "[aaaaaaa](https://github.com/mock/repo/commit/aaaaaaa)"
assert_contains "multi-repo GitLab section links with /-/commit/" "$multi_gl" "[1111111](https://gitlab.example.org/a/b/c/proj/-/commit/1111111)"
assert_not_contains "multi-repo GitLab section has no GitHub link" "$multi_gl" "github.com"
assert_not_contains "multi-repo local section has no link" "$(echo "$out" | awk '/^## m2$/ {on = 1; next} /^## / {on = 0} on')" "]("

# Team across providers: one person under a GitHub login and a GitLab name is
# merged in the global contributors only. GitHub: jdoe (commit name "Jane Doe"),
# GitlabTester (merges with GitLab "Gitlab Tester" by normalisation alone),
# octocat (nobody else). GitLab mock: "Gitlab Tester" and "Jane Doe".
cat > "$mock_dir/commits-people.json" <<'FIXTURE'
[
  {"sha": "d000001aaaa", "parents": [{"sha": "p0"}], "author": {"login": "jdoe"},
   "commit": {"message": "feat: jdoe one", "author": {"name": "Jane Doe", "email": "jane@corp.invalid", "date": "2025-03-06T10:00:00Z"}}},
  {"sha": "d000002aaaa", "parents": [{"sha": "p0"}], "author": {"login": "jdoe"},
   "commit": {"message": "feat: jdoe two", "author": {"name": "Jane Doe", "email": "jane@corp.invalid", "date": "2025-03-07T10:00:00Z"}}},
  {"sha": "d000003aaaa", "parents": [{"sha": "p0"}], "author": {"login": "GitlabTester"},
   "commit": {"message": "fix: by the tester", "author": {"name": "G. T.", "email": "gt@corp.invalid", "date": "2025-03-07T11:00:00Z"}}},
  {"sha": "d000004aaaa", "parents": [{"sha": "p0"}], "author": {"login": "octocat"},
   "commit": {"message": "docs: by octocat", "author": {"name": "Octo Cat", "email": "123+octocat@users.noreply.github.com", "date": "2025-03-08T10:00:00Z"}}}
]
FIXTURE
_people_run() {
    env -u GH_TOKEN -u GITHUB_TOKEN -u GITLAB_TOKEN -u GL_TOKEN GH_MOCK_COMMITS="$mock_dir/commits-people.json" \
        PATH="$mock_dir/bin:$mixed_bin:$gl_bin" HOME="$reg_home" "$GIT_RECAP" "$@"
}
out=$(_people_run --team -f json -p all mock/repo "$gl_url" 2>/dev/null)
assert_eq "multi-repo team merges a GitHub login with its GitLab name" "jdoe:3:Jane Doe" \
    "$(echo "$out" | jq -r '.contributors[] | select(.user == "jdoe") | "\(.user):\(.stats.total_commits):\(.aliases | join(","))"')"
assert_eq "multi-repo team merges keys equal once normalised" "GitlabTester:2:Gitlab Tester" \
    "$(echo "$out" | jq -r '.contributors[] | select(.user == "GitlabTester") | "\(.user):\(.stats.total_commits):\(.aliases | join(","))"')"
assert_eq "multi-repo team keeps distinct people apart" "jdoe,GitlabTester,octocat|3" \
    "$(echo "$out" | jq -r '"\([.contributors[].user] | join(","))|\(.stats.contributors)"')"
assert_same "multi-repo team merge leaves repos[i] as the single-repo json" \
    "$(_people_run --team -f json -p all "$gl_url" 2>/dev/null | jq -S -c .)" "$(echo "$out" | jq -S -c '.repos[1]')"
out=$(_people_run --team -p all mock/repo "$gl_url" 2>/dev/null)
assert_contains "multi-repo team text shows the merged person once" "$out" \
    $'--- Contributors ---\n\n  1. jdoe                   3 commits (50%)\n  2. GitlabTester           2 commits (33%)\n  3. octocat                1 commits (17%)'
assert_contains "multi-repo team sections keep their own names" "$out" "  1. Jane Doe               1 commits (50%)"
out=$(_people_run --team -f json -p all --exclude-author jdoe mock/repo "$gl_url" 2>/dev/null)
assert_eq "multi-repo --exclude-author still applies per repo" "GitlabTester:2,Jane Doe:1,octocat:1" \
    "$(echo "$out" | jq -r '[.contributors[] | "\(.user):\(.stats.total_commits)"] | sort | join(",")')"
rm -f "$mock_dir/commits-people.json"

# People are told apart by their email first, then by names that keep their
# accents: "Léa" and "Lía" are two people, "Zoé" and "Zoe" one if they share an
# email, and case, spaces and punctuation do not matter
_person() { _reg_init "$reg_dir/p-$1"; GIT_AUTHOR_EMAIL="$3" _reg_commit "$reg_dir/p-$1" 2025-01-10 "$2" "feat: by $1"; }
_people() {
    local a="$1" b="$2"
    _multi --team -f json -p all "$reg_dir/p-$a" "$reg_dir/p-$b" 2>/dev/null \
        | jq -r '[.contributors[] | "\(.user):\(.stats.total_commits)"] | sort | join(",")'
}
_person lea "Léa" lea@example.invalid
_person lia "Lía" lia@example.invalid
assert_eq "multi-repo team keeps names that differ by their accents apart" "Léa:1,Lía:1" "$(_people lea lia)"
_person zoe1 "Zoé Martin" zoe@example.invalid
_person zoe2 "Zoe Martin" ZOE@example.invalid
assert_eq "multi-repo team merges two spellings with one email" "Zoe Martin:2" "$(_people zoe1 zoe2)"
_person jp1 "Jean-Paul Été" jp@example.invalid
_person jp2 "jean paul Été" jp@work.invalid
assert_eq "multi-repo team ignores case, spaces and dashes" "Jean-Paul Été:2" "$(_people jp1 jp2)"
_person cjk1 "李雷 A" li@example.invalid
_person cjk2 "韩梅 A" han@example.invalid
assert_eq "multi-repo team keeps names in other scripts apart" "李雷 A:1,韩梅 A:1" "$(_people cjk1 cjk2)"
if [[ "$has_en_utf8" == yes ]]; then
    _person cap1 "ÉLODIE N" e@example.invalid
    _person cap2 "Élodie N" e@work.invalid
    assert_eq "multi-repo team folds the case of accented letters" "ÉLODIE N:2" "$(LC_ALL=en_US.UTF-8 _people cap1 cap2)"
fi

# Long repository names keep the text table aligned
multi_long="$reg_dir/a-repository-name-longer-than-thirty-characters"
_reg_init "$multi_long"
_reg_commit "$multi_long" 2025-01-10 "Recap Tester" "feat: long"
out=$(_multi_sole "$multi_m1" "$multi_long" 2>/dev/null)
assert_eq "multi-repo text table aligns a long repo name" \
    "$(printf '  1. %-47s local      2 commits (67%%)|  2. %s local      1 commits (33%%)' m1 "${multi_long##*/}")" \
    "$(echo "$out" | grep -E '^  [0-9]\. ' | head -2 | tr '\n' '|' | sed 's/|$//')"

# Without -u, each provider detects its own user, shown per section
out=$(_mock_run -f markdown -p all "$multi_m2" mock/repo 2>/dev/null)
assert_contains "multi-repo user per section (local)" "$out" $'## m2\n\nUser: **Recap Tester**'
assert_contains "multi-repo user per section (GitHub)" "$out" $'## [mock/repo](https://github.com/mock/repo)\n\nUser: **recaptester**'
assert_eq "multi-repo json has no global user when they differ" "null" \
    "$(_mock_run -f json -p all "$multi_m2" mock/repo 2>/dev/null | jq -c '.user')"

# -b is for one repository; a failing repository stops the whole run
err=$(_multi_sole -b main "$multi_m1" "$multi_m2" 2>&1 >/dev/null)
assert_eq "multi-repo -b exits 1" "1" "$?"
assert_contains "multi-repo -b is reported" "$err" "-b applies to a single repository; with several repos each one uses its default branch"
out=$(GH_MOCK_FAIL=404 _mock_run -p all -u recaptester "$multi_m1" mock/repo 2>"$reg_dir/multi.err")
assert_eq "multi-repo failing repo exits 1" "1" "$?"
assert_eq "multi-repo failing repo prints no partial recap" "" "$out"
assert_contains "multi-repo failing repo is named" "$(cat "$reg_dir/multi.err")" "Could not recap mock/repo (repository 2 of 2)"
assert_contains "multi-repo failing repo keeps the provider error" "$(cat "$reg_dir/multi.err")" "Repository not found: mock/repo"

# -o writes the combined recap
_multi_sole -f markdown -o "$reg_dir/multi.md" "$multi_m1" "$multi_m2" >"$reg_dir/multi.stdout" 2>/dev/null
assert_same "multi-repo -o writes the combined recap" "$(_multi_sole -f markdown "$multi_m1" "$multi_m2" 2>/dev/null)" "$(cat "$reg_dir/multi.md")"
assert_eq "multi-repo -o leaves stdout empty" "" "$(cat "$reg_dir/multi.stdout")"

rm -rf "$reg_dir"

echo ""

# ---------- Agent skill ----------

echo "$(_bold "Agent skill")"

SKILL_DIR="${SCRIPT_DIR}/skills/git-recap"
TOTAL=$((TOTAL + 1))
if cmp -s "$SCRIPT" "$SKILL_DIR/scripts/git-recap.sh"; then
    PASS=$((PASS + 1))
    printf '  %s %s\n' "$(_green "PASS")" "bundled skill script matches script.sh"
else
    FAIL=$((FAIL + 1))
    printf '  %s %s\n' "$(_red "FAIL")" "bundled skill script matches script.sh (run: cp script.sh skills/git-recap/scripts/git-recap.sh)"
fi
skill_md=$(cat "$SKILL_DIR/SKILL.md")
assert_eq "SKILL.md starts with frontmatter" "---" "$(head -1 "$SKILL_DIR/SKILL.md")"
assert_contains "SKILL.md declares its name" "$skill_md" "name: git-recap"
assert_contains "SKILL.md declares a description" "$skill_md" "description: "
# An agent reads the whole file on every recap: options belong in --help
assert_eq "SKILL.md stays under 10 KB" "yes" \
    "$([[ $(wc -c < "$SKILL_DIR/SKILL.md") -le 10240 ]] && echo yes || echo no)"

echo ""

# ---------- Modes, formats and output file ----------

# On fixtures: against a live repository, these passed as "no commits (skip)"
# whenever the period was empty, and could then never fail
_fixture_run() {
    env -u GH_TOKEN -u GITHUB_TOKEN PATH="$mock_dir/bin:$PATH" HOME="$mock_dir" "$GIT_RECAP" -p 2025-03 -u recaptester "$@" mock/repo 2>/dev/null
}
# _sections <options...> → the headings of the recap, joined with "|"
_sections() { _fixture_run "$@" | grep -E '^(---|===|#+) ' | tr '\n' '|' | sed 's/|$//'; }

echo "$(_bold "Mode filtering")"

assert_eq "mode commits: stats and commits only" "=== Monthly Recap - repo - March 2025 ===|--- Stats ---|--- Commits ---" "$(_sections -m commits)"
assert_eq "mode bullets: stats and changes only" "=== Monthly Recap - repo - March 2025 ===|--- Stats ---|--- Changes ---" "$(_sections -m bullets)"
assert_eq "mode summary: stats only" "=== Monthly Recap - repo - March 2025 ===|--- Stats ---" "$(_sections -m summary)"
assert_eq "mode all, the default, with --no-ai: no Summary section" \
    "=== Monthly Recap - repo - March 2025 ===|--- Stats ---|--- Changes ---|--- Commits ---" "$(_sections --no-ai)"

echo ""

echo "$(_bold "Format output")"

assert_eq "markdown format: headings" "# Monthly Recap - repo - March 2025|## Stats|## Changes|## Commits" "$(_sections -f markdown)"
out=$(_fixture_run -f markdown)
assert_contains "markdown format: stats table" "$out" "| Total commits | 1 |"
assert_contains "markdown format: commit links" "$out" "[aaaaaaa](https://github.com/mock/repo/commit/aaaaaaa)"
out=$(_fixture_run)
assert_contains "text format: total commits" "$out" "  Total commits:   1"
assert_contains "text format: bullets" "$out" "  • feat: remote feature"

echo ""

echo "$(_bold "JSON format")"

assert_eq "json has its fields, stats included" "mock/repo|March 2025|recaptester|1|1" \
    "$(_fixture_run -f json -m commits | jq -r '"\(.repo)|\(.period)|\(.user)|\(.stats.total_commits)|\(.commits | length)"')"
printf '[]\n' > "$mock_dir/none.json"
assert_eq "json with no commits is valid" "mock/repo|0|null" \
    "$(GH_MOCK_COMMITS="$mock_dir/none.json" _fixture_run -f json -m commits | jq -r '"\(.repo)|\(.commits | length)|\(.stats)"')"

echo ""

echo "$(_bold "Output file")"

_fixture_run -m commits -o "$mock_dir/recap.txt" > "$mock_dir/stdout.txt"
assert_same "--output writes the recap to the file" "$(_fixture_run -m commits)" "$(cat "$mock_dir/recap.txt")"
assert_eq "--output leaves stdout empty" "" "$(cat "$mock_dir/stdout.txt")"

rm -rf "$mock_dir" "$cli_dir"

# ==============================================================================
# Results
# ==============================================================================

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
if [[ $FAIL -eq 0 ]]; then
    echo "$(_green "All $TOTAL tests passed")"
else
    echo "$(_red "$FAIL/$TOTAL tests failed")"
fi
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""

# Not the count: an exit code is a byte, and 256 failures would be a success
[[ $FAIL -eq 0 ]]
