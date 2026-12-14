---
name: oss-list
description: >
  Manual-only cache viewer: list open source repos already measured by
  oss-scout, sorted by external merge rate, with verdict and top author.
  Invoke explicitly to see cached metrics without calling the GitHub API.
disable-model-invocation: true
metadata:
  opencode/autoinvoke: false
---

# Measured repo list

Reads the local `oss-scout` metrics cache and prints repos sorted by external
merge rate. Never calls the GitHub API.

Run the helper relative to this skill directory:

```bash
scripts/oss-list.sh
```

Include weak repos with their first warning when the user asks for all repos
or passes `--all`:

```bash
scripts/oss-list.sh --all
```

Report the table as-is. If the cache is empty, say so and suggest running
`/skill:oss-scout` to measure candidates.
