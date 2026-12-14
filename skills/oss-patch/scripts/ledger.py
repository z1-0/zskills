#!/usr/bin/env python3
"""Budget, evidence and outcome ledger for the oss-patch pipeline.

State lives in ~/.local/state/oss-skills/patch/ledger.json
(OSS_SKILLS_STATE overrides the root; OSS_PATCH_STATE overrides the patch dir).

Commands:
  check   [--repo OWNER/REPO]      exit 1 if a limit is already reached
  record  --repo R --pr N --class C [--state S] [--test-cmd CMD]
          [--failing-output TEXT | --failing-file PATH] [--no-evidence] [--note T]
  update  --repo R --pr N --state S [--note T]
  status

`record` refuses to write when a limit is reached, when the same repo#pr is
already recorded, or when reproduction evidence is missing unless --no-evidence
is given (which records the entry as `unverified`).

Limits are overridable with OSS_PATCH_TOTAL_DAY, OSS_PATCH_TOTAL_WEEK,
OSS_PATCH_PER_REPO_DAY, OSS_PATCH_PER_REPO_WEEK.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path

_xdg_state = os.environ.get("XDG_STATE_HOME") or str(Path.home() / ".local" / "state")
STATE_ROOT = Path(os.environ.get("OSS_SKILLS_STATE") or (Path(_xdg_state) / "oss-skills"))
STATE_DIR = Path(os.environ.get("OSS_PATCH_STATE") or (STATE_ROOT / "patch"))
LEDGER = STATE_DIR / "ledger.json"

LIMITS = {
    "per_repo_per_day": int(os.environ.get("OSS_PATCH_PER_REPO_DAY", 1)),
    "per_repo_per_week": int(os.environ.get("OSS_PATCH_PER_REPO_WEEK", 3)),
    "total_per_day": int(os.environ.get("OSS_PATCH_TOTAL_DAY", 3)),
    "total_per_week": int(os.environ.get("OSS_PATCH_TOTAL_WEEK", 10)),
}

FAILURE_MARKERS = (
    "FAILED", "Error", "error:", "Traceback", "AssertionError",
    "panic:", "panicked", "assertion failed", "FAIL:", "✗", "not ok",
    "expected", "Expected", "exit code", "exit status", "non-zero",
)

# A passing run also contains the word "failed" in "0 failed", so the markers
# above would accept a green suite. These patterns win over a bare marker.
PASS_ONLY = (
    re.compile(r"\b0 failed\b"),
    re.compile(r"\b0 failures\b"),
    re.compile(r"\b0 errors?\b"),
    re.compile(r"\ball (tests? )?pass", re.IGNORECASE),
    re.compile(r"\b\d+ passed\b.*\b0 failed\b"),
    re.compile(r"test result: ok", re.IGNORECASE),
    re.compile(r"\b100% pass", re.IGNORECASE),
)


def evidence_looks_like_a_failure(text: str) -> bool:
    """Cheap heuristic, not proof.

    The ledger cannot verify that the test failed before the fix. It can reject
    the obvious non-evidence: empty, too short, a pasted green suite, or a run
    whose only "failed" is "0 failed".
    """
    body = (text or "").strip()
    if len(body) < 40:
        return False
    # A green summary anywhere means this is a passing run.
    if any(p.search(body) for p in PASS_ONLY):
        return False
    return any(m in body for m in FAILURE_MARKERS)


VALID_STATES = {"opened", "unverified", "merged", "rejected", "closed"}
# States that consume budget. A rejected or merged entry still counts for the day
# it was opened, because the cost to the maintainer was already paid.
COUNTED_STATES = VALID_STATES


def now() -> datetime:
    return datetime.now(timezone.utc)


def load() -> dict:
    if not LEDGER.exists():
        return {"entries": []}
    try:
        data = json.loads(LEDGER.read_text())
    except json.JSONDecodeError:
        print(f"ledger is corrupt: {LEDGER}", file=sys.stderr)
        raise SystemExit(2)
    data.setdefault("entries", [])
    return data


def save(data: dict) -> None:
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    LEDGER.write_text(json.dumps(data, indent=2) + "\n")


def parse(ts: str) -> datetime:
    return datetime.fromisoformat(ts)


def counts(entries: list[dict], repo: str | None = None) -> dict:
    out = {"day": 0, "week": 0}
    for e in entries:
        if e.get("state") not in COUNTED_STATES:
            continue
        if repo is not None and e.get("repo") != repo:
            continue
        at = parse(e["at"])
        if now() - at < timedelta(days=1):
            out["day"] += 1
        if now() - at < timedelta(days=7):
            out["week"] += 1
    return out


def violations(entries: list[dict], repo: str | None) -> list[str]:
    problems = []
    total = counts(entries)
    if total["day"] >= LIMITS["total_per_day"]:
        problems.append(f"daily total {total['day']} >= {LIMITS['total_per_day']}")
    if total["week"] >= LIMITS["total_per_week"]:
        problems.append(f"weekly total {total['week']} >= {LIMITS['total_per_week']}")
    if repo:
        per = counts(entries, repo)
        if per["day"] >= LIMITS["per_repo_per_day"]:
            problems.append(f"{repo}: {per['day']} today >= {LIMITS['per_repo_per_day']}")
        if per["week"] >= LIMITS["per_repo_per_week"]:
            problems.append(f"{repo}: {per['week']} this week >= {LIMITS['per_repo_per_week']}")
    return problems


REPO_RE = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")


def normalize_repo(value: str) -> str:
    """Validate and canonicalise a repo name.

    GitHub repo names are case-insensitive, so `Acme/Widget` and `acme/widget`
    are the same repository. Without lowercasing, a differently-cased name
    sidesteps the per-repo budget.
    """
    repo = (value or "").strip()
    if not REPO_RE.match(repo):
        raise argparse.ArgumentTypeError(
            f"invalid repo {value!r}: expected OWNER/REPO"
        )
    return repo.lower()


def positive_int(value: str) -> int:
    try:
        n = int(value)
    except ValueError:
        raise argparse.ArgumentTypeError(f"not an integer: {value!r}")
    if n < 1:
        raise argparse.ArgumentTypeError("PR number must be >= 1")
    return n


def cmd_check(args: argparse.Namespace) -> int:
    entries = load()["entries"]
    total = counts(entries)
    print(
        f"total  today={total['day']}/{LIMITS['total_per_day']}"
        f"  week={total['week']}/{LIMITS['total_per_week']}"
    )
    if args.repo:
        per = counts(entries, args.repo)
        print(
            f"{args.repo}  today={per['day']}/{LIMITS['per_repo_per_day']}"
            f"  week={per['week']}/{LIMITS['per_repo_per_week']}"
        )
    else:
        print("(no --repo given: per-repo limits not checked)")
    problems = violations(entries, args.repo)
    if problems:
        print("STOP:")
        for p in problems:
            print(f"  - {p}")
        return 1
    print("OK to submit")
    return 0


def cmd_record(args: argparse.Namespace) -> int:
    data = load()
    entries = data["entries"]

    # Same PR recorded twice inflates the count and double-charges the budget.
    for e in entries:
        if e.get("repo") == args.repo and e.get("pr") == args.pr:
            print(f"already recorded: {args.repo}#{args.pr} [{e.get('state')}]", file=sys.stderr)
            print("use `update` to change its state", file=sys.stderr)
            return 1

    problems = violations(entries, args.repo)
    if problems:
        print("refusing to record: budget exceeded", file=sys.stderr)
        for p in problems:
            print(f"  - {p}", file=sys.stderr)
        return 1

    failing = args.failing_output
    if args.failing_file:
        p = Path(args.failing_file)
        if not p.exists():
            print(f"no such file: {p}", file=sys.stderr)
            return 2
        failing = p.read_text()

    state = args.state
    if not failing and not args.no_evidence:
        print("refusing to record: no reproduction evidence", file=sys.stderr)
        print("  pass --failing-output TEXT or --failing-file PATH,", file=sys.stderr)
        print("  or --no-evidence to record it as unverified", file=sys.stderr)
        return 1
    if failing and not evidence_looks_like_a_failure(failing):
        print("refusing to record: the evidence does not look like a failing run", file=sys.stderr)
        print("  it must be at least 40 chars and mention a failure", file=sys.stderr)
        print("  (FAILED, Error, Traceback, panic, not ok, expected ... got ...)", file=sys.stderr)
        print("  paste the actual failing test output, or use --no-evidence", file=sys.stderr)
        return 1
    if not failing:
        state = "unverified"

    entries.append(
        {
            "repo": args.repo,
            "pr": args.pr,
            "class": args.klass,
            "state": state,
            "at": now().isoformat(),
            "test_cmd": args.test_cmd or "",
            "failing_output": (failing or "")[:4000],
            "note": args.note or "",
        }
    )
    save(data)
    print(f"recorded {args.repo}#{args.pr} [{state}]")
    if state == "unverified":
        print("  warning: no reproduction evidence. this does not meet the PR bar.")
    return 0


def cmd_update(args: argparse.Namespace) -> int:
    data = load()
    for e in data["entries"]:
        if e.get("repo") == args.repo and e.get("pr") == args.pr:
            e["state"] = args.state
            e["updated_at"] = now().isoformat()
            if args.note:
                e["note"] = args.note
            save(data)
            print(f"updated {args.repo}#{args.pr} -> {args.state}")
            return 0
    print(f"not found: {args.repo}#{args.pr}", file=sys.stderr)
    return 1


def cmd_status(args: argparse.Namespace) -> int:
    entries = load()["entries"]
    if not entries:
        print("ledger empty")
        return 0

    by_state: dict[str, int] = {}
    by_class: dict[str, int] = {}
    for e in entries:
        s = e.get("state", "?")
        by_state[s] = by_state.get(s, 0) + 1
        c = e.get("class", "?")
        by_class[c] = by_class.get(c, 0) + 1

    print("recent:")
    for e in entries[-15:]:
        ev = "evidence" if e.get("failing_output") else "NO-EVIDENCE"
        print(f"  {e['at'][:10]}  {e['repo']}#{e['pr']}  {e['class']}  {e['state']}  {ev}")

    print("\nby state:")
    for k, v in sorted(by_state.items(), key=lambda x: -x[1]):
        print(f"  {k}: {v}")

    print("\nby class:")
    for k, v in sorted(by_class.items(), key=lambda x: -x[1]):
        print(f"  {k}: {v}")

    merged = by_state.get("merged", 0)
    rejected = by_state.get("rejected", 0)
    decided = merged + rejected
    if decided:
        rate = merged / decided
        print(f"\nmerge rate: {rate:.0%} ({merged}/{decided})")
        if rate < 0.2:
            print("  WARNING: below 20% merge rate reads as farming. Slow down.")

    unverified = by_state.get("unverified", 0)
    if unverified:
        print(f"\n{unverified} entr(ies) recorded without reproduction evidence.")
    return 0


def main() -> int:
    p = argparse.ArgumentParser(description="oss-patch ledger")
    sub = p.add_subparsers(dest="cmd", required=True)

    c = sub.add_parser("check", help="budget check")
    c.add_argument("--repo", type=normalize_repo)
    c.set_defaults(func=cmd_check)

    r = sub.add_parser("record", help="record a submission")
    r.add_argument("--repo", required=True, type=normalize_repo)
    r.add_argument("--pr", required=True, type=positive_int)
    r.add_argument("--class", dest="klass", required=True)
    r.add_argument("--state", default="opened", choices=sorted(VALID_STATES))
    r.add_argument("--test-cmd", dest="test_cmd")
    r.add_argument("--failing-output", dest="failing_output")
    r.add_argument("--failing-file", dest="failing_file")
    r.add_argument("--no-evidence", action="store_true")
    r.add_argument("--note")
    r.set_defaults(func=cmd_record)

    u = sub.add_parser("update", help="update an outcome")
    u.add_argument("--repo", required=True, type=normalize_repo)
    u.add_argument("--pr", required=True, type=positive_int)
    u.add_argument("--state", required=True, choices=sorted(VALID_STATES))
    u.add_argument("--note")
    u.set_defaults(func=cmd_update)

    s = sub.add_parser("status", help="show ledger")
    s.set_defaults(func=cmd_status)

    args = p.parse_args()
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
