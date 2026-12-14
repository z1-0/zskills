# Account safety and local execution safety

Two separate risks. The first is losing the account. The second is losing the
token to a repo you cloned.

## Local execution

`oss-patch` clones repos you do not control and asks you to run their test suites.
That code runs with your privileges.

### The token

`GH_TOKEN` / `GITHUB_TOKEN` is in the environment of every process you start.
A repo's `postinstall`, `conftest.py`, `Makefile`, or `build.rs` can read it and
send it anywhere.

A typical token has `repo`, `workflow`, and often `delete_repo` and `admin:org`.
That is enough to delete repositories and rewrite organization settings.

**Always:**

```bash
unset GH_TOKEN GITHUB_TOKEN
```

before running anything from a cloned repo. `workspace.sh` prints this reminder.

### The rest of the environment

| Variable | Why it matters |
|---|---|
| `SSH_AUTH_SOCK` | A repo build can use your SSH keys |
| `AWS_*`, `GCP_*`, `AZURE_*` | Cloud credentials |
| `NPM_TOKEN`, `PYPI_TOKEN` | Package publishing rights |
| `~/.gitconfig` with credential helper | Push rights to everything |

Run untrusted test suites in a container if the environment allows it. If not,
at minimum unset the token and avoid running `npm install` / `pip install` with
network access on a repo you have not read.

### Reading before running

Before executing a repo's test command, check what it invokes:

```bash
cat package.json | jq '.scripts'
grep -rn 'subprocess\|exec\|system(' conftest.py Makefile 2>/dev/null | head
```

If the test command downloads dependencies, that is network access from code you
did not write.

## Account safety

The failure mode is not "the PR is bad". It is "the account is gone", and with it
every contribution already merged.

### What the policy says

GitHub Acceptable Use Policies §4 forbids:

> automated excessive bulk activity and coordinated inauthentic activity, such as
> spamming

§9 adds: usage "significantly excessive in relation to other users" may be
suspended.

No rule mentions AI. No rule mentions quality. The trigger is **bulk, automated,
inauthentic**.

Merging does not protect you. An account was suspended after 130 PRs in 72 hours
across 100+ repos, including PRs merged by Kubernetes, Hugging Face and Ollama
maintainers.

### Signals that separate "contributor" from "farming run"

| Signal | Safe | Risky |
|---|---|---|
| Repos per week | 1–3 | 20+ |
| PRs per day | 1–3 | 50+ |
| Account age | years | days |
| Merge rate | >50% | <20% |
| Repo concentration | repeated in few repos | one PR in each of many |
| Public identity | real, linked | anonymous |

Concentration matters most. 200 PRs in one repo is a contributor. 1 PR in each of
200 repos is a bot.

### Budget

The ledger enforces this. Override with `OSS_PATCH_TOTAL_DAY`,
`OSS_PATCH_TOTAL_WEEK`, `OSS_PATCH_PER_REPO_DAY`, `OSS_PATCH_PER_REPO_WEEK` when the
user asks for a higher ceiling — but only then, and say so in the report.

| Window | Default |
|---|---|
| Per repo per day | 1 |
| Per repo per week | 3 |
| Total per day | 3 |
| Total per week | 10 |

The default is not a moral position. It is the rate at which the pattern still
reads as one person working.

### Never do

- Open PRs in several repos in the same minute. Timestamps are visible and this
  is the clearest automation signal.
- Submit the same change to a fork and its upstream.
- Comment on a rejection.
- Open a second PR for a bug whose first PR was closed.
- Use a branch name that encodes the tool (`codex/`, `claude/`, `agent/`).
- Push to any branch you do not own. `submit.sh` enforces this by pushing to
  `fork` and refusing when the target repo is yours.

### If suspended

Appeal once, factually, through the official form. Do not create another account
— that converts a suspension into a permanent ban.
