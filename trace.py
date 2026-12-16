#!/usr/bin/env python3
# Compact view of a TLC counterexample from PipelineRunMatrix: one line per state.
import sys, re
txt = open(sys.argv[1]).read()
for st in re.split(r'\n(?=State \d+: <)', txt)[1:]:
    head = re.match(r'State (\d+): <(\w+)', st)
    def g(v):
        m = re.search(r'/\\ ' + v + r' = (.*?)(?=\n/\\ |\n\n|\Z)', st, re.S)
        return re.sub(r'\s+', ' ', m.group(1)) if m else '?'
    prs = re.findall(r'rv \|-> (\d+), canceled \|-> (\w+), refs \|-> (\{[^}]*\}), cond \|-> "(\w+)", done \|-> (\w+)', g('prLog'))
    p = prs[-1] if prs else None
    pr = f"pr rv{p[0]} {'cancel ' if p[1]=='TRUE' else ''}refs={p[2]} {p[3]}" if p else '?'
    trl = g('trLog')
    trs = []
    for i, seq in enumerate(re.split(r'>>, <<', trl.strip('<> '))):
        vs = re.findall(r'st \|-> "(\w+)", cancelReq \|-> (\w+)', seq)
        trs.append(f"T{i+1}:{vs[-1][0]}{'+c' if vs[-1][1]=='TRUE' else ''}" if vs else f"T{i+1}:-")
    print(f"{head.group(1):>3} {head.group(2):<12} pc={g('pc'):<9} q={g('queued'):<5} {pr:<38} {' '.join(trs)} seen={g('prSeen')}/{g('trSeen')} refs={g('refs')} found={g('found')} made={g('made')} todo={g('todo')}")
