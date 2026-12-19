# Release policy

Run `make check-ci` on the candidate and verify `make package` includes all
runtime V sources and the basic example. The tagged release workflow uses
the [organization's reusable release workflow](https://github.com/radoxv/.github/blob/main/.github/workflows/v-library-release.yml).
DRIFT gate evidence is separate from syntax checks and bridge execution: a
passing draft bridge run is not approval. Only the owner approves the DRIFT
area and contract or authorizes publication.
