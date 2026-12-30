---
name: oss-scout
description: >
  Manual-only target selection: pick which open source repos to contribute
  to, for a goal. Scores candidates on domain fit, gate risk, maintainer
  responsiveness, and whether the repo's contributor list is visible enough
  to be worth credit. Invoke explicitly to build a ranked shortlist.
disable-model-invocation: true
metadata:
  opencode/autoinvoke: false
---

# Target selection

Input: a goal. Output: a ranked shortlist of repos, each with a verdict, a
domain-fit note, and the specific contribution surface available.

This skill does not write code. It decides **where** code is worth writing.

## Why this is separate from fixing

The two decisions have different failure modes.

- Choosing wrong: you spend a month becoming the top contributor of a repo
  nobody reads, or you get blocked by a vouch gate on PR #1.
- Fixing wrong: you submit an unverified diff and burn a maintainer's hour.

A single pipeline hides the first failure inside the second. Keep them apart, and
record the selection reasoning so it can be reviewed.

## What "recognized" actually requires

Merged PR count is not recognition. Four things have to be true:

| Requirement | Why |
|---|---|
| The repo is in the user's target domain | Credit does not transfer across domains |
| The contributor list is visible and read | A merge in a 40-star repo is invisible |
| A human maintainer reads the work | Bot-merged PRs build no relationship |
| The contribution is attributable and verifiable | A squash-merge that loses authorship is worth nothing |

The fourth is the one people miss. Check `graphs/contributors` and whether the
repo squash-merges with the author preserved.

## The loop

```
1 goal      -> what domain, what kind of visibility
2 pool      -> build a candidate list from merged-PR evidence, not stars
3 throughput -> external merge rate x external author diversity (30d window)
4 score     -> four axes, printed as a table
5 verify    -> gate check on the top candidates only
6 shortlist -> 3-5 repos with a named contribution surface each
```

---

## Step 1 — Pin the goal

Ask for, or infer:

- **Domain**: which field. "AI/agents/LLM tooling" is a domain. "open source" is not.
- **Visibility target**: does the user want a named contributor slot in a
  well-known project, or depth in a small one? These pick different repos.
- **Time budget**: hours per week. Determines whether a 100k-star repo with a
  3-week review queue is viable.
- **Language comfort**: a repo in a language the user cannot debug is a trap.

Write these down before scoring. Without them the ranking is arbitrary.

## Step 2 — Build the pool

Build the pool from **who merges outside PRs**, not from stars. Star-first
discovery returns the popular products, and their PR queues are saturated or
maintainer-only.

Sources that work:

```bash
# repos where outside contributors recently landed work
gh api -X GET search/issues \
  -f q='type:pr is:merged -author:app/dependabot created:>2026-11-01' \
  -f per_page=50 --jq '.items[] | .repository_url' | sort -u

# active repos in a topic (use only to seed, then verify throughput)
gh api -X GET search/repositories \
  -f q='topic:ai-agents pushed:>2026-10-01 stars:>500' \
  -f sort=updated -f per_page=50 \
  --jq '.items[] | "\(.full_name)\t\(.stargazers_count)\t\(.pushed_at[0:10])"'
```

Add the repos the user already uses. A tool you run daily is a better target than
a tool you found in a list: you have real failure cases and you can debug them.

Filter out non-product repos (`awesome-*`, `*-skills`, `-templates`, link lists)
before measuring: they pass throughput but have no code surface worth owning.

REST search is capped at 30 requests/min. Do not fan it out across dozens of
candidates; the metric, scan and issue-check scripts below use GraphQL or core
REST endpoints instead. Resolve renamed repos through `repos/O/R`; an old name
redirects there but fails as a search qualifier.

Target 20–40 candidates before measuring.

**Do not** pick targets from `good first issue` / `help wanted` lists. That is
the opposite of the high-merge pipeline: issues are claimed, have competing PRs,
and are front-end UX work. Hunt the bug yourself (see `oss-patch`), then open a
PR. A repo can be a target even with no open issues at all.

## Step 3 — Measure throughput before scoring

```bash
scripts/metrics.sh [--days 90] [--sample 200] [--refresh] [--no-cache] OWNER/REPO
```

Reports merge rate (`merged / (merged + unmerged closed)` over the window), a
sample of merged-PR authors, non-bot distinct authors, bot share, top-author
share, and open PR count. A backlog over 500 downgrades the verdict;
below that the count is informational.
Exit codes: `0` OK, `2` probe failed (UNKNOWN), `3` WEAK. Results are stored
under `~/.local/state/oss-skills/scout/metrics` and reused for 6 hours.
`OSS_SKILLS_STATE` overrides the state root; `OSS_SCOUT_CACHE` and
`OSS_SCOUT_CACHE_TTL` override the scout directory and TTL. `--refresh`
bypasses the read, `--no-cache` bypasses both read and write.

List repos already measured and passing (cached verdict OK), sorted by merge
rate. Use the `oss-list` skill (`/skill:oss-list`, or `/skill:oss-list --all`
to include WEAK repos with their first warning); it reads the same cache
without calling the API.

The headline merge rate alone is not enough. Internal syncs and bots inflate it:
`openai/codex` shows 99.6% with 200/200 authors from `app/copyberry`. Check the
sample every time. Bots are identified by the API account type, not only by a
`[bot]` suffix.

Drop the repo when `metrics.sh` reports any of:

- fewer than 5 external merged PRs in 30 days (scales with `--days`)
- external merge rate below 40%
- too few external authors: 15 per 200 external merged PRs, scaled down for
  smaller samples (printed as `external_min`, minimum 3)
- one external author accounts for >70% of external merges (only checked
  when there are at least 10 external merged PRs)
- open PR backlog over 500 (a downgrade, not a drop: weigh it against
  domain fit and ask the user before continuing)

Bot share is never a reason to drop a repo. A backlog over 500 downgrades
the verdict but does not drop it: a large queue is still fine when outside
humans keep merging, so weigh the downgrade against domain fit and ask the
user before continuing.

A repo that passes this step is one where an outside contributor actually gets
merged. Only then spend time on the four-axis score.

## Step 4 — Score four axes

```bash
scripts/targets.sh candidates.txt
```

Reads `owner/repo` per line, prints a scored table. See
`references/targeting.md` for what each axis measures and how to weight it.

| Axis | Question it answers |
|---|---|
| **Domain fit** | Is this in the user's field, and does its README/topics say so? |
| **Visibility** | Will a merge here be seen, attributed, and listed? |
| **Responsiveness** | Does a human merge outside PRs in days, not months? |
| **Access** | Can an outside agent contribute at all, today? |

Weight visibility and responsiveness above raw stars. A 9k-star repo with a
2-day merge latency and a named maintainer beats a 150k-star repo with a bot
queue and a vouch gate.

## Step 5 — Verify the top candidates

Only the top 5–8. Run the gate check:

```bash
scripts/scan.sh --fast OWNER/REPO
```

Exit codes: `0` GOOD, `1` BLOCKED, `2` UNKNOWN, `3` WEAK.

- `BLOCKED` — drop it.
- `UNKNOWN` — a probe failed. Re-run when the API is reachable; do not treat it
  as a pass.
- `WEAK` — report the weakness and let the user decide.

`scan.sh` also measures human maintainer response on recent merged PRs (a human
other than the PR author reviewing or commenting before merge). It triggers
`WEAK` when none of the sampled PRs got a human response, when fewer than 25%
did, or when the median first response is over 72h.

Do not spend gate-check time on candidates that scored low anyway.

## Step 6 — Shortlist

Produce 3–5 repos. For each, name the **contribution surface** — the specific
kind of work that is welcome there. Not "I will fix bugs". Instead:

> `owner/repo` — accepts input-validation fixes in the daemon; three merged in the
> last 30 days, all one-file with a regression test. Reviewer is the maintainer
> directly, median 9h. Not vouch-gated.

A surface you cannot name is a repo you have not understood.

## Output format

| Repo | External merge rate (30d) | External authors | Maintainer response | Domain | Surface |
|---|---|---|---|---|---|
| a/b | 78% | 24 | 5/8, 8h | agent-memory | parser edge cases |
| c/d | 66% | 40 | 8/8, 3h | coding-agent | provider fixes |

Then one paragraph per shortlisted repo: why it is worth the user's time, what
the first contribution should be, and what would make you drop it.

Before naming an issue as the work item, verify all three:

1. no one is assigned and no claim comment exists
2. no open PR references the issue
3. the issue is not already solved by a merged PR

```bash
scripts/verify-issue.sh OWNER/REPO ISSUE
```

Prints `CLAIMABLE` (exit 0), `BLOCKED` (exit 1) or `UNKNOWN` (exit 2, use
this when a probe fails — never treat it as clear). It checks the assignee,
claim-like comments, and cross-referenced open PRs. Check merged PRs separately
before writing code.

If any fails, drop the issue and hunt a fresh bug instead.

## Handoff

The shortlist goes to `oss-patch`, which does the actual work on **one** repo. Do
not run fix work inside this skill.

Keep the shortlist and the reasoning that produced it in the conversation, so
the choice can be reviewed later.
