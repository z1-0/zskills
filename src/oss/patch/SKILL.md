---
name: oss-patch
description: >
  Manual-only upstream fix loop: mine a bug class, reproduce it, fix it with
  a regression test, self-review against the repo's own rubric, then submit a
  PR through your fork. Invoke explicitly after oss-scout picks a target or
  the user names a repo. Never chooses which repo to work on — that is
  oss-scout.
disable-model-invocation: true
metadata:
  opencode/autoinvoke: false
---

# Upstream fix loop

One repo, one bug class, one PR at a time.

**The default is to stop.** Most candidates fail reproduction. That is the
pipeline working.

## Prerequisites

`oss-scout` should have produced a shortlist and a named contribution surface. If
the user names a repo directly, run the gate check first:

```bash
../oss-scout/scripts/scan.sh --fast OWNER/REPO
```

Exit codes: `0` GOOD, `1` BLOCKED, `2` UNKNOWN (probe failed), `3` WEAK.
**Only 0 proceeds.** `2` means a probe failed and could be hiding a gate — re-run
later, do not treat it as a pass.

## Hard rules

1. **Never submit without a reproduction.** A diff with no failing-before test is
   a review cost, not a contribution. The ledger enforces this.
2. **One concern per PR.** Two unrelated changes means two PRs or zero.
3. **Never push to a repo you do not own.** `submit.sh` pushes to your fork and
   opens the PR with `--head <you>:<branch>`. It refuses if the target repo is
   yours.
4. **Never run an untrusted repo's tests with your token in the environment.**
   `unset GH_TOKEN GITHUB_TOKEN` first. See `references/safety.md`.
5. **Respect the budget.** `ledger.py check` and `ledger.py record` both enforce
   it. `record` refuses when a limit is reached.
6. **Never reply to a rejection.** Log it, move on.
7. **The user confirms the push.** `submit.sh` is dry-run by default; it only
   acts with `--confirm`.
8. **Report what you ran.** Unrun checks go in the PR body and in your report.

## The loop

```
1 workspace -> scratch clone, token unset
2 hunt      -> bug class with 3+ instances?  no -> report, stop
3 repro     -> fails before, passes after?   no -> discard instance
4 fix       -> 1-3 files, test present?      no -> back to 3
5 review    -> passes the repo's rubric?     no -> back to 4
6 prepare   -> branch + PR body              -> user confirms
7 submit    -> fork, push, gh pr create      -> ledger records it
8 log       -> ledger.py record
9 teardown  -> rm workspace, optional fork delete
```

---

## Step 1 — Workspace

```bash
scripts/workspace.sh OWNER/REPO
```

Clones to `$OSS_PATCH_ROOT/OWNER__REPO` (default `$TMPDIR/oss-patch`). The repo name
is validated and the path is confined, so a crafted name cannot escape the root.

**Then unset your tokens before running anything from that repo:**

```bash
unset GH_TOKEN GITHUB_TOKEN
```

A repo's build or test script runs with your privileges. Without this, a
malicious `postinstall` or `conftest.py` can read the token.

Run the repo's commands from inside the workspace directory inside the sandbox:

```bash
scripts/sandbox.sh --home --unset-tokens -- npm test
```

It mounts a tmpfs HOME (and /tmp by default), keeps the current directory
available inside the sandbox, and clears `GH_TOKEN`/`GITHUB_TOKEN` (so the outer
`unset` above is defense in depth, not a substitute). `--dry-run` prints the
full bwrap command. If bwrap is missing it refuses to run rather than silently
falling back to a bare run.

## Step 2 — Hunt a bug class

Read `references/bug-classes.md`. Seven classes, each with a grep pattern and the
shape of the test that proves it.

The strongest entry point is a fix the maintainer already merged — an accepted
fix is proof the whole class is welcome:

```bash
scripts/class-mine.sh --repo OWNER/REPO --from-pr 1234   # read the fix, infer the class
scripts/class-mine.sh --repo OWNER/REPO --class crlf     # mine siblings
```

`--from-pr` prints the patch and infers the class. If inference fails it says so
and exits non-zero; re-run with `--class`.

For each candidate, state in one sentence: **file:line | the input that triggers
it | the wrong output | the test that proves it.** Drop anything you cannot
complete.

If the class has fewer than three instances, it is one PR, not a class. Say so
and stop.

## Step 3 — Reproduce

Before touching source:

1. Write the regression test.
2. Run it. **It must fail.** Capture the exact output to a file.
3. If it passes, your model of the bug is wrong. Back to step 2.

That captured output goes in the PR body verbatim. It is the part reviewers
actually read, and the only part that shows the fix addresses a real failure.

The ledger checks that you pasted something that looks like a failing run — at
least 40 characters and a failure marker. That is a heuristic, not proof. It
rejects `"asdf"` and a pasted green suite; it cannot tell whether the output came
from the parent commit. The real check is you running it, and the reviewer
re-running it.

## Step 4 — Fix

- 1–3 files. More means it is probably two changes.
- Reuse an existing helper if one is close, and name it in the PR body. Both
  CodeRabbit and Greptile score "aligns with codebase patterns".
- No reformatting, no import reordering, no nearby typo fixes.
- No version bumps, no CHANGELOG edits unless the repo's rubric demands them.
- One commit.

Run the repo's own checks. Record exact commands and exact counts. If something
cannot run, say which and why.

## Step 5 — Self-review against the rubric

Re-read what scout captured: AGENTS.md, CONTRIBUTING.md, CLAUDE.md,
`.github/copilot-instructions.md`, plus the bot-comment digest.

| Rubric line | What it requires of your diff |
|---|---|
| "Add a regression test for a bug fix" | Test fails without the fix |
| "Test relevant failure paths" | At least one error or edge case |
| "Do not weaken assertions to make CI pass" | Never touch an existing assertion |
| "Keep changes focused" | No drive-by edits |
| "List the checks actually run" | Exact commands, exact counts |
| "Distinguish mocked from live" | Say which fixtures were synthetic |
| "State what remains unverified" | A `Not run:` line |

Then `references/pr-writing.md` for what the reviewers score and what triggers
rejection.

Any rubric line fails → back to step 4.

## Step 6 — Prepare

Write the body to `$OSS_PATCH_ROOT/OWNER__REPO/pr-body.md`. Show the user:

- `git diff main...HEAD`
- failing-before / passing-after output
- the full body
- the proposed PR title
- repo, base branch, head branch name

## Step 7 — Submit

Give the PR a title with weight: the failure eliminated and the real boundary
where it is gone, in the repo's prefix style — never `fix(scope): what changed`
(rules and examples in `references/pr-writing.md`).

```bash
scripts/submit.sh --repo OWNER/REPO --branch fix/short-slug \
  --title 'fix: block path traversal on every archive extraction path' --body-file pr-body.md
```

Dry run by default. It prints the fork, remote, branch, push and PR commands.
Re-run with `--confirm` to execute. It:

- refuses if the repo is owned by the authenticated user
- refuses if `you/NAME` exists but is not a fork of the target repo
- forks to your account if no fork exists
- refuses an empty PR (no commits ahead of the base)
- refuses a reused branch that is not based on the current default branch
- pushes the branch to `fork`, never to `origin`
- opens the PR with `--head <you>:<branch>`

## Step 8 — Log

```bash
scripts/ledger.py record --repo OWNER/REPO --pr N --class <class> \
  --test-cmd 'pytest -k crlf' --failing-file /tmp/before.txt
```

`record` refuses when:
- a limit is reached (per repo per day, per repo per week, daily, weekly)
- the same `repo#pr` is already recorded
- `--state` is not one of `opened`, `unverified`, `merged`, `rejected`, `closed`
- no reproduction evidence is supplied (override with `--no-evidence`, which
  records it as `unverified` and says so)
- the evidence is under 40 characters or contains no failure marker

Later outcomes matter more than submissions. Update with `ledger.py update`.
Two rejections of the same class in one repo means drop that class there.

## Step 9 — Teardown

Clean up once the session is abandoned, or after the PR is merged or closed.
While a PR is still in review, keep the workspace (and its branch) so review
feedback can be addressed without re-cloning:

```bash
scripts/teardown.sh OWNER/REPO              # remove workspace
scripts/teardown.sh --fork --dry-run OWNER/REPO   # preview fork deletion
scripts/teardown.sh --fork OWNER/REPO       # also delete your fork
```

- It refuses to delete the fork while open PRs from it exist; `--force` overrides.
  Re-run without `--fork` to keep the fork for follow-up review.
- The ledger is state, not junk: teardown never touches it.
- Workspace removal only removes the workspace that `workspace.sh` created for
  `OWNER/REPO`, never anything outside it.

## Report

**First output the current working directory**, so the user can open the
workspace and review the actual changes (diff, tests, PR body) themselves:

```bash
pwd   # the workspace directory, e.g. /tmp/oss-patch/OWNER__REPO
```

If teardown already ran, output the directory that was removed instead, and
note that it is gone. Then the report:

| Repo | Class | State | Evidence |
|---|---|---|---|
| owner/name | crlf | PR #123 open | 3 tests, fails on parent |

Plus one line on what you skipped and why. A session that submits nothing but
explains why is a good session.

## References

- `references/bug-classes.md` — classes, patterns, reject list
- `references/pr-writing.md` — body structure, reviewer scoring, rejection triggers
- `references/safety.md` — policy, token handling, risk signals, budget
- `scripts/workspace.sh` — isolated scratch clone
- `scripts/sandbox.sh` — bubblewrap sandbox runner (tmpfs HOME, token scrub)
- `scripts/class-mine.sh` — mine sibling instances
- `scripts/submit.sh` — fork + push + PR
- `scripts/ledger.py` — budget, evidence, outcomes
- `scripts/teardown.sh` — remove workspace and optionally the fork
