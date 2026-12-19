# AGENTS.md — radoxv/regexp

Pure-V RE2-subset matching with explicit resource policies. Target V 0.5.3
(`tools/v-commit`), both default GC and `-gc none`.

- APIs and limits: [module specification](docs/modules/regexp.md).
- Ownership, aliasing, and sanitizer invariants: [ownership](docs/ownership-lifetime.md).
- Behavior changes: [DRIFT contract](.drift/contracts/regexp-core.toml). The owner
  approves drafts; never run `drift approve` on their behalf.
- Keep the runtime DAG restricted to `base.context`, `base.errors`, `memory`,
  `memory.arena`, and `sync.stdatomic`. No GC-only cleanup, recursion in the
  parser/compiler/VM, or hidden semantic defaults.
- Preserve stable error codes `274001..274015`, byte offsets, and transactional
  capture writes. Do not weaken negative tests, budgets, or oracle comparisons.
- Set `V_C_ERROR_BUG_REPORT_DISABLED=1` for direct compiler calls. Use
  `make check-imports check-docs fmt vet test lsan tsan lint windows-check
  drift-bridge oracle` for the full pre-approval verification.
- Document user-visible changes under `[Unreleased]` in `CHANGELOG.md`.
