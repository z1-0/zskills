# Repo gates

What scout checks, what each result means, and how to read the verdict.

## Command

```bash
scripts/scan.sh [--fast] OWNER/REPO
```

`--fast` skips the bot-comment digest (the slowest step).

## Exit codes

| Code | Verdict | Meaning |
|---|---|---|
| 0 | GOOD | Gates clear, rubric readable, responsive queue |
| 1 | BLOCKED | A gate is definitively closed |
| 2 | UNKNOWN | A probe failed; could be hiding a gate |
| 3 | WEAK | Contributes, but with a specific weakness |

**Only GOOD proceeds.** `UNKNOWN` is not a soft pass — a rate-limited probe on
`VOUCHED.td` looks exactly like an absent one if you treat failures as absences.

## Gate fields

Fatal when hit:

| Field | Fatal when |
|---|---|
| `VOUCHED.td` | file exists |
| vouch/spam workflow | a workflow name or body matches `vouch`, `unvouched`, `slop`, `spam` |
| explicit AI ban | CONTRIBUTING/AGENTS says no AI-generated contributions |
| archived | repo is archived |

The vouch check reads workflow bodies, not just names, because a repo can gate
without a `VOUCHED.td` at the root.

## Rubric fields

| Field | Why it matters |
|---|---|
| `AGENTS.md` | The maintainer's instructions to coding agents. CodeRabbit loads it automatically as "code guidelines". Treat it as the grading sheet. |
| `CLAUDE.md` | Same role, Claude-specific. |
| `CONTRIBUTING.md` | Process rules: changelog fragments, labels, test commands. |
| `.github/copilot-instructions.md` | Project conventions and tool usage. |
| `.coderabbit.yaml` | Rare. Read `path_instructions`, `pre_merge_checks`, `slop_detection`. |
| `.greptile/config.json` | Rare. `strictness`, `commentTypes`, custom `rules`. |

A repo with no readable rubric at all is `WEAK`: you would be guessing at the
standard.

## Signal fields

| Field | Reading |
|---|---|
| merged PRs | Total across authors. A floor, not a quality signal. |
| external merge rate (30d) | `metrics.sh`; below 40% is `WEAK`. Bot and internal PRs excluded. |
| external authors in merged sample | `metrics.sh`; below 15/200 external merged is `WEAK`. |
| bot share | `metrics.sh`; informational only, not a filter. |
| open PRs | Over 500 downgrades to `WEAK`; does not drop. Below that, informational. |
| human maintainer response | `scan.sh`; non-author human review/comment on recent 8 merged PRs. None, below 25%, or median over 72h is `WEAK`. |
| median merge hours | Over 168h (7d) is `WEAK`. |
| distinct authors among recent merges | 1 means a closed shop; `WEAK`. |
| recent reviewers | Presence of CodeRabbit/Greptile means AI review is the gate. |

The median is a true median now. An earlier version computed a mean and labelled
it median.

## Bot comment mining

The reviewer's explicit config is usually not in the repo. Its behavior is, in
its past comments. This is the highest-value scan step and almost nobody does it.

```bash
gh api "repos/OWNER/REPO/pulls?state=closed&per_page=30" --jq '.[].number' |
while read n; do
  gh api "repos/OWNER/REPO/pulls/$n/comments" \
    --jq '.[] | select(.user.login|test("coderabbit|greptile|codex|bot")) | .body'
done | sed 's/<[^>]*>//g' | grep -oE '[A-Z][^.]{20,120}\.' | sort | uniq -c | sort -rn | head -25
```

Read the top lines. They are the de facto rubric. If Greptile keeps saying the
code "does not match the rest of the codebase", reuse existing helpers. If
CodeRabbit keeps asking for edge-case tests, write edge-case tests.

Also look for a `CHILL` / `ASSERTIVE` profile line in the bot output — that tells
you the strictness setting.

## Verdict rules

`BLOCKED` — any gate hit. Report and stop.

`UNKNOWN` — any probe failed. Re-run when the API is reachable. Never downgrade
to GOOD.

`WEAK` — no rubric file, no CI running tests, median merge over 7 days, a
single author among recent merges, inactive human maintainer response (none,
below 25%, or median over 72h), or an open PR backlog over 500 (a downgrade,
not a drop). Bot share is never a weakness. Report the specific weaknesses and
ask the user before continuing.

`GOOD` — gates clear, rubric readable, CI runs tests, merge queue responsive,
more than one author landing work.

Before shortlisting, also run `metrics.sh`. `scan.sh` measures the repo's gates
and queue; `metrics.sh` measures whether outside contributors actually merge
there at high volume. A repo that passes `scan.sh` but fails `metrics.sh`
(external merge rate <40%, too few external authors, or one dominant external author) is still a bad target.

Even on `GOOD`, cap the repo at one class of fixes. Do not become a fixture.
