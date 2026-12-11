#!/usr/bin/env python3
# Measures where the emulator's data goes: polls sing-box's local API every 2 s and keeps, per connection, its host
# (sniffed name, else IP), route (mumbai or direct) and bytes. On SIGTERM/SIGINT writes a per-host summary as JSON
# to argv[1] and prints the top hosts. Usage: hosts.py out.json &  ...  kill %1
import json, signal, sys, time, urllib.request, collections
conns = {}
def poll():
    try: d = json.load(urllib.request.urlopen('http://127.0.0.1:9090/connections', timeout=3))
    except Exception: return
    for c in d.get('connections') or []:
        m = c.get('metadata') or {}
        host = m.get('host') or m.get('destinationIP') or '?'
        route = (c.get('chains') or ['?'])[0]
        conns[c['id']] = (host, route, c.get('upload', 0), c.get('download', 0))
def done(*_):
    poll()
    agg = collections.defaultdict(lambda: [0, 0, 0, set()])
    for host, route, up, down in conns.values():
        a = agg[host]; a[0] += up; a[1] += down; a[2] += 1; a[3].add(route)
    rows = sorted(({'host': h, 'upMB': round(a[0] / 1e6, 2), 'downMB': round(a[1] / 1e6, 2), 'conns': a[2], 'route': sorted(a[3])}
                   for h, a in agg.items()), key=lambda r: -(r['upMB'] + r['downMB']))
    tot = {r: round(sum(x['upMB'] + x['downMB'] for x in rows if r in x['route']), 1) for r in ('mumbai', 'direct')}
    json.dump({'totalsMB': tot, 'hosts': rows}, open(sys.argv[1], 'w'), indent=1)
    print('data MB by route:', tot)
    for x in rows[:25]: print(f"  {x['downMB']:8.2f} down {x['upMB']:7.2f} up  {x['route']}  {x['host']}")
    sys.exit(0)
signal.signal(signal.SIGTERM, done); signal.signal(signal.SIGINT, done)
while True: poll(); time.sleep(2)
