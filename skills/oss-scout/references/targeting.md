# Targeting criteria

How to read the four axes, and why the weights are what they are.

## Step 0 — Throughput (hard filter)

Before the four axes, run `scripts/metrics.sh OWNER/REPO`. A repo only earns
attention when outside contributors actually get merged there.

```
merge rate (last 90d) = merged / (merged + unmerged closed)
non-bot distinct authors in a 200-PR merged sample
bot share of that sample
open PR backlog
```

The headline merge rate is easy to inflate. Internal syncs and bots produce
99% rates with one author. Sample the merged PR authors every time and reject:

- zero merges in 90 days
- merge rate below 50%
- fewer than 15 non-bot authors per 200 merged PRs
- bot share ≥ 25%
- one non-bot author > 60% of merges
- open PR backlog ≥ 50

This filter exists because the high-frequency pipeline (discover a bug yourself,
small fix, one PR per concern) only works in repos that merge outside PRs at
high volume. Star-first discovery picks the opposite: famous products whose
queues are saturated or maintainer-only.

Never source work from `good first issue` / `help wanted` labels. Those issues
are claimed, have competing PRs, and tend to be product UX. Verify an issue has
no assignee, no claim comment, and no linked open PR before naming it.

## Axis 1 — Domain fit

Credit is domain-bound. Being the #8 contributor to a terminal emulator does not
make anyone call you an AI engineer, no matter the PR count.

Judge fit by:

| Signal | Weight |
|---|---|
| Repo topics include the user's field | strong |
| README describes it as a tool for that field | strong |
| The user already runs it | strongest |
| It is a dependency of tools in the field | medium |
| Stars, but no field signal | weak |

The last row is the trap. A popular repo that happens to be written in TypeScript
is not an AI repo.

## Axis 2 — Visibility

Does a merge here produce an attributable, findable record?

| Check | Command | Meaning |
|---|---|---|
| Contributor graph | `gh api repos/O/R/contributors` | Is the user listable? |
| Squash preserves author | inspect a recent merge commit | Does credit survive? |
| PR referenced in release notes | `gh release view --repo O/R` | Is the fix announced? |
| Maintainer writes real replies | sample PR comments | Is there a relationship? |

Repos that squash with `Co-authored-by` stripped, or that batch-merge dozens of
PRs under one commit, give you a merge with no trail. Avoid for credit purposes.

## Axis 3 — Responsiveness

Median hours from PR open to merge, over the last 20 merged PRs.

| Median | Reading |
|---|---|
| < 24h | Excellent. Contribute here. |
| 1–3 days | Good. |
| 3–7 days | Workable if the surface is right. |
| > 7 days | Your PR may sit for weeks. Only worth it for a high-value repo. |
| No outside merges in 30d | Closed in practice. Skip. |

Also check the ratio of open to merged. A repo with 300 open PRs and 2 merges a
week is a queue, not a project. `metrics.sh` reports the 90-day merge rate and
the open backlog together.

## Axis 4 — Access

Can an outside agent contribute today? This is binary and it overrides the other
three.

Blocked when any of:

- `VOUCHED.td` present, or a `vouch-*` workflow
- PRs restricted to collaborators
- CONTRIBUTING bans AI-assisted contributions
- The last 30 merged PRs are all from maintainers or bots

Run `scan.sh` for the definitive answer. Do not guess from stars or activity.

## Weights

```
score = 0.30 * domain + 0.30 * visibility + 0.25 * responsiveness + 0.15 * access
```

Access is binary: fail it and the repo is dropped regardless of score. It carries
a low weight only because a pass is assumed for anything that reaches scoring.

## Why not weight stars

Stars measure the repo's reach, not the user's credit. A merge in a 9k-star repo
where the maintainer thanks you by name is worth more than a merge in a 150k-star
repo where a bot closes it. Use stars only as a tiebreaker.

## Red flags

| Flag | Why |
|---|---|
| Every recent merged PR is from the same two accounts | Closed shop |
| PR template demands a linked issue and issues are triaged to death | You will spend a week on the issue alone |
| CI takes over 30 minutes | Each iteration is expensive |
| Tests need credentials or paid APIs | You cannot verify locally |
| Monorepo with unclear ownership | Your fix lands in the wrong package |
| Repo is a fork with the real work upstream | Credit goes to the upstream repo |

## Green flags

| Flag | Why |
|---|---|
| AGENTS.md or CLAUDE.md present | The maintainer expects agents; the rubric is written down |
| A reviewer bot with visible history | Feedback is fast and consistent |
| Recent merged PRs from unfamiliar accounts | Outside contributions actually land |
| Small, testable surfaces (parsers, formatters, validators) | Your kind of fix is welcome |
| Maintainer replies with technical detail | They read the diff |

## Refresh

Re-run the shortlist monthly. Maintainers change policy, vouch gates appear, and
a repo that accepted you in October may be closed in December.
