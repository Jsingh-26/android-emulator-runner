#!/usr/bin/env python3
# Reads a uiautomator dump and prints JSON about the app's two ad views on the Matches home screen:
# id/element_inline_banner (in the match list) and id/home_banner (bottom banner). A view counts as filled when
# a label starting "Test Ad" (the emulator's test-device stamp; native ads put it before their headline)
# sits inside its bounds.
import sys, re, json
x = open(sys.argv[1], encoding='utf-8', errors='replace').read()
nodes = re.findall(r'<node ([^>]*)', x)
def attr(n, k):
    m = re.search(k + r'="([^"]*)"', n); return m.group(1) if m else ''
def box(n):
    v = [int(a) for a in re.findall(r'\d+', attr(n, 'bounds'))]; return v if len(v) == 4 else None
out = {}
for rid, name in (('element_inline_banner', 'inline'), ('home_banner', 'banner')):
    view = next((n for n in nodes if attr(n, 'resource-id').endswith('id/' + rid)), None)
    if not view: out[name] = None; continue
    b = box(view); inside = [n for n in nodes if (c := box(n)) and b[0] <= c[0] and b[1] <= c[1] and c[2] <= b[2] and c[3] <= b[3] and n is not view]
    labels = [attr(n, 'text') or attr(n, 'content-desc') for n in inside]
    out[name] = {'bounds': b, 'testAd': any(l.strip().startswith('Test Ad') for l in labels),
                 'children': len(inside), 'h': b[3] - b[1]}
out['dialogs'] = [t for t in ('Consent', 'Manage options', 'Dismiss', 'Close app', 'Skip for now')
                  if re.search(r'text="%s"' % re.escape(t), x)]
print(json.dumps(out))
