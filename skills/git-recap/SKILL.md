---
name: git-recap
description: Generate a work recap from git commits — a written summary plus clean bullet points linked to their pull requests and commits, for one person or a whole team, over a period (this month, last week, a year...). Use when the user asks for a recap, standup update, weekly report, release changelog, client/activity report (CRA), invoice or timesheet detail, or "what did I/we do" over a period on one or several local, GitHub or GitLab repositories.
---

# git-recap

The `git-recap` CLI collects commits and stats deterministically and never calls an AI model. **You** write the summary and bullet points, then hand back the final recap.

## 1. Find the CLI

Use `git-recap` if it is on the `PATH`. Otherwise use the copy bundled with this skill: `bash <skill-dir>/scripts/git-recap.sh`. Requirements: `git` and `jq`, plus an authenticated `gh` for remote GitHub repositories, and `curl` for GitLab projects (private ones need `GITLAB_TOKEN` with the `read_api` scope, or a `glab` login for that host).

## 2. Map the request to flags

| Request | Flag |
|---------|------|
| Repository (default: current directory `.`) | `<repo>`: local path, `owner/repo`, GitHub URL, SSH URL, GitLab URL (gitlab.com or self-hosted, nested groups) |
| Several repositories | `<repo> <repo>...` in one run (providers can be mixed; `-b` is then not allowed) |
| Period (default `current-month`) | `-p current-month\|last-month\|current-week\|last-week\|current-year\|last-year\|all\|<N months>\|YYYY-MM\|YYYY` |
| Custom range (sprint, billing period, "since Monday"...) | `--since YYYY-MM-DD [--until YYYY-MM-DD]` (inclusive; not combined with `-p`) |
| Specific author | `-u <user>` (auto-detected otherwise; a commit author name or email for GitLab) |
| Whole team, grouped by author | `--team` |
| Leave someone out of a team recap | `--exclude-author <glob>` (repeatable, case-insensitive) |
| Branch / all branches | `-b <branch>` / `--all-branches` |
| Keep bots and release commits (skipped by default) | `--all-commits` |

For relative dates ("yesterday", "since Monday"), compute the absolute dates yourself and pass `--since`/`--until`.

Writing options come from the request, not from the CLI:

- **Language**: the user's language, or the one they ask for (default English).
- **Voice**: `neutral` by default. Use `nominal` by default for French team recaps, `I` when they want first person, `we` when they want team voice.
- **Output format**: `markdown` by default in chat, or `text` / `json` when asked.

## 3. Collect the data

Run the CLI read-only and never modify the repository (no pull, no checkout). stdout is the data; stderr carries diagnostics such as the detected user, branch and period. Read stderr:

- `!! main is N commit(s) behind origin/main`: the local branch is stale, and work merged through pull requests since the last pull is missing. Run again with `-b origin/main` (single repository) or `--all-branches` (several repositories).
- `!! No commits found for <user>`: before reporting an empty period, check that the user does not commit under other names or emails (`git -C <dir> log --since=<since> --format='%an <%ae>' | sort | uniq -c`). If they do, run again with `-u` set to the matching identity.

```bash
git-recap -f json -m all -p <period> [-u <user>] [--team] [-b <branch>|--all-branches] <repo> [<repo>...]
```

With several repositories, pass them all in one run. The JSON then has `repos_count`, `period`, `since`, `until`, `user` (when the same everywhere), global `stats` (plus `contributors` in team mode), and `repos[]`: one single-repository document per repository, as described below.

- In single-user mode, the JSON has `repo`, `period`, `since`, `until`, `user`, `stats`, `bullets[]` (raw messages) and `commits[]`.
- In team mode, it has `global_stats` plus `contributors[]`, each with `user`, `stats`, `bullets[]` and `commits[]`.
- Each commit has `hash`, `message` (subject), `date` and `body`. For local repositories it also has `files[]` (`path`, `additions`, `deletions`), `additions` and `deletions`. Stats then include `lines_added`, `lines_deleted` and `files_changed`.
- Links: each repository document has `url` (its web page) when its host is known, and each commit has `url` (its commit page). A commit whose subject references a pull or merge request has `pr`: `ref` (`#42` or `!7`), `number` and `url`. `pr` is the **last** reference of the subject, which is the pull request a squash merge appends; earlier references (`fix: … (#40) (#42)`) are tickets or the original pull request of a backport. `pr.url` is `null` when the provider has no page for that kind of reference, such as `#N` in a GitLab project that is not a mirror of a GitHub one. Then show the bare `ref` and never build a URL yourself.
- With `--all-branches`, commits can come from branches that are not merged yet. When the recap is used for billing or reporting, check each commit against the default branch of **every** remote, not only `origin`. A repository mirrored between two forges (GitLab `origin` and a `github` remote, for example) gets its pull requests merged on one side and synced to the other under new hashes, so a commit merged on GitHub is never an ancestor of the GitLab branch. Count a commit as merged when one of these succeeds:
  - `git -C <dir> merge-base --is-ancestor <hash> <remote>/<default>`, for each remote in `git -C <dir> remote`;
  - `<default>` is that remote's `HEAD` (`git -C <dir> rev-parse --abbrev-ref <remote>/HEAD`), else `main`, `master` or `dev` when they exist.

  Flag the other commits, with the state of their pull request when `gh pr view <number> -R <owner/repo> --json state,baseRefName` can tell (open, or merged into another branch).
- Merge commits, bot authors (`*[bot]`, `*-bot`) and release commits (`chore(release)…`, bare version numbers) are already filtered out.
- If `commits` / `contributors` is empty, say that no commits were found for the period and stop. Never invent commits. With several repositories, stop only when every repository is empty; otherwise say which ones had no commits.

Use the bodies and changed files to understand **why** and **where** a change happened. Do not copy them verbatim. Terse subjects like "fix: typo" or "wip" become meaningful when read with their body and files.

## 4. Write the content

**Summary**: 3–5 sentences suitable for a report. Synthesize by themes (features, bug fixes, refactoring, documentation, infrastructure, etc.) in a professional tone. Do not list individual commits; give a high-level overview of what was accomplished. In team mode, write one overall team summary for a project manager (major achievements, overall direction) and one summary per contributor. With several repositories, write one global summary across them first, then a short summary (1–3 sentences) per repository from its `repos[]` entry.

**Bullet points**: rewrite the commit messages as clean, readable bullets.
- One bullet per commit, preserving the order of the commit messages.
- Do not group, merge or deduplicate entries: every commit must appear.
- Rephrase in clear, professional language.
- Remove conventional commit prefixes (`feat:`, `fix:`, `chore:`, etc.) and the trailing `(#N)` references: the reference goes in the links, not in the sentence.
- No headers or categories, just the items.
- In markdown, end each bullet with its links, taken from the JSON and never invented: ` ([#42](<pr.url>) · [a1b2c3d](<commit url>))`. Use the bare `#42` when `pr.url` is `null`, and only the commit link when there is no `pr`. In text output, end the bullet with ` (#42)` when there is a `pr`.

**Voice**:
- `I`: first-person singular, presenting the work as the author's own accomplishments.
- `we`: first-person plural, presenting the work as team accomplishments.
- `neutral`: noun-based impersonal style. Each item starts with an action noun ("Implementation of the home page", "Optimization of build times", "Setup of CI/CD pipeline"). Never use first-person pronouns.
- `nominal`: French noun-based style ("Mise en place de la page d'accueil", "Optimisation des temps de build", "Intégration des retours designer"). Never use *je*, *nous*, *j'ai*. Keep it concise and suitable for a project status report.

## 5. Recap styles

Default to the standard recap (summary plus one bullet per commit, rendered as in step 6). When the request matches one of these styles, use it instead. The step 4 voice and language rules still apply, and you still never invent work.

- **Standup** ("standup", "daily", "what did I do yesterday"): default period is the previous working day (Friday on a Monday), via `--since/--until`. Output: **Yesterday**, 3–6 short bullets, grouping related commits is allowed here. Then **Today** and **Blockers**, which are left for the user to fill in unless they told you. Keep it under ~120 words.
- **Weekly report** ("weekly", "this week"): `-p current-week` or `-p last-week`. Output: a 2–3 sentence overview, then bullets grouped under **Shipped**, **Fixed**, **In progress** (wip/draft/partial commits) and **Maintenance** (chore, ci, deps, docs), plus one line of key stats (commits, active days, lines changed when available).
- **Release changelog** ("changelog", "release notes"): conventional-commit sections **Features**, **Fixes**, **Performance**, **Refactoring**, **Documentation**, **Other**. Use one bullet per user-visible change (merging duplicates is allowed here), with the commit hash in parentheses. Put **Breaking changes** first when a body contains `BREAKING CHANGE`.
- **Activity report and invoice detail** ("CRA", "compte rendu d'activité", "activity report", "client report", "invoice", "billing", "timesheet", "facture", "détail pour la facture"). These are two documents with two readers, so produce two separate blocks that can each be copied on their own. Write both by default; write only the one the user names when they ask for just the activity report (CRA) or just the invoice detail.
  1. **Short summary (activity report / CRA)**: for a non-developer reader, usually pasted into a form field that cuts long text. Plain text, no headings and no tables: one opening line, then 4–6 lines with one theme each, then one line of totals (commits, active days, date range). Stay under ~600 characters. Describe themes and outcomes, not files, commits or pull request numbers, and leave out internal chores (ci, deps, refactors, agent tooling). With several repositories, write one summary across all of them.
  2. **Exhaustive list (invoice detail)**: every commit, internal chores included, since this is what gets billed. Write one line per commit: `- [#42](<pr.url>) : <rewritten description> (DD/MM)`. Use the commit link (`[a1b2c3d](<url>)`) when there is no `pr`, and say so ("direct commit, no pull request"). Never merge two commits into one line, and check that the line count matches the commit count.
  3. **Notes** after the list, kept short:
     - which number was kept when a subject carries several (the last one, the merged pull request);
     - which commits are not on a default branch yet (step 3);
     - which commits appear in the list but not in the summary.

  **Layout of the exhaustive list**: the default is **by theme**. Make one section per repository with its commit count in the heading. Inside it, use sub-headings for themes drawn from the work itself (for example "Simulators", "Accessibility (RGAA)", "SEO", "Search", "Maintenance and tooling"), each with its count, ordered by size. Inside a theme, list the oldest commit first. Every commit sits in exactly one theme. Use the user's own words when they ask for another layout:
  - **by date**: sub-headings per day, or per week for long periods, oldest first;
  - **by type**: Features, Fixes, Maintenance (ci, chore, deps, docs, refactor, test);
  - **flat**: one list per repository, oldest first, no sub-headings.

  End the reply with one line naming the other layouts, so the user can pick one.

## 6. Render the output

Reuse the CLI's own layout so stats tables and commit links stay identical:

- **markdown / text**: run the same command with `-f markdown` or `-f text`. In that output:
  - Keep the `Commits` table as the CLI prints it: it already links every commit and, when subjects reference pull or merge requests, has a `PR` column with their links.
  - Insert a `## Summary` section (text: `--- Summary ---`) right after the stats section.
  - In team mode, insert `## Team Summary` (text: `--- Team Summary ---`) after the overview, and a per-contributor `### Summary` (text: `  Summary:`) before each contributor's changes.
  - Replace each raw item of the `Changes` lists with your rewritten bullet and its links (step 4), keeping the same order and count.
  - With several repositories, insert the global `## Summary` (text: `--- Summary ---`) after the `Repositories` table (after `Contributors` in team mode), and each repository's `### Summary` (text: `  Summary:`) right after its one-line stats. Rewritten bullets go in each repository's `### Changes` (text: `  Changes:`).
- **json**: take the JSON from step 3. Add `summary` and replace `bullets` with your bullets. In team mode, add a top-level `team_summary` and a `summary` per contributor. With several repositories, add a top-level `summary` and apply these rules to each `repos[]` entry.

A single-repository markdown recap then reads:

```markdown
# Monthly Recap - proj - November 2026

## Stats

| Metric | Value |
|--------|-------|
| Total commits | 2 |
| ... | ... |

## Summary

Hardening of the checkout flow and faster search results.

## Changes

- Validation of the payment form before submission ([#42](https://github.com/owner/proj/pull/42) · [a1b2c3d](https://github.com/owner/proj/commit/a1b2c3d))
- Caching of search results ([e4f5a6b](https://github.com/owner/proj/commit/e4f5a6b))

## Commits

| Date | Hash | PR | Message |
|------|------|----|---------|
| 2026-11-20 | [a1b2c3d](https://github.com/owner/proj/commit/a1b2c3d) | [#42](https://github.com/owner/proj/pull/42) | fix(checkout): validate the payment form (#42) |
| 2026-11-18 | [e4f5a6b](https://github.com/owner/proj/commit/e4f5a6b) |  | perf(search): cache results |
```

The styles of step 5 have their own layout and do not reuse this one, but they keep the same links.

If the user asked for a file, write the final recap there. Otherwise show it in the reply.
