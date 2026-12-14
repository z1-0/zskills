# Bug classes that get merged

Every class here shares four properties: reproducible with one input, one
obvious correct fix, verifiable by a test that fails before and passes after,
and reviewable in under a minute. That is the whole filter.

Do not invent new classes on the fly. If a candidate does not fit one of these,
it is probably architecture or taste, and it will not merge.

## 1. Error code misplacement

Client-caused failures returning 500, or server failures returning 400.

```bash
rg -n '500|InternalServerError|INTERNAL_ERROR|status=500' --glob '!**/test*'
```

For each hit ask: can the caller fix this by sending a different request? If
yes, it is a 4xx. Typical instances: null JSON body, unparseable field,
unbindable limit, invalid enum, malformed header.

Test shape: send the bad request, assert the status and that the body does not
leak a stack trace.

## 2. Encoding boundaries

CRLF, BOM, UTF-16, surrogate pairs, combining marks, ZWJ sequences.

```bash
rg -n 'slice\(|substring\(|truncate|substr\(|\.\.\.' --glob '!**/test*'
rg -n 'readFile|read_text|parse.*frontmatter|split\(.\\n.\)'
```

Three separate sub-classes, each worth its own PR:

- **Truncation splitting a surrogate pair** — output shows a lone replacement
  glyph before the ellipsis.
- **CRLF in a parser that assumes LF** — trailing `\r` becomes part of a value.
- **BOM at file start** — `JSON.parse` or a frontmatter reader fails on the
  first key.

Test shape: feed the exact bytes, assert the output has no replacement char, no
stray `\r`, or parses cleanly.

## 3. Literal characters in path or query construction

A dot, hash, percent, bracket, or wildcard that is meant literally gets treated
as syntax.

```bash
rg -n 'new RegExp|replace\(/|\.split\(.[./#%]|LIKE|glob|escape' --glob '!**/test*'
rg -n 'path\.join|Path\(|join\(' --glob '!**/test*'
```

Typical instances: `meeting #1.md` treated as an anchor, `rate_limit` matched as
a LIKE wildcard, a filename with a literal dot treated as an extension.

Test shape: use the literal in an input, assert it round-trips unchanged.

## 4. Resource not released on cancel or error

Cancelled requests keeping a slot, streams left open, timers not cleared,
locks held after a throw.

```bash
rg -n 'finally|defer|close\(|release|unlock|clearTimeout|AbortSignal'
rg -n 'return .*before|throw' --glob '!**/test*'
```

Test shape: trigger the cancel path, assert the slot count returns to baseline.

## 5. Version and numeric comparison

String comparison of versions, major-only checks, NaN and Infinity reaching a
comparison, negative values in a length or index.

```bash
rg -n 'split\(.\..\).*\[0\]|parseInt|parseFloat|isNaN|Number\(' --glob '!**/test*'
rg -n 'version|minimum|atLeast' --glob '!**/test*'
```

Typical instance: `15.10` sorting before `15.2`, or a minimum check that only
compares the major component.

Test shape: a table of version pairs with expected pass/fail.

## 6. Pagination and cursor ties

Equal sort keys causing a page to repeat or skip rows, a limit of zero or a
fraction producing an empty page with a cursor.

```bash
rg -n 'cursor|offset|limit|page|next' --glob '!**/test*'
rg -n 'ORDER BY|orderBy|sortBy' --glob '!**/test*'
```

Test shape: insert rows sharing the boundary key, page through, assert no
duplicates and no gaps.

## 7. Missing input validation before a computation

Empty array, empty string, null, negative, overflow, or an unbounded value
reaching a reducer, allocator, or index.

```bash
rg -n '\.length\s*[-+*]|\[0\]|\[i\]|new Array\(|Math\.max' --glob '!**/test*'
```

Test shape: pass the degenerate input, assert a clean error or a safe default.

## Reject these

| Class | Why it fails |
|---|---|
| Performance tuning | No single correct answer; needs benchmarks you cannot run |
| Dependency bumps | Bot territory; maintainers already have Dependabot |
| API or schema redesign | Not reviewable in a minute |
| Auth, crypto, permissions | High risk; will be scrutinized or rejected outright |
| Refactors | No failing test to prove it |
| Docs-only | Often a separate, easier channel; not a bug |
| Anything requiring the maintainer's private context | You will guess wrong |

## Picking a class in a given repo

1. Read the last 20 merged PR titles. Whichever class appears most is the one
   this maintainer accepts.
2. Prefer a class where a **sibling fix already merged**. That precedent is worth
   more than the bug itself.
3. If a class has only one instance in the repo, it is one PR, not a class.
   Move to a class with 3+ instances.
