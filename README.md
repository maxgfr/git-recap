# git-recap

Commit recap generator: stats, bullet points and commit lists from git history, with AI-written summaries through an agent skill.

- **CLI** (`git-recap`): deterministic data such as commits, stats, raw bullets in text, markdown or JSON. It never calls an AI model.
- **Agent skill** (`skills/git-recap`): your coding agent (Claude Code, Codex, Cursor, …) runs the CLI, then writes the summary and bullet points with its own model and renders the final recap.

## Installation

### Agent skill

```bash
npx skills add maxgfr/git-recap
```

The skill bundles its own copy of the CLI, so no other install is needed. Then ask your agent:

- "Recap my commits this month on this repo"
- "Team recap of maxgfr/subtool for last month, in French, as markdown in recap.md"
- "Recap of last month across owner/api, owner/web and https://gitlab.com/group/app"
- "What did I ship in 2025? First person."
- "Standup for yesterday" / "Weekly report" / "Release changelog for last month" / "Client activity report for January"

By default, the skill writes in the language you write to it in, and gives two blocks. The first is a short recap, about 600 characters of plain text, made to paste into an activity report. The second is the detailed work list: every commit with its pull request and ticket numbers, linked, grouped by theme by default, or by date, by type or flat on request. Other styles are available: standup, weekly report, release changelog, and the full CLI layout with stats. It also uses commit bodies and changed files to write better summaries than commit subjects alone allow.

Language (`en`, `fr`, …) and voice (`I`, `we`, `neutral` such as "Implementation of…", or `nominal` such as "Mise en place de…") come from your request.

### CLI: Homebrew

```bash
brew install maxgfr/tap/git-recap
```

### CLI: manual

```bash
curl -fsSL https://raw.githubusercontent.com/maxgfr/git-recap/main/script.sh -o /usr/local/bin/git-recap
chmod +x /usr/local/bin/git-recap
```

## Requirements

- `git`
- `gh` (GitHub CLI, authenticated, for remote GitHub repositories)
- `jq` (required for `-f json`, the `curl` fallback and GitLab)
- `curl` (for GitLab projects)

Without `gh`, remote repositories are read through `curl` and the public GitHub API. Set `GH_TOKEN` (or `GITHUB_TOKEN`) to raise the rate limit from 60 to 5000 requests an hour and to read private repositories.

GitLab projects (gitlab.com or a self-hosted instance) are read through the GitLab REST API with `curl`: any `https://<host>/<group>/.../<project>` or `git@<host>:<group>/.../<project>.git` URL whose host is not github.com is assumed to be GitLab, nested groups and browser URLs (`/-/tree/main`) included. Well-known other forges (bitbucket.org, codeberg.org, gitea.com, Azure DevOps, sourceforge.net) are not supported remotely: clone the repository and pass its local path (its commits then have no links). Public projects need no token. For private projects, set `GITLAB_TOKEN` (or `GL_TOKEN`) to a token with the `read_api` scope. If neither is set and `glab` is installed, the token `glab` stores for that host is reused (`glab auth login --hostname <host>`). The token is sent in a header and never appears on a command line.

A token only goes to the host it is for, never to another one that a next page or a redirect points to (those are read without it). `GITLAB_TOKEN` is for the host in `GITLAB_HOST` (or `GL_HOST`) when that is set, as with `glab`, and otherwise for the GitLab host of the repositories given. When they are on several GitLab hosts, set `GITLAB_HOST` or log in to each host with `glab`: without that the token is sent to none of them, with a warning.

## Usage

```
git-recap [OPTIONS] <repo> [<repo>...]

Arguments:
  <repo>              GitHub URL, owner/repo, repo name, SSH URL, GitLab URL
                      (gitlab.com or self-hosted), or local path (.)
                      With several repos: global stats, then one section per repo

Options:
  -u, --user <user>       GitHub username (auto-detected via gh); for GitLab,
                          the commit author name or email. Repeat it for the
                          user's other identities (names or emails)
  -p, --period <period>   Period (default: current-month). Values:
                           current-month, last-month, current-week, last-week,
                           current-year, last-year, all, <N>, YYYY-MM, YYYY
  -m, --mode <mode>       Mode: summary, commits, bullets, all (default: all)
                          (bullets are raw commit messages; summaries come from the skill)
  -f, --format <format>   Format: text, markdown, json (default: text)
  -o, --output <file>     Write output to file
  -b, --branch <branch>   Branch or revision, e.g. main~10..main (default: auto-detected;
                          single repo only)
  --since <YYYY-MM-DD>    Start date (inclusive), instead of -p
  --until <YYYY-MM-DD>    End date (inclusive), instead of -p
  --team                  Team mode: all contributors, grouped by author
  --all-branches          Fetch commits from all branches, tags and HEAD
  --exclude-author <glob> Skip matching authors in team mode (repeatable, case-insensitive)
  --all-commits           Keep bot authors and release commits (skipped by default)
  --pr-repo <owner/repo>  GitHub repository that "#N" references point to, for a
                          mirror without a GitHub remote (single repo only; else
                          git config git-recap.prRepo <owner/repo> in the repo)
  --init                  Initialize configuration
  -h, --help              Show this help
  -v, --version           Show version
```

### Periods

| Period | Description |
|--------|-------------|
| `current-month` | Current month (default) |
| `last-month` | Previous month |
| `current-week` | Current week (Monday to Sunday) |
| `last-week` | Previous week |
| `current-year` | Current year |
| `last-year` | Previous year |
| `all` | All commits ever |
| `<N>` | The current month and the N previous months (`-p 3` in November: August to November) |
| `YYYY-MM` | Specific month (e.g., `2026-01`) |
| `YYYY` | Specific year (e.g., `2025`) |

For any other range, use `--since` and/or `--until` (inclusive dates), e.g. `--since 2026-01-05 --until 2026-01-16` for a sprint.

Weeks run Monday to Sunday. Periods start and end at midnight in your time zone, for remote repositories too, and days are shown in that time zone. A commit belongs to the period of its commit date, the one a merge or a rebase updates, while the day shown is its author date: work written in November and rebased in December is in the December recap, dated November.

Invalid periods and dates (`-p 2026-13`, `--since 2025-02-30`) are rejected before anything is fetched.

### Filtering

Merge commits, bot authors (`*[bot]`, `*-bot`, such as `dependabot[bot]` or `semantic-release-bot`) and release commits (`chore(release): …`, bare version numbers) are skipped by default. The number of skipped commits is reported on stderr. Use `--all-commits` to keep them, and `--exclude-author "<name or glob>"` to leave specific people out of a team recap (a literal name such as `dependabot[bot]` works too).

For local repositories, `-u` is matched against author names and emails as a plain substring; without `-u` or `GIT_RECAP_USER`, your commits are those with exactly your git `user.name` or `user.email` (only the one that is set, when the other is missing). The author of the last commit is never taken for you: without either, git-recap asks `gh`, or stops. For GitHub repositories it is a GitHub login or email. For GitLab projects it is a commit author name or email; without `-u` or `GIT_RECAP_USER`, it is the commit email (or email, or name) of the token's user, and otherwise your global `git config user.email`. `--all-branches` reads local branches, remote-tracking branches, tags and HEAD (not the stash), and, for local repositories, counts a commit that was rebased or cherry-picked onto another branch once. A copy has the same author email, author time, subject and changed lines (the lines around them may differ); anything less is another commit, so a rebase that had to rewrite the change itself to solve a conflict is listed twice. For local repositories, `-b` also takes any revision or range git accepts (`main~10..main`, `HEAD^!`). For GitHub and GitLab repositories, `-b` is a branch, tag or commit SHA, and `--all-branches` reads branches only.

### Team Mode

Generate a recap for all contributors, grouped by author:

```bash
# Team recap on default branch
git-recap --team maxgfr/subtool

# Team recap, all branches, markdown output
git-recap --team --all-branches -f markdown -o recap.md maxgfr/subtool

# Team recap on a specific branch
git-recap --team -b develop maxgfr/subtool
```

### Several repositories

Pass several repositories to get one recap across all of them. GitHub, GitLab (gitlab.com or self-hosted) and local paths can be mixed:

```bash
git-recap -p last-month SocialGouv/egapro \
  https://pic.sg.social.gouv.fr/socialgouv/produits-dnum/travail/egapro-1/egapro-1 \
  SocialGouv/cdtn-admin SocialGouv/code-du-travail-numerique
```

The recap starts with global stats over every repository (plus lines added and deleted when local repositories provide them) and a table with each repository's provider, commits and share. In team mode, a contributors table follows, with each author merged across repositories: by email, then by name, whatever its case, spaces and punctuation, but not its accents ("Léa" and "Lía" are two people). Then each repository gets its own section, in argument order, with its bullets and commits (only its one-line stats with `-m summary`) and commit links to its own host.

Each repository is resolved and fetched on its own, with its own provider, branch and, without `-u`, its own detected user (shown in each section when they differ). `-u`, `-p`, `--since`/`--until`, `-m`, `--team`, `--all-branches`, `--exclude-author` and `--all-commits` apply to every repository. `-b` is for a single repository: with several, each one uses its default branch. A repository given twice is read once. A repository that fails (not found, authentication) stops the whole run with an error naming it: a partial recap is never printed. A repository without commits in the period keeps its row and section.

A pull request reached through two of the repositories, such as a GitLab mirror and its GitHub project, is counted once: in the first repository given. Its commits in the later ones are skipped with a warning on stderr. The match is on the pull request link. The same commit found in two of them (two clones or worktrees, a clone and its remote, a fork) is also counted once.

In JSON, the document has `repos_count`, `period`, `since`, `until`, `user` (when it is the same for every repository), global `stats` (and `contributors` in team mode), and `repos[]`: each element is exactly what `git-recap -f json <that repo>` prints.

## Examples

```bash
# Current month recap
git-recap maxgfr/subtool

# Last month, markdown output
git-recap -p last-month -f markdown -o recap.md maxgfr/subtool

# Current week recap
git-recap -p current-week maxgfr/subtool

# All commits ever
git-recap -p all maxgfr/subtool

# Full year 2025
git-recap -p 2025 maxgfr/subtool

# Custom date range
git-recap --since 2026-01-05 --until 2026-01-16 .

# Specific month, commits only
git-recap -p 2026-01 -m commits maxgfr/subtool

# JSON output
git-recap -f json -m commits maxgfr/subtool | jq .

# Team mode
git-recap --team maxgfr/subtool

# Several repositories, GitHub and GitLab mixed
git-recap -p last-month -f markdown maxgfr/subtool https://gitlab.com/group/project .

# From various URL formats
git-recap https://github.com/maxgfr/subtool
git-recap git@github.com:maxgfr/subtool.git

# GitLab: gitlab.com or self-hosted, nested groups, browser URLs
git-recap https://gitlab.com/group/project
git-recap git@gitlab.com:group/project.git
GITLAB_TOKEN=glpat-... git-recap https://gitlab.example.org/group/subgroup/project/-/tree/main

# Local repo
git-recap .

# Also works as a git subcommand
git recap maxgfr/subtool
```

## Output Formats

### Text (default)

The title names the kind of period: `Daily`, `Weekly`, `Monthly` or `Yearly Recap`, and plain `Recap` for any other range (several months, `all`, custom dates). `--team` recaps are titled `Team Recap`.

```
=== Monthly Recap - subtool - March 2026 ===

--- Stats ---

  Total commits:   34
  Active days:     6
  Avg per day:     5.7
  Longest streak:  4 day(s)
  First commit:    2026-03-06
  Last commit:     2026-03-13
  Busiest day:     2026-03-08 (14 commits)
  Busiest weekday: Sunday

--- Changes ---

  • fix: translate text-only
  ...

--- Commits ---

  2026-03-13
    7354b0c  fix: translate text-only
  ...
```

### Markdown

Stats table, bullet list, and commit table. Hashes link to the commit on GitHub or GitLab (`/-/commit/`) for remote repositories, and for local repositories whose `origin` points to one of them. A `|` inside a table cell is written as `\|`.

When subjects reference pull or merge requests, the commit table gains a `PR` column with the last reference of each subject, the one a squash merge appends. `(#N)` links to a GitHub pull request and `(!N)` to a GitLab merge request. In a local clone whose `origin` is on GitLab and that also has a GitHub remote (a mirror), `(#N)` links to that GitHub repository. Otherwise a reference that has no page on the provider, such as `(#N)` on GitLab, is shown without a link.

A mirror whose clone has no GitHub remote can name the GitHub repository its `#N` references point to:

- `--pr-repo owner/repo` for one run, on a single repository;
- `git config git-recap.prRepo owner/repo` inside the local clone, which also works in multi-repository recaps.

### JSON

Structured output with `repo`, `url` (when the repository has a web page), `period`, `since`, `until`, `stats`, `bullets[]` and `commits[]` fields. In team mode, it has `global_stats` and `contributors[]`.

Each commit has `hash`, `message`, `date` and `body`, plus `url` (its commit page) when the repository has one, and `pr` (`ref`, `number`, `url`) when its subject references a pull or merge request, following the same rules as the `PR` column (`url` is `null` without a page). `issues` lists the subject's other references (`ref`, `number`, `url`): a `#N` right after the conventional prefix (`fix(x): #12 — …`) and the earlier `(#N)` of the subject. They link to the issue page of the same repository. For local repositories, it also has `files[]` (`path`, `additions`, `deletions`) with `additions`/`deletions` totals, and stats gain `lines_added`, `lines_deleted` and `files_changed`. This is what the agent skill reads. It adds `summary` (and `team_summary`) and rewrites `bullets`.

With the skill, the agent inserts a Summary section and rewritten bullets into these same layouts.

## Errors

When a local branch is behind its upstream as of the last fetch, a warning on stderr says by how many commits and which revision to pass with `-b` (for example `-b origin/main`): commits merged through pull requests since the last pull would otherwise be missing.

A missing repository or branch, a rate limit, an authentication problem or a failing `git log` stops git-recap with a message on stderr and exit code 1. So does a page of results that fails or comes back empty after others were read, and any text tool (`sort`, `awk`, `jq`…) that fails: a partial recap is never printed. The file given to `-o` is only replaced at the end, in one step, once the whole recap succeeded; after an error it still holds the previous report. A shallow clone, or a GitHub user that does not exist, is reported on stderr. "No commits found" (exit 0) otherwise only means that the period really has no matching commits.

## Configuration

Run `git-recap --init` to create `~/.git-recaprc`:

```bash
GIT_RECAP_USER="maxgfr"
GIT_RECAP_FORMAT="text"
```

Run again, it offers the current values: an empty answer keeps them, an answer changes that setting only, and the other lines of the file stay. Without any answer (`git-recap --init </dev/null`), an existing file is left as it is.

`GIT_RECAP_USER` also takes a comma-separated list, such as `"maxgfr, Max Golfier, max@work.example"`. The first entry is the user, and commits by any of the others are theirs too, just as with a repeated `-u`. A name that holds a comma goes in quotes: `"maxgfr, 'Doe, Jane', max@work.example"`. On the command line, each `-u` is one identity and its commas belong to the name (`-u "Doe, Jane" -u max@work.example`).

## License

MIT
