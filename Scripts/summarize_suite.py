#!/usr/bin/env python3
"""Prints a compact summary of a fixture_suite_report.json (problems only)."""
import json, sys
d = json.load(open(sys.argv[1]))
print(d['device'], 'iOS', d['systemVersion'], d.get('note') or '')
for j in d['jobs']:
    p = j['profile']
    print(f"\n== {j.get('fixture')} [{p['resolution']}/{p['codec']}/{p.get('quality', 'standard')}] state={j['state']} outcome={j.get('outcome')} "
          f"{j.get('originalBytes')}->{j.get('outputBytes')} saved={j.get('bytesSaved')} t={j['elapsedSeconds']:.1f}s")
    if j.get('unsupportedReason'): print('   unsupported:', j['unsupportedReason'])
    if j.get('error'): print('   error:', j['error'])
    levels = {}
    for r in j['rows']:
        levels[r['level']] = levels.get(r['level'], 0) + 1
        if r['status'] not in ('preserved', 'changedAsExpected', 'notPresentInSource'):
            print(f"   ! {r['level']}.{r['field']}[{r.get('key') or ''}] {r['status']} req={r['required']} "
                  f"o={r.get('original')} c={r.get('converted')} {r.get('detail') or ''}")
    print('   rows per level:', levels)
