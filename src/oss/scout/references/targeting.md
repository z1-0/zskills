# Targeting criteria

How to read the four axes, and why the weights are what they are.

## Step 0 — Throughput (hard filter)

Before the four axes, run `scripts/metrics.sh OWNER/REPO`. Default window is 30
days. A repo only earns attention when **external** contributors actually get
merged there.

External means neither a bot nor an internal member:

- bots: API `Bot` account type, or login ending in `[bot]` / `-bot`, or
  `app/`, `dependabot`, `renovate`, `github-actions`, `copilot-swe-agent`
- internal: `authorAssociation` of OWNER/MEMBER/COLLABORATOR, anyone who merged
  a sampled PR, and recent default-branch committers

Bot PRs and internal self-merges are excluded from both the numerator and the
denominator of the merge rate. That stops a repo from looking open just because
dependabot and maintainers merge each other.

```
external merged count (30d)
external merge rate = external merged / (external merged + external unmerged closed)
external distinct authors in the external merged sample (up to 200)
top external author share
bot share (informational only); open PR backlog over 500 downgrades
```

Reject when:

- fewer than 5 external merged PRs in 30 days (scales with `--days`)
- external merge rate below 40%
- fewer than 15 external authors per 200 external merged PRs, scaled down for
  smaller samples (`external_min`, minimum 3)
- one external author > 70% of external merges (only checked when there are at least 10 external merged PRs)

Bot share and open PR count are never rejection signals. A high bot share and a
long queue are fine when outside humans still get merged. Metrics are pulled
with GraphQL and cached under the state dir to stay off the 30/min REST search
quota. Renamed repos resolve through `repos/O/R`.

This filter exists because the high-frequency pipeline (discover a bug yourself,
small fix, one PR per concern) only works in repos that merge outside PRs at
high volume. Star-first discovery picks the opposite: famous products that are
maintainer-only or bot-merged.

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

Maintainer activity is separate from merge speed. `scan.sh` samples the recent
8 merged PRs and measures human non-author review/comment response. No response
at all, response on fewer than 25% of them, or a median first response over 72h
is `WEAK`.

Open PR count downgrades when the backlog exceeds 500. Do not drop a repo
for a long queue as long as external merge throughput, external author
diversity, and access hold.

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
| Recent PRs show bot reviews only, no human non-author response | Inactive or bot-only maintainer |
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
| Human maintainer reviews or comments on outside PRs within a day | Fast, attributable merges |

## Refresh

Re-run the shortlist monthly. Maintainers change policy, vouch gates appear, and
a repo that accepted you in October may be closed in December.
