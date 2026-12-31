# Changelog

## [Unreleased]

## 0.1.1

- Speed up unanchored searches and ASCII UTF-8 validation without changing match results or charged execution steps.

- Add a fail-closed Linux CI gate requiring 70% line coverage per instrumented library source file.

- **Tooling:** enable all 96 `gc-none-v053` lint rules, pin DRIFT CLI `0.19.0`, and update shared CI, release, and V setup to `v1.0.11`, using the shared vlint pin.

## 0.1.0

- Add a bounded, pure-V RE2 subset with strict UTF-8, raw bytes, ASCII folding,
  named captures, three anchoring modes, and non-overlapping iteration.
- Add stable resource/error policies, sanitizer tests, a Go 1.26 differential
  oracle, and the approved DRIFT contract.
