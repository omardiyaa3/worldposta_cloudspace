#!/usr/bin/env python3
"""Replace the screenshots of one App Store screenshot set, keeping the given order.
   asc_screenshots.py <screenshot-set-id> <png> [<png> …]
Deletes what the set holds, uploads the files (App Store Connect upload
operations + MD5 commit), waits until Apple has processed them, then fixes the order.
Uses asc.py (team API key)."""
import hashlib, os, sys, time
import requests
from asc import call

SET, FILES = sys.argv[1], sys.argv[2:]

s, cur = call('GET', f'/v1/appScreenshotSets/{SET}/relationships/appScreenshots')
for x in cur.get('data', []):
    st, _ = call('DELETE', f"/v1/appScreenshots/{x['id']}")
    print('deleted', x['id'], st)

ids = []
for f in FILES:
    data = open(f, 'rb').read()
    s, r = call('POST', '/v1/appScreenshots', {'data': {'type': 'appScreenshots',
        'attributes': {'fileName': os.path.basename(f), 'fileSize': len(data)},
        'relationships': {'appScreenshotSet': {'data': {'type': 'appScreenshotSets', 'id': SET}}}}})
    if s != 201:
        sys.exit(f'reserve {f}: {s} {r}')
    sid = r['data']['id']
    for op in r['data']['attributes']['uploadOperations']:
        hdr = {h['name']: h['value'] for h in op.get('requestHeaders', [])}
        chunk = data[op['offset']:op['offset'] + op['length']]
        up = requests.request(op['method'], op['url'], headers=hdr, data=chunk)
        if up.status_code >= 300:
            sys.exit(f'upload {f}: {up.status_code}')
    s, r = call('PATCH', f'/v1/appScreenshots/{sid}', {'data': {'type': 'appScreenshots', 'id': sid,
        'attributes': {'uploaded': True, 'sourceFileChecksum': hashlib.md5(data).hexdigest()}}})
    print('uploaded', os.path.basename(f), sid, s)
    ids.append(sid)

for _ in range(60):
    states = []
    for sid in ids:
        s, r = call('GET', f'/v1/appScreenshots/{sid}')
        states.append(r['data']['attributes']['assetDeliveryState']['state'])
    if all(x == 'COMPLETE' for x in states):
        break
    if any(x == 'FAILED' for x in states):
        sys.exit(f'processing failed: {states}')
    time.sleep(5)
print('states', states)
s, _ = call('PATCH', f'/v1/appScreenshotSets/{SET}/relationships/appScreenshots',
            {'data': [{'type': 'appScreenshots', 'id': i} for i in ids]})
print('order', s)
