# DRIFT bridge

`make drift-bridge` validates the draft and runs the ten bound cases against a
fresh resolved export. Evidence is written under `.build/`. `make drift-gate`
applies the `verified` policy and fails closed until the owner approves the
area configuration and contract.

The vendored V bridge and `PROVENANCE.sha256` are identical to the
`radoxv/currency` bridge. `make bridge-provenance` checks the original hashes.
`run-pr-tests.sh` is the entry point for a trusted external runner with resolved
views and an events directory already provided.
