#!/usr/bin/env python3
"""Check the fresh draft bridge observations without acting as an approval gate."""

import json
from pathlib import Path
import sys
import tomllib


def main():
    contract = Path(__file__).resolve().parents[2] / ".drift/contracts/regexp-core.toml"
    with contract.open("rb") as src:
        spec = tomllib.load(src)
    expected = spec["cases"]
    if not expected:
        raise SystemExit("empty DRIFT contract")
    events = [json.loads(line) for shard in Path(sys.argv[1]).glob("*.jsonl")
              for line in shard.read_text(encoding="utf-8").splitlines()]
    if len(events) != 1:
        raise SystemExit(f"expected one fresh bridge event, found {len(events)}")
    event = events[0]
    if (event["contract"] != spec["id"] or event["outcome"] != "passed"
            or event["level"] != "unit" or sorted(event["cases"]) != sorted(expected)
            or set(event["observations"]) != set(expected)):
        raise SystemExit("bridge event did not pass exactly the declared cases")
    for case, rule in expected.items():
        obs = event["observations"][case]
        if (obs["schema"] != "drift.observation/1" or obs["outcome"] != "returned"
                or obs["payload"] != rule["then"] or obs["frame"]["writes"] != rule["writes"]):
            raise SystemExit(f"unexpected bridge observation: {case}")
    print(f"DRIFT bridge: {len(expected)}/{len(expected)} draft cases passed")


if __name__ == "__main__":
    main()
