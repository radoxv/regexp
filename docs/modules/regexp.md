# `regexp` module

`compile(pattern, options, limits)` returns a single-owner `Program`.
`new_workspace(&program, mode, limits)` binds exclusive scratch to that
program. Use `new_match_workspace` when no cursor is needed. Use
`rebind_workspace` to change the program, mode, or limits without changing
whether cursor storage is enabled; an error
leaves the existing workspace usable. `is_match` returns `MatchStatus`,
`find` returns the first span and work count, and `captures_into` also writes
group 0 and numbered captures into an existing buffer.

Offsets are byte indices with an exclusive end. Unmatched spans are
`Span{start: -1, end: -1, matched: false}`. A too-short destination or another
error leaves `dst` unchanged. `err_destination_too_small` also reports a
workspace without full capture slots. A normal miss writes unmatched spans to the
prefix through the last group; the tail is never written. An internal capture
from a prior iteration is not reset when the next iteration skips that group.

`.none` searches from `start`; `.start` matches only at that offset; `.both`
also requires the match to end at the end of the input. Assertions retain
context before `start`. `.strict_utf8` validates the entire input, rejects
surrogates and malformed encodings, and requires a codepoint boundary.
`.raw_bytes` treats each byte as a character; high bytes in patterns must
use escapes.

## Syntax

| Feature | Supported forms |
| --- | --- |
| Structure | Empty pattern, concatenation, `\|` as a literal, alternation, `(...)`, `(?:...)`, `(?P<name>...)`, `(?<name>...)` |
| Repetition | `*`, `+`, `?`, `{n}`, `{n,}`, `{n,m}`; append `?` for lazy preference unless `U` is set |
| Characters | `.`, bracket ranges, negation, ASCII POSIX classes, `\d\D\w\W\s\S`, `\xHH`, `\x{...}`, `\a\f\n\r\t\v`, escaped punctuation |
| Assertions | `^`, `$`, `\A`, `\z`, `\b`, `\B`; word characters are ASCII, multiline boundaries use LF |
| Flags | `(?imsU-imsU)` and `(?flags:...)`; `i` is ASCII-only and not allowed with `.disabled` |

Names contain ASCII letters, digits or underscores and must be unique.
Folding precedes negation. `\s` excludes vertical tab; `[[:space:]]` includes
it. `$` in the default mode means absolute end, including when the input ends
with a newline. Octal escapes, backreferences, lookaround, atomic groups,
possessive repetition, Unicode properties, and `\Q`/`\E` are rejected. `{,m}`
and surrogate escapes are rejected as invalid syntax.
Explicit repeats use canonical decimal counts; as in Go/RE2, nested
counted repeats may not multiply to more than 1000 along one pattern path.

## Limits and cost

The explicit presets `limits_untrusted_pattern`, `limits_trusted_pattern`,
`exec_limits_untrusted`, and `exec_limits_trusted` can be copied and adjusted.
Zero or negative ceilings, unset enum policies, and poll intervals outside
`1..65536` fail closed. The AST depth limit covers group nesting and logical
operator depth, without counting an internal binary concatenation spine.
Input validation, Pike VM work, capture copying, and
cursor indexing consume the execution budget. Capture writes are reserved
before committing them. Cancellation and deadline checks are cooperative.

For `N` input bytes, `M` instructions and `C` user capture groups,
`find`/`is_match` take `O((N+1)·M)` time and touch `O(M)` scratch.
`captures_into` takes `O((N+1)·M·(C+1))` time and uses `O(M·(C+1))` scratch.
`new_match_workspace` allocates only this scratch. `new_workspace` also
reserves cursor storage from the configured input and work limits, capped by
`max_workspace_bytes`. Ordinary searches never use that storage.
For one cursor on one workspace, backward feasibility checkpoints and
reconstructed windows bound iteration to `O(N·M)` total work and
`O(M·sqrt(N+1))` bits of index storage. This prevents patterns such as
`a.*z|a` from repeatedly scanning the same failing suffix. If the configured
workspace budget cannot hold the index for the actual input, `find_next`
returns `err_workspace_limit`. Index construction counts toward the first
call's work budget. Switching active cursors on a workspace can rebuild it.

## Errors

| Code | Constant |
| --- | --- |
| 274001 | `err_invalid_syntax` |
| 274002 | `err_unsupported_syntax` |
| 274003 | `err_invalid_limits` |
| 274004 | `err_invalid_policy` |
| 274005 | `err_compile_limit` |
| 274006 | `err_exec_limit` |
| 274007 | `err_invalid_utf8` |
| 274008 | `err_invalid_input` |
| 274009 | `err_uninitialized` |
| 274010 | `err_workspace_mismatch` |
| 274011 | `err_canceled` |
| 274012 | `err_deadline_exceeded` |
| 274013 | `err_allocation_failed` |
| 274014 | `err_workspace_limit` |
| 274015 | `err_destination_too_small` |

Use `base.errors.code_of` to discriminate errors, and release owned errors
with `base.errors.destroy_error` under `-gc none`.
