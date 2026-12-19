#!/usr/bin/env python3
"""Fail-closed differential, offline golden, and bounded reference tests."""

import argparse
import json
import os
from pathlib import Path
import random
import re
import shlex
import subprocess


ROOT = Path(__file__).resolve().parents[2]
HERE = ROOT / "tools/oracle"
FIXTURE = HERE / "golden.json"
BUILD = ROOT / ".build/oracle"
# (domain, policy, repeat limit, pattern) -> rejection class and exact V code.
# Scope exceptions to individual requests so an unlisted rejection fails closed.
DEVIATIONS = {
    **{("A", "disabled", 0, p): ("octal", 274002)
       for p in (r"\0", r"\07", r"\377")},
    **{("A", "disabled", 0, p): ("unicode-property", 274002)
       for p in (r"\p{L}", r"\pL", r"\PL", r"[\pL]")},
    **{("A", "disabled", 0, p): ("surrogate", 274001)
       for p in (r"\x{D800}", r"[\x{D800}-\x{DFFF}]")},
    **{("A", "disabled", 0, p): ("assertion-repeat", 274001)
       for p in ("^*", r"\b+", r"\z*", "$*a", r"\A?a", "(?m)^+a", r"a\b*")},
    ("A", "disabled", 0, r"\Qx\E"): ("quoted-literal", 274002),
    ("A", "disabled", 0, r"a{,3}"): ("missing-lower-bound", 274001),
    ("A", "disabled", 0, r"(?P<x>a)(?<x>b)"): ("duplicate-name", 274001),
    ("A", "disabled", 0, "(?)"): ("empty-flag-group", 274001),
    ("A", "disabled", 0, r"(?i)a"): ("disabled-folding", 274002),
    ("A", "disabled", 2, r"a{3}"): ("caller-repeat-limit", 274005),
    ("C", "disabled", 0, r"\x{100}"): ("out-of-byte-range", 274001),
}


def req(p, s, domain="A", start=0, policy=None, repeat_limit=0):
    if isinstance(p, str):
        p = p.encode()
    if isinstance(s, str):
        s = s.encode()
    return dict(pattern=p.hex(), text=s.hex(), domain=domain, start=start,
                policy=policy or ("sensitive" if domain in ("B", "B-neg") else "disabled"),
                repeat_limit=repeat_limit)


def outcome(captures=(), both=(), anchored=(), all_spans=(), *, code=0, ok=True):
    return dict(ok=ok, code=code, captures=list(captures), both=list(both),
                anchored=list(anchored), all=[list(s) for s in all_spans])


def cases():
    return [
        req("", ""), req("|a", "aba"), req("a|ab", "ab"),
        req("a|ab", "zab", start=1), req("a.*z|a", "aaaaa"),
        req("a*", "aé"), req(r"\B.", "xé", start=1),
        req(r"\Aa", "aa", start=1), req(r"(?m)^a", "x\na", start=2),
        req(r"(?m)$", "a\r\n"), req("(?s:.){2}$", "é🐉"),
        req("é$", "0123456789" * 101 + "é", start=1005),
        req(r"[\x{7f}-\x{10001}]", "\x7fé\ud7ff\ue000\uffff\U00010000"),
        req(r"[\x{10025}-\x{2017f}]", "\U00010024\U00010025\U0002017f\U00020180"),
        req("((a)?b)+", "abb"), req("(a*)*", ""),
        req("(a*)*", "aa"), req("(a*){2,3}", "a"),
        req("(?<g>a){0}", "a"), req("(a?){0,4}?", "a"),
        req("((a){1,3}?){2,4}", "aaa"),
        req("(?U)(?P<a>a{1,2})a*?", "aaaaa"),
        req(r"\s|\v|[[:space:]]", "\x0b\t "),
        req(r"[[:^lower:]][[:punct:]]", "A!a{0_"),
        req(r"[[:foo]", ":o[foo]"), req(r"[A-[:digit:]]", "A]"),
        req(r"a{01}", "a{01}aaa"), req(r"a{1,02}", "a{1,02}"),
        req(r"a{,x}", "a{,x}"), req(r"a*(?m)*", "aaaa"),
        req(r"(?:a{500}){3}", "aaa"),
        req("(?i)k", "kKsk", "B"), req("(?i)[^k]", "Kka", "B"),
        req("(?i)k", "K", "B"),
        req(r"(?i)[[:^upper:]]", "Aa0", "B"),
        req("a(?-i:a)", "AaAA", "B", policy="insensitive"),
        req(r"\xFF+", b"\xff\xff\x80", "C"),
        req(r"\xFF+", b"\xff\xff", "C"),
        req(r"([^\x00-\x7f]*?)\xFF", b"A\x80\xff\x00\xff", "C", start=1),
        req(r"\b.", b"a\x00\xffa", "C", start=1),
        req(r"\S+", b"\x80\x0b\x09\xff", "C"),
        *[req(p, "aaa", domain, policy=policy, repeat_limit=limit)
          for domain, policy, limit, p in DEVIATIONS],
        req(r"\1", "a"), req("a++", "aa"), req("(?<=a)b", "ab"),
        req("[z-a]", "a"), req("a{5,2}", "a"), req("(?x:a)", "a"),
    ]


def run_batch(command, requests):
    if not requests:
        raise AssertionError("no requests submitted")
    lines = "".join(json.dumps(q, separators=(",", ":")) + "\n" for q in requests)
    result = subprocess.run(command, input=lines, text=True, check=True,
                            cwd=ROOT, capture_output=True)
    rows = [json.loads(line) for line in result.stdout.splitlines()]
    if len(rows) != len(requests):
        raise AssertionError(f"{command[0]} returned {len(rows)} rows for {len(requests)} requests")
    return rows


def differential(requests, got, want):
    counts = dict(equal=0, both_reject=0, deviation=0, unexpected_accept=0)
    domains = {domain: set() for domain in "ABC"}
    for q, actual, expected in zip(requests, got, want, strict=True):
        p = bytes.fromhex(q["pattern"]).decode()
        key = (q["domain"], q["policy"], q["repeat_limit"], p)
        exception = DEVIATIONS.get(key)
        if exception is not None:
            reason, code = exception
            if actual["ok"] or not expected["ok"] or actual["code"] != code:
                raise AssertionError(f"invalid {reason} deviation: {q!r}\nV  {actual}\nGo {expected}")
            verdict = "deviation"
        elif actual["ok"] and expected["ok"]:
            verdict = "equal"
            if actual != expected:
                raise AssertionError(f"span/capture mismatch: {q!r}\nV  {actual}\nGo {expected}")
            domains[q["domain"]].update(op for op in ("captures", "both", "anchored", "all") if actual[op])
        elif not actual["ok"] and not expected["ok"]:
            verdict = "both_reject"
        elif not actual["ok"]:
            raise AssertionError(f"unallowlisted rejection: {q!r}: {actual}")
        else:
            counts["unexpected_accept"] += 1
            raise AssertionError(f"V accepted syntax Go rejected: {q!r}")
        counts[verdict] += 1
    require_coverage(domains)
    return counts


def require_coverage(domains):
    for domain, covered in domains.items():
        missing = {"captures", "both", "anchored", "all"} - covered
        if missing:
            raise AssertionError(f"nonempty gate: domain {domain} has no hits for {sorted(missing)}")


def fold_divergences(runner, oracle=None):
    fixtures = [
        (req("(?i)k", "K", "B-neg"), True, True),
        (req("(?i)[^k]", "K", "B-neg"), False, False),
        (req("(?i)k", "K", "B-neg"), False, True),
        (req("(?i)s", "ſ", "B-neg"), False, True),
        (req("(?i)é", "É", "B-neg"), False, True),
        (req("(?i)[^k]", "K", "B-neg"), True, False),
    ]
    requests = [entry[0] for entry in fixtures]
    go_rows = run_batch([oracle], requests) if oracle else [None] * len(requests)
    for (q, v_hit, go_hit), v, go in zip(fixtures, run_batch([runner], requests),
                                        go_rows, strict=True):
        end = len(bytes.fromhex(q["text"]))

        def expectation(hit):
            return outcome([0, end], [0, end], [0, end], [[0, end]]) if hit else outcome()

        if v != expectation(v_hit) or (go is not None and go != expectation(go_hit)):
            raise AssertionError(f"unexpected folding result: {q!r}\nV  {v}\nGo {go}")
    print(f"domain B folding boundaries: {len(fixtures)} cases ({sum(v != g for _, v, g in fixtures)} intentional differences)")


def generated(seed, count):
    rng = random.Random(seed)
    for i in range(count):
        domain = "ABC"[i % 3]
        alphabet = ["a", "b", "c", "Z", "0", "\n"]
        if domain == "A":
            alphabet += ["é", "🐉", "中"]
        if domain == "C":
            alphabet += ["\x80", "\xff", "\x00"]
        names = 0

        def literal(x):
            return rf"\x{ord(x):02x}" if domain == "C" and (ord(x) >= 128 or x == "\x00") else re.escape(x)

        def expr(depth):
            nonlocal names
            if not depth or rng.randrange(5) == 0:
                x = rng.choice(alphabet)
                return rng.choice([(literal(x), x), (".", "Q" if x == "\n" else x),
                                   ("[a-c]", "c"), ("[^b]", "q"), (r"\w", "a"),
                                   (r"\s", "\t"), ("[[:alnum:]]", "Z"), (r"[[:^space:]]", "Q")])
            a, sa = expr(depth - 1)
            b, sb = expr(depth - 1)
            operation = rng.randrange(11)
            if operation == 0:
                return f"(?:{a}|{b})", rng.choice([sa, sb])
            if operation == 1:
                return a + b, sa + sb
            if operation == 2:
                q, n = rng.choice([("*", 2), ("+?", 1), ("?", 0), ("{2,3}", 3),
                                   ("{1,3}?", 2), ("{0}", 0), ("{1,}", 2), ("*?", 2), ("??", 0)])
                return f"({a}){q}", sa * n
            if operation == 3:
                return f"({a})", sa
            if operation == 4 and domain == "B":
                return f"(?i:{a})", sa.swapcase()
            if operation == 5 and domain == "B":
                return f"(?-i:{a})", sa
            if operation == 6:
                return f"(?:{a}|)", rng.choice([sa, ""])
            if operation == 7:
                names += 1
                return f"(?P<g{names}>{a})", sa
            if operation == 8:
                return f"(?U:{a})", sa
            if operation == 9:
                return f"(?:{a}|{b})?", rng.choice([sa, sb, ""])
            return f"(?s:{a})", sa

        p, s = expr(rng.randrange(1, 5))
        if s and rng.randrange(3) == 0:
            pos = rng.randrange(len(s))
            s = s[:pos] + rng.choice(alphabet) + s[pos+1:]
        if rng.randrange(3) == 0:
            s = rng.choice(alphabet) + s + rng.choice(alphabet)
        p = rng.choice(["", "^", r"\b", r"\A", r"\B", "(?m)^", "(?U)", ""]) + p + rng.choice(["", "", "$", r"\b", r"\B", r"\z", "(?m)$"])
        enc = "latin1" if domain == "C" else "utf8"
        offset = len(s[:rng.randrange(len(s) + 1)].encode(enc)) if rng.randrange(2) else 0
        policy = rng.choice(["sensitive", "insensitive"]) if domain == "B" else "disabled"
        yield req(p, s.encode(enc), domain, offset, policy)


def backtracker(text, start, branches, groups, anchor):
    """Independent bounded branch/repeat enumerator with one capture and word context."""
    assert len(text) <= 32

    def ascii_word(pos):
        return 0 <= pos < len(text) and text[pos] in b"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ_abcdefghijklmnopqrstuvwxyz"

    def walk(atoms, capture, trail):
        i = len(trail) - 1
        pos = trail[-1]
        if i == len(atoms):
            if anchor == "both" and pos != len(text):
                return None
            result = [trail[0], pos]
            if groups:
                result.extend((trail[capture[0]], trail[capture[1]]) if capture else (-1, -1))
            return result
        predicate, minimum, maximum, greedy = atoms[i]
        if predicate is None:
            if ascii_word(pos - 1) != ascii_word(pos):
                return walk(atoms, capture, trail + [pos])
            return None
        end = pos
        while end < len(text) and end - pos < maximum and predicate(text[end]):
            end += 1
        candidates = range(pos + minimum, end + 1)
        for point in reversed(candidates) if greedy else candidates:
            result = walk(atoms, capture, trail + [point])
            if result is not None:
                return result
        return None

    for pos in range(start, len(text) + 1) if anchor == "none" else [start]:
        for atoms, capture in branches:
            result = walk(atoms, capture, [pos])
            if result is not None:
                return result
    return []


def domain_d(seed):
    rng = random.Random(seed)
    raw = [
        (r"a", lambda b: b in b"aA"),
        (r"[^b]", lambda b: b not in b"bB"),
        (r"\xFF", lambda b: b == 255),
        (r"[[:upper:]]", lambda b: 65 <= b <= 90 or 97 <= b <= 122),
        (r".", lambda b: b != 10),
    ]
    for i in range(256):
        components = rng.choices(raw, k=rng.randrange(1, 5))
        terms = [rng.choice([(0, 32, True, "*"), (1, 32, False, "+?"),
                             (0, 1, True, "?"), (1, 3, False, "{1,3}?"),
                             (1, 1, True, "")]) for _ in components]
        source = [atom[0] + term[3] for atom, term in zip(components, terms)]
        atoms = [(atom[1], *term[:3]) for atom, term in zip(components, terms)]
        groups = i % 2 == 0
        capture = None
        if groups:
            first = rng.randrange(len(source))
            last = rng.randrange(first + 1, len(source) + 1)
            source[first] = "(?<group>" + source[first]
            source[last-1] += ")"
            capture = (first, last)
        if i % 3 == 0:
            source.append(r"\b")
            atoms.append((None, 0, 0, True))
        branches = [(atoms, capture)]
        p = "(?i)" + "".join(source)
        if i % 5 == 0:
            p += r"|\ba"
            branches.append(([(None, 0, 0, True), (raw[0][1], 1, 1, True)], None))
        text = bytes(rng.choices(b"aAbB\x80\xff\x00\n", k=rng.randrange(33))) if i else b"A"
        start = rng.randrange(len(text) + 1) if i else 0
        cursor_spans = []
        pos, previous_end = 0, -1
        while pos <= len(text):
            span = backtracker(text, pos, branches, groups, "none")
            if not span:
                break
            first, last = span[:2]
            if first != last or first != previous_end:
                cursor_spans.append(span[:2])
                previous_end = last
            pos = last + (first == last)
        yield req(p, text, "D-raw", start, "sensitive"), outcome(
            captures=backtracker(text, start, branches, groups, "none"),
            both=backtracker(text, start, branches, groups, "both"),
            anchored=backtracker(text, start, branches, groups, "start"), all_spans=cursor_spans)
    for data in (b"\xc0\xaf", b"a\xed\xa0\x80", b"\xf4\x90\x80\x80", b"a\xf0\x9f", b"\xff",
                 b"\xe0\x9f\xbf", b"\xf0\x8f\xbf\xbf", b"\xc2a"):
        yield req("a|.", data, "D-strict"), outcome(code=274007)
    yield req(".", "é", "D-strict", start=1), outcome(code=274008)
    yield req(b"\xff", b"a", "D-strict"), outcome(code=274007, ok=False)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--live", action="store_true")
    p.add_argument("--refresh", action="store_true")
    p.add_argument("--seed", type=int, default=268435459)
    p.add_argument("--fuzz", type=int, default=3000)
    args = p.parse_args()
    BUILD.mkdir(parents=True, exist_ok=True)
    oracle = BUILD / "go-oracle"
    if args.live or args.refresh:
        version = subprocess.check_output(["go", "version"], text=True).strip()
        if not re.search(r"\bgo1\.26\.[0-9]+\b", version):
            raise SystemExit(f"Go 1.26 required, found: {version}")
        subprocess.run(["go", "build", "-o", oracle, "."], cwd=HERE, check=True)
        print(f"oracle toolchain: {version}")
    if args.refresh:
        q = cases()
        output = run_batch([oracle], q)
        FIXTURE.write_text(json.dumps(
            [{"request": r, "go": o} for r, o in zip(q, output, strict=True)],
            indent=2) + "\n", encoding="utf-8")
        return
    v = os.environ.get("V") or "v"
    runner = BUILD / "v-oracle"
    subprocess.run([v, "-W", *shlex.split(os.environ.get("VFLAGS", "")), "-o", runner,
                    "tools/oracle/v_runner"], cwd=ROOT, check=True)
    offline = json.loads(FIXTURE.read_text(encoding="utf-8"))
    q = [row["request"] for row in offline]
    expected = [row["go"] for row in offline]
    if {r["domain"] for r in q} != set("ABC"):
        raise AssertionError("fixture must cover each Go domain")
    print(f"offline: {len(q)} cases {differential(q, run_batch([runner], q), expected)}")
    fold_divergences(runner, oracle if args.live else None)
    qq, ee = map(tuple, zip(*domain_d(args.seed)))
    vv = run_batch([runner], qq)
    domain_d_hits = set()
    for r, a, e in zip(qq, vv, ee, strict=True):
        if a != e:
            raise AssertionError(f"bounded reference mismatch: {r!r}\nV   {a}\nref {e}")
        domain_d_hits.update(op for op in ("captures", "both", "anchored", "all") if a[op])
    require_coverage({"D": domain_d_hits})
    print(f"domain D: {len(qq)} cases")
    if args.live:
        if args.fuzz < 3:
            raise SystemExit("--fuzz must exercise all three Go domains")
        go_gold = run_batch([oracle], q)
        if go_gold != expected:
            raise AssertionError("committed golden vectors disagree with live Go oracle")
        qq = q + list(generated(args.seed, args.fuzz))
        print(f"live: {len(q)} fixed + {args.fuzz} fuzz, seed={args.seed}: "
              f"{differential(qq, run_batch([runner], qq), run_batch([oracle], qq))}")


if __name__ == "__main__":
    main()
