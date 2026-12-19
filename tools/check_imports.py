#!/usr/bin/env python3
"""Conservative local V import audit; not a parser or full dependency resolver."""
import argparse
import json
import re
from pathlib import Path
ROOT = Path(__file__).resolve().parents[1]
EXCLUDED = {'vendor','drift_tests','dist','build','profiles','governance','verifier','tools','__pycache__'}
IMPORT = re.compile(r'^\s*import\s+([A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*)(?:\s|$|\{)', re.M)
MODULE = re.compile(r'^\s*module\s+([A-Za-z_]\w*)', re.M)
RUNTIME = {'base.context', 'base.errors', 'memory', 'memory.arena', 'sync.stdatomic'}
ENTRYPOINT = {'base.context', 'base.errors', 'regexp'}
DEP = re.compile(r"^\s*dependencies:\s*\[([^\]]*)\]", re.M | re.S)
MANIFEST = {"https://github.com/radoxv/base", "https://github.com/radoxv/memory"}

def scan(root):
    paths = [p for p in root.rglob('*.v') if not any(x.startswith('.') or x in EXCLUDED for x in p.relative_to(root).parts)]
    modules = {}
    for p in paths:
        m = MODULE.search(p.read_text(encoding='utf-8'))
        if m and m[1] != 'main' and not p.name.endswith('_test.v'):
            key = '.'.join(p.parent.relative_to(root).parts) or m[1]
            modules.setdefault(key, set()).add(m[1])
    edges, entrypoints, external, violations = set(), set(), set(), []
    match = DEP.search((root/'v.mod').read_text(encoding='utf-8'))
    if not match or set(re.findall(r"'([^']*)'", match[1])) != MANIFEST:
        violations.append("v.mod must declare exactly radoxv/base and radoxv/memory")
    if modules != {'regexp': {'regexp'}}:
        violations.append(f"expected one flat runtime module, got {modules}")
    for p in paths:
        if p.name.endswith('_test.v'):
            continue
        module = MODULE.search(p.read_text(encoding='utf-8'))
        src = module[1] if module else ''
        for dst in IMPORT.findall(p.read_text(encoding='utf-8')):
            allowed = ENTRYPOINT if src == 'main' else RUNTIME
            if dst not in allowed:
                violations.append(f'{p.relative_to(root)} imports disallowed module {dst}')
            if src in modules and dst in modules:
                edges.add((src, dst))
            elif dst in modules:
                entrypoints.add((str(p.relative_to(root)), dst))
            else:
                external.add((str(p.relative_to(root)), dst))
    adj = {n: [] for n in modules}
    for a,b in edges:
        adj[a].append(b)
    visiting, done = set(), set()
    def visit(n):
        if n in visiting:
            violations.append(f'local import cycle through {n}')
            return
        if n in done:
            return
        visiting.add(n)
        for x in adj[n]:
            visit(x)
        visiting.remove(n)
        done.add(n)
    for n in sorted(adj):
        visit(n)
    return {'scope':'direct local source imports; all branches conservatively included; no VPM/FFI/compiler resolution', 'modules':sorted(modules), 'runtime_import_candidates':sorted(edges), 'entrypoint_import_candidates':sorted(entrypoints), 'unresolved_or_external':sorted(external), 'violations':violations}

def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('--root',type=Path,default=ROOT)
    a=p.parse_args()
    report=scan(a.root.resolve())
    print(json.dumps(report,indent=2))
    raise SystemExit(1 if report['violations'] else 0)

if __name__ == '__main__':
    main()
