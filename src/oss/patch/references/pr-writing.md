# Writing a PR that survives AI review

## What actually gets scored

Neither CodeRabbit nor Greptile scores your prose. Greptile's confidence score is
computed from:

- severity and quantity of issues it finds in your diff
- complexity of the change
- how well the code aligns with existing codebase patterns

Three levers, all about the diff. Prose only matters where a pre-merge check
reads it.

So: **small diff, existing patterns, no new problems.** That is the whole game.

## The title

On squash-merged repos the PR title becomes the commit subject on `main`.
Write it for `git log`, not for the review queue. Never write
`fix(scope): what changed` or a vague subject like `handle input edge cases`.

Weight comes from three things, none of them adjectives:

1. **Name the failure eliminated or the invariant restored** — not the local
   edit. `handle CRLF` describes keystrokes; `keep line boundaries exact`
   states what no longer breaks.
2. **Name the real boundary** — where that guarantee now holds:
   `across all stream decoders`, `on every extraction path`. One boundary
   phrase, not a stack of synonyms.
3. **Use a verb with consequence** — `prevent`, `eliminate`, `enforce`,
   `preserve`, `block`, `restore`. Never `handle`, `address`, `improve`,
   `update`, or `make ... work`.

| Flat (names the edit) | Weighted (names the invariant and its boundary) |
|---|---|
| `fix: handle CRLF in parser` | `fix: keep line boundaries exact for CRLF input across all parsers` |
| `fix: sanitize path input` | `fix: block path traversal on every archive extraction path` |
| `fix: cover null-id edge case` | `fix: reject null IDs before they reach the resolver` |

- **No hype adjectives.** `comprehensive`, `robust`, `critical`, `seamless`,
  `major` add letters, not weight. They read as slop next to a no-adjectives body.
- **Grand, not inflated.** The boundary you name must be one the diff and its
  regression test actually prove. `description` pre-merge checks reject a
  title claiming scope the diff does not deliver.
- **Match the repo's prefix style.** You already read the last 20 merged PR
  titles (see `bug-classes.md`): keep their `type(scope):` convention, or drop
  it if they drop it. One line, no trailing period, under ~72 characters so it
  neither truncates in the PR list nor wraps badly as a commit subject.

## The body

Structure that works across most repos. Rename the headings to match the repo's
template if it has one — `.github/PULL_REQUEST_TEMPLATE.md` wins over this file.

```markdown
## What was wrong

<One paragraph. The observable symptom, then the mechanism. No adjectives.>

Reproduced on <commit or tag>: <exact command> exits <code> / prints <output>.

## Change

<What changed and why this shape. Name the existing helper you reused.>

## Verification

`<test command>` — <N> passed.

New regression in `<test file>` fails on the parent commit:

```
<verbatim failing output>
```

and passes with the change.

Not run: <anything you could not run, and why>
```

## Rules for the diff itself

| Rule | Reason |
|---|---|
| 1–3 files | Complexity is a scored factor |
| Reuse an existing helper | "Aligns with codebase patterns" is a scored factor |
| One commit | A second commit looks like scope creep |
| No reformatting | Diffs that touch unrelated lines get rejected |
| No version bump, no CHANGELOG edit unless the rubric says so | Explicitly forbidden in many repos |
| Never weaken an existing assertion | Instant rejection in repos that check |

## Linked issues

CodeRabbit's `issue_assessment` pre-merge check needs a linked issue to assess.
Two consequences:

- Repos that require a linked issue: open the issue first, in your own words,
  then reference it. The issue is a receipt, not a formality.
- Repos that do not: do not manufacture one. A linked issue you wrote yourself
  one minute before the PR reads as noise.

Check the repo's last 20 PRs. If most have `Fixes #N`, link one. If most do not,
do not.

## AI disclosure

Decide per repo, never by habit.

| Repo policy | Action |
|---|---|
| Requires disclosure (template has an Agent disclosure section) | Fill it precisely: what the agent did, what you verified |
| Bans AI contributions | Do not submit |
| Silent | Disclose if you cannot personally defend every line; otherwise treat it as tooling |

The distinction that matters to maintainers is not how much AI was involved. It
is whether the submitter can debug the change. If you cannot explain a hunk, the
PR is not ready regardless of disclosure.

Never write a generic disclosure banner. It is the fastest way to get classified
as slop.

## What triggers rejection

| Signal | Why it fails |
|---|---|
| Tests not run, no explanation | The reviewer's top complaint |
| Description claims something the diff does not do | `description` pre-merge check |
| Diff touches files unrelated to the fix | "Keep changes focused" |
| New helper instead of the existing one | "Does not match codebase patterns" |
| Assertion weakened or test deleted | Explicitly banned in most rubrics |
| Same bug reported in several repos at once | Reads as a farming run |

## After submitting

Do nothing. No follow-up comment, no ping, no second PR for the same bug.

If rejected:

- Record the reason in the ledger.
- If the reason is technical, note it for the next attempt at that class.
- If the reason is policy, drop the repo entirely.
- Never reply.

## Rate

One PR per repo per day. Three to five per week total, across at most three
repos. Going faster is what gets accounts flagged, and a flagged account loses
every future contribution, including the good ones.
