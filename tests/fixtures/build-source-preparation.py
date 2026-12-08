#!/usr/bin/env python3
"""Run the workflow script in a fresh directory. Only curl and the Git transport are fixtures."""
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys

PEER_TOKEN = 'fixture-only-peer-canary'
NATIVE = 'fixture-only-native-canary'
OIDC = 'fixture-only-oidc-canary'
REQUEST_TOKEN = 'fixture-only-oidc-request-canary'
OWNER = 'example-org'
GATEWAY = '192.0.2.1'
OIDC_URL = 'https://runner.invalid/oidc?api-version=2&audience=shipyard%3Abuild-source'
API = 'https://api.github.com'

def fake_curl():
    args = sys.argv[1:]
    assert args[0] == '-q' and not set(args) & {'-L', '--location'}
    assert args[args.index('--header') + 1] == '@-'
    method, url = args[args.index('--request') + 1], args[-1]
    auth = sys.stdin.read()
    fixture = json.loads(Path('http.json').read_text())
    native_prefix = f'{API}/repos/{fixture["caller"]}/'
    if url == OIDC_URL:
        expected, value = REQUEST_TOKEN, {'value': OIDC}
    elif url == fixture['issuer']:
        expected, value = OIDC, {'token': PEER_TOKEN}
        body = json.loads(args[args.index('--data-binary') + 1])
        assert body == {'repository': fixture['peer'], 'operation': fixture['operation']} and method == 'POST'
    elif url == API + '/installation/token':
        expected, value = PEER_TOKEN, None
        assert method == 'DELETE'
    else:
        expected = NATIVE if url.startswith(native_prefix) else PEER_TOKEN
        assert method == 'GET'
        values = fixture['responses'][url]
        value = values.pop(0) if len(values) > 1 else values[0]
        Path('http.json').write_text(json.dumps(fixture))
    assert auth == f'Authorization: Bearer {expected}\n'
    assert all(s not in arg for arg in args for s in (NATIVE, PEER_TOKEN, OIDC, REQUEST_TOKEN))
    with open('calls', 'a') as calls:
        print(method, url, file=calls)
    print(json.dumps(value) if value is not None else '')
    print(200 if value is not None else 204, end='')

if Path(sys.argv[0]).name == 'curl':
    fake_curl()
    sys.exit(0)

tmp = Path(sys.argv[1]).resolve()
workflow = json.loads((tmp / 'workflow.json').read_text())
call = workflow['on' if 'on' in workflow else 'true']
assert set(call) == {'workflow_call'} and set(call['workflow_call']['inputs']) == {'revision', 'version', 'expected_merge_sha'}
assert set(workflow['jobs']) == {'prepare'}
job = workflow['jobs']['prepare']
assert set(job) == {'runs-on', 'timeout-minutes', 'permissions', 'outputs', 'steps'}
assert job['runs-on'] == ['self-hosted', 'ci-fresh']
assert job['permissions'] == {'contents': 'read', 'pull-requests': 'read', 'id-token': 'write'}
step, upload = job['steps']
assert step['shell'] == 'python3 -I {0}' and '${{' not in step['run']
assert step['env'] == {'CURRENT_TOKEN': '${{ github.token }}', 'REVISION': '${{ inputs.revision }}',
                       'VERSION': '${{ inputs.version }}', 'EXPECTED_MERGE_SHA': '${{ inputs.expected_merge_sha }}',
                       'BUILD_SOURCE': '${{ vars.SHIPYARD_BUILD_SOURCE }}'}
assert 'http://' not in step['run'].replace('http://{gateway}:8787', '')
assert re.fullmatch(r'actions/upload-artifact@[0-9a-f]{40}', upload['uses'])
assert upload['if'] == "${{ steps.source.outputs.payload_sha256 != '' }}"
assert upload['with']['path'] == '${{ runner.temp }}/source.bundle'
assert upload['with']['if-no-files-found'] == 'error' and upload['with']['retention-days'] == 1
assert all(expr in upload['with']['name'] for expr in ('github.run_id', 'github.run_attempt', 'github.event_name'))
assert set(job['outputs']) == {'result', 'payload_sha256', 'artifact_id'}
assert job['outputs']['artifact_id'] == '${{ steps.upload.outputs.artifact-id }}'
for key in job['outputs']:
    assert call['workflow_call']['outputs'][key]['value'] == '${{ jobs.prepare.outputs.' + key + ' }}'
script = tmp / 'prepare.py'
script.write_text(step['run'])
# Synthetic callers, one per profile, with the repository variable each would set. Plain and pinned peers are also
# callers of their own, with the metadata profile, as the real peer pairs are.
XCODE, LOCK, PINNED, PINNED_PEER, PLAIN, PLAIN_PEER, SHARED_PEER = (
    'app-xcode', 'app-lock', 'app-pinned', 'pin-lib', 'app-plain', 'plain-lib', 'shared-lib')
PAIRS = [(XCODE, SHARED_PEER, 'pinned-xcode'), (LOCK, SHARED_PEER, 'swift-lock'), (PINNED, PINNED_PEER, 'pinned-checkout'),
         (PINNED_PEER, PINNED, 'metadata'), (PLAIN, PLAIN_PEER, 'checkout'), (PLAIN_PEER, PLAIN, 'metadata')]
assert PLAIN.upper() != PLAIN and PLAIN_PEER.upper() != PLAIN_PEER
bin_dir = tmp / 'bin'
bin_dir.mkdir()
(bin_dir / 'curl').symlink_to(Path(__file__).resolve())
env = {**os.environ, 'PATH': f"{bin_dir}:{os.environ['PATH']}", 'GIT_CONFIG_GLOBAL': str(tmp / 'gitconfig'),
       'GIT_CONFIG_NOSYSTEM': '1', 'GIT_TERMINAL_PROMPT': '0', 'HOME': str(tmp)}

def git(*args, cwd=tmp):
    return subprocess.check_output(['git', *args], env=env, cwd=cwd, text=True).strip()

remote = tmp / 'origin.git'
git('init', '--bare', '-q', '-b', 'main', str(remote))
repo = tmp / 'peer'
git('init', '-q', '-b', 'main', str(repo))
(repo / 'gradlew').write_text('#!/bin/sh\nexit 0\n')
(repo / 'gradlew').chmod(0o755)
(repo / 'wrapper').symlink_to('gradlew')
git('add', '.', cwd=repo)
git('-c', 'user.name=Shipyard', '-c', 'user.email=test@example.invalid', 'commit', '-qm', 'locked', cwd=repo)
lock = git('rev-parse', 'HEAD', cwd=repo)
git('-c', 'user.name=Shipyard', '-c', 'user.email=test@example.invalid', 'tag', '-am', 'release', 'v0.3.0', cwd=repo)
git('-c', 'user.name=Shipyard', '-c', 'user.email=test@example.invalid', 'commit', '--allow-empty', '-qm', 'later', cwd=repo)
latest = git('rev-parse', 'HEAD', cwd=repo)
git('push', '-q', str(remote), 'main', 'refs/tags/v0.3.0', 'HEAD:refs/pull/10/head', cwd=repo)

# These canonical GitHub URLs are replaced only in the test's global transport configuration.
peers = {caller: peer for caller, peer, _ in PAIRS}
profiles = {caller: profile for caller, _, profile in PAIRS}
for name in set(peers.values()):
    git('config', '--global', '--add', f'url.{remote.as_uri()}.insteadOf', f'https://github.com/{OWNER}/{name}.git')

def route_table(*defaults):
    # /proc/net/route: the default rows (gateway, hex flags) after a header and a connected-subnet row.
    head = 'Iface\tDestination\tGateway\tFlags\tRefCnt\tUse\tMetric\tMask\tMTU\tWindow\tIRTT\n'
    rows = ['eth0\t0001A8C0\t00000000\t0001\t0\t0\t0\t00FFFFFF\t0\t0\t0\n']
    for gateway, flags in defaults:
        packed = ''.join(f'{int(octet):02X}' for octet in reversed(gateway.split('.')))
        rows.append(f'eth0\t00000000\t{packed}\t{flags}\t0\t0\t0\t00000000\t0\t0\t0\n')
    return head + ''.join(rows)

def pull(repo, number, commit, *, body='', state='open', merged=False, fork=False, base='main'):
    identity = {'full_name': repo, 'id': 12345}
    return dict(number=number, state=state, body=body, merged_at='today' if merged else None, mergeable=True,
                merge_commit_sha=latest, base=dict(repo=identity, ref=base, sha=lock),
                head=dict(repo=dict(full_name='other/repo', id=999) if fork else identity, sha=commit))

def run(name, caller, *, operation=None, body='', revision='', version='', dispatch=False,
        expected_merge='', bad='', **cases):
    d = tmp / name
    d.mkdir()
    repo, peer = f'{OWNER}/{caller}', f'{OWNER}/{peers[caller]}'
    issuer = f'http://{cases.get("gateway", GATEWAY)}:8787/build/token'
    native_pr = pull(repo, 7, latest, body=body, state=cases.get('state', 'open'), fork=cases.get('fork', False),
                     base=cases.get('base', 'main'))
    native_pr['base']['sha'] = cases.get('live_base', lock)
    native_pr.update(cases.get('pr', {}))
    pull_sha = cases.get('pull_sha', latest)
    body = body.replace('$peer', peer).replace('$self', repo)
    native_pr['body'] = body
    url = f'{API}/repos/'
    native_url, pull_url = f'{url}{repo}/pulls/7', f'{url}{peer}/pulls/10'
    responses = {native_url: [native_pr], f'{url}{repo}/pulls/10': [pull(repo, 10, latest, merged=True)],
                 pull_url: [pull(peer, 10, pull_sha, merged=cases.get('merged', False), fork=cases.get('peer_fork', False))],
                 url + peer: [dict(default_branch='main')], f'{url}{peer}/git/ref/heads/main':
                 [dict(ref='refs/heads/main', object=dict(type='commit', sha=cases.get('default_sha', latest)))]}
    if revision:
        responses[f'{url}{peer}/git/commits/{revision}'] = [dict(sha=cases.get('api_sha', revision))]
    if 'later' in cases:
        responses[native_url].append({**native_pr, **cases['later']})
    (d / 'http.json').write_text(json.dumps(dict(caller=repo, peer=peer, issuer=issuer, operation=operation, responses=responses)))
    event = dict(number=7, pull_request={'head': {'sha': cases.get('head', latest)}, 'base': {'sha': lock, 'ref': 'main'},
                                         'body': cases.get('event_body', body)},
                 inputs={'pull_request': cases.get('dispatch_number', '7')})
    (d / 'event').write_text(json.dumps(event))
    runner = {**env, 'GITHUB_REPOSITORY': repo, 'GITHUB_REPOSITORY_ID': '12345', 'CURRENT_TOKEN': NATIVE,
              'ACTIONS_ID_TOKEN_REQUEST_URL': OIDC_URL.split('&')[0], 'ACTIONS_ID_TOKEN_REQUEST_TOKEN': REQUEST_TOKEN,
              'GITHUB_EVENT_NAME': 'workflow_dispatch' if dispatch else 'pull_request', 'GITHUB_SHA': cases.get('event_merge', latest),
              'EXPECTED_MERGE_SHA': expected_merge, 'GITHUB_REF': 'refs/heads/main' if dispatch else 'refs/pull/7/merge',
              'GITHUB_EVENT_PATH': str(d / 'event'), 'GITHUB_OUTPUT': str(d / 'out'), 'RUNNER_TEMP': str(d),
              'REVISION': revision, 'VERSION': version, 'ROUTE_TABLE': str(d / 'route')}
    routes = cases.get('routes', route_table((cases.get('gateway', GATEWAY), '0003')))
    if routes is not None:
        (d / 'route').write_text(routes)
    build_source = cases.get('build_source', json.dumps({'peer': peer, 'profile': profiles[caller]}))
    if build_source is not None:
        runner['BUILD_SOURCE'] = build_source
    if not operation:
        runner.pop('ACTIONS_ID_TOKEN_REQUEST_URL')
        runner.pop('ACTIONS_ID_TOKEN_REQUEST_TOKEN')
    result = subprocess.run([sys.executable, '-I', script], cwd=d, env=runner, capture_output=True, text=True)
    outputs = (d / 'out').read_text() if (d / 'out').exists() else ''
    calls = (d / 'calls').read_text() if (d / 'calls').exists() else ''
    payload = d / 'source.bundle'
    canaries = (NATIVE, PEER_TOKEN, OIDC, REQUEST_TOKEN, base64.b64encode(('x-access-token:' + PEER_TOKEN).encode()).decode())
    assert all(s not in result.stdout + result.stderr + outputs + calls for s in canaries), 'Credential in logs or output'
    if operation and not cases.get('before_mint'):
        assert calls.count('POST ' + issuer) == calls.count('DELETE ' + API + '/installation/token') == 1, (name, result.stderr)
    else:
        assert OIDC_URL not in calls and issuer not in calls, name
    if 'build_source' in cases:
        assert not calls and not (d / 'calls').exists(), (name, 'network used before the build source was accepted')
    if bad:
        assert result.returncode and bad in result.stderr and not outputs and not payload.exists(), (name, result.stderr)
        print('PASS', name, '(refused)')
        return
    assert result.returncode == 0, (name, result.stderr)
    fields = dict(line.split('=', 1) for line in outputs.splitlines())
    data = json.loads(fields['result'])
    if cases.get('closed'):
        assert data == {'is_open': False}
    else:
        assert data['is_open'] and data['caller_sha'] == cases.get('event_merge', latest)
    if operation == 'checkout':
        blob = payload.read_bytes()
        digest = fields['payload_sha256']
        assert hashlib.sha256(blob).hexdigest() == digest != hashlib.sha256(blob + b'!').hexdigest()
        assert not any(s.encode() in blob for s in canaries)
        assert data['checkout_repo'] == peer
        refs = {'refs/heads/source'}
        if data['tag']:
            refs.add('refs/tags/' + data['tag'])
        assert {line.split()[1] for line in git('bundle', 'list-heads', str(payload)).splitlines()} == refs
        bare = d / 'restored.git'
        git('init', '--bare', '-q', '--template=', '-b', 'source', str(bare))
        expected = cases['expected']
        assert data['checkout_sha'] == expected
        (bare / 'shallow').write_text(expected + '\n')
        git('fetch', '-q', '--no-tags', '--no-write-fetch-head', str(payload), *[ref + ':' + ref for ref in refs], cwd=bare)
        git('fsck', '--strict', cwd=bare)
        objects = git('cat-file', '--batch-all-objects', '--batch-check=%(objecttype)', cwd=bare).splitlines()
        assert objects.count('commit') == 1
        contents = subprocess.check_output(['git', 'cat-file', '--batch-all-objects', '--batch'], cwd=bare, env=env)
        assert not any(s.encode() in contents for s in canaries)
        assert git('rev-parse', 'HEAD', cwd=bare) == expected
        assert git('rev-list', '--all', '--count', cwd=bare) == '1'
        if data['tag']:
            assert git('rev-parse', data['tag'], cwd=bare) == git('rev-parse', data['tag'], cwd=remote)
            assert git('rev-parse', data['tag'] + '^{commit}', cwd=bare) == expected
        assert set(git('for-each-ref', '--format=%(refname)', cwd=bare).splitlines()) == refs
        assert git('remote', cwd=bare) == '' and not (bare / 'FETCH_HEAD').exists()
        assert not (bare / 'hooks').exists()
        restored = d / 'working'
        git('-c', 'advice.detachedHead=false', 'clone', '-q', bare.as_uri(), str(restored))
        assert git('rev-parse', 'HEAD', cwd=restored) == expected
        assert (restored / 'gradlew').stat().st_mode & 0o777 == 0o755
        assert (restored / 'wrapper').is_symlink() and os.readlink(restored / 'wrapper') == 'gradlew'
    else:
        assert not fields['payload_sha256'] and not payload.exists() and 'checkout_sha' not in data
    print('PASS', name)
    return data

dep = 'Depends-On: $peer#10'
# GitHub refreshes refs/pull/N/merge when the base advances. A queued PR still builds its event checkout.
def commit_with_parents(message, *parents):
    return git('-c', 'user.name=Shipyard', '-c', 'user.email=test@example.invalid', 'commit-tree',
               'HEAD^{tree}', *[arg for parent in parents for arg in ('-p', parent)], '-m', message, cwd=repo)

event_merge = commit_with_parents('initial test merge', lock, latest)
new_base = commit_with_parents('unrelated change to main', lock)
new_merge = commit_with_parents('regenerated test merge', new_base, latest)
run('unrelated-base-merge', PLAIN_PEER, operation='commit-metadata', event_merge=event_merge,
    live_base=new_base, pr={'merge_commit_sha': new_merge})
meta = run('pinned-metadata', XCODE, operation='commit-metadata', revision=lock)
assert meta['sha'] == lock and meta['source'] == 'context-revision'
for origin in (XCODE, PLAIN_PEER, PINNED_PEER):
    meta = run(origin + '-pr-metadata', origin, operation='pull-metadata', body=dep)
    assert meta['number'] == '10' and meta['sha'] == latest and meta['merged'] is False
meta = run('default-metadata', PLAIN_PEER, operation='commit-metadata')
assert meta['source'] == 'context-repo' and meta['sha'] == latest
meta = run('native-only', PINNED_PEER, body='Depends-On: $self#10')
assert meta['repo'] == f'{OWNER}/{PINNED_PEER}' and meta['merged'] is True
run('closed', LOCK, state='closed', closed=True)
meta = run('swift-lock-plus-order', LOCK, operation='checkout', body=dep, revision=lock,
           version='0.3.0', expected=lock)
assert meta['sha'] == latest and meta['tag'] == 'v0.3.0' and meta['ref'] == 'refs/tags/v0.3.0'
git('update-ref', 'refs/tags/0.4.0', latest, cwd=remote)
run('swift-bare-version', LOCK, operation='checkout', revision=latest, version='0.4.0', expected=latest)
meta = run('pinned-manifest', PINNED, operation='checkout', revision=lock, expected=lock)
assert meta['source'] == '' and meta['ref'] == lock
for origin in (PLAIN, XCODE):
    options = dict(dispatch=True, expected_merge=latest) if origin == XCODE else {}
    meta = run(origin + '-stored-head', origin, operation='checkout', body=dep, expected=latest, **options)
    assert meta['ref'] == 'refs/pull/10/head' and meta['sha'] == latest
run('server-default', PLAIN, operation='checkout', expected=latest)
run('xcode-pin', XCODE, dispatch=True, expected_merge=latest, operation='checkout', revision=lock, expected=lock)
for name, body in [('third-peer', 'Depends-On: other/repo#9'), ('multiple', dep + '\n' + dep), ('invalid', 'Depends-On: $peer#-9')]:
    run(name, PLAIN, body=body, bad='Depends-On')
run('fork', PLAIN, fork=True, bad='same repository')
run('stale-head', PINNED, head=lock, bad='Stale caller')
run('dispatch-stale', XCODE, dispatch=True, expected_merge=lock, bad='merge commit moved')
run('dispatch-not-main', XCODE, dispatch=True, expected_merge=latest, base='old', bad='mergeable')
run('dispatch-not-mergeable', XCODE, dispatch=True, expected_merge=latest, pr={'mergeable': None}, bad='mergeable')
run('dispatch-closed', XCODE, dispatch=True, expected_merge=latest, state='closed', bad='open')
run('bad-dispatch-pr', XCODE, dispatch=True, dispatch_number='1/not-a-ref', expected_merge=latest, bad='number')
run('unsupported-dispatch', PLAIN, dispatch=True, expected_merge=latest, bad='Unsupported dispatch')
run('metadata-source-input', PINNED_PEER, version='1.0.0', bad='Unexpected version')
run('stale-stored-ref', PLAIN, operation='checkout', body=dep, pull_sha=lock, bad='Fetched Git ref')
run('stale-default-ref', PLAIN, operation='checkout', default_sha=lock, bad='Fetched Git ref')
run('gone-during-read', PLAIN, operation='checkout', later={'state': 'closed'}, bad='Caller dependency changed')
run('changed-during-read', PLAIN, operation='checkout', later={'body': f'Depends-On: {OWNER}/{PLAIN_PEER}#10'}, bad='Caller dependency changed')
run('peer-fork', PLAIN, operation='checkout', body=dep, peer_fork=True, bad='fork')
run('wrong-commit', PINNED, operation='checkout', revision=lock, api_sha=latest, bad='differs')
run('wrong-tag', LOCK, operation='checkout', revision=latest, version='0.3.0', bad='Fetched Git ref')
run('missing-tag', LOCK, operation='checkout', revision=latest, version='0.3.1', bad='version tag')
run('invalid-tag', LOCK, revision=latest, version='../main', bad='version tag')
run('retargeted', PLAIN, base='other', bad='Stale caller')
run('edited-dependency', PLAIN, body=dep, event_body='', bad='Caller dependency changed')

run('dispatch-pin-replaced-by-peer', XCODE, dispatch=True, expected_merge=latest, revision=lock, body=dep,
    operation='checkout', before_mint=True, bad='dependency changed')
meta = run('peer-name-case', PLAIN_PEER, operation='pull-metadata', body=f'Depends-On: {OWNER}/{PLAIN.upper()}#10')
assert meta['repo'] == f'{OWNER}/{PLAIN}' and meta['source'] == 'depends-on'
meta = run('native-name-case', PLAIN_PEER, body=f'Depends-On: {OWNER}/{PLAIN_PEER}#10')
assert meta['repo'] == f'{OWNER}/{PLAIN_PEER}' and meta['source'] == 'depends-on'
meta = run('literal-marker', PLAIN_PEER, operation='commit-metadata', body=f'depends-on: {OWNER}/{PLAIN.upper()}#10')
assert meta['source'] == 'context-repo'

# A caller with no valid repository variable is refused before the first request.
good = {'peer': f'{OWNER}/{PLAIN_PEER}', 'profile': 'checkout'}
for name, value in [('unset', None), ('empty', ''), ('invalid-json', '{'), ('not-an-object', '[]'),
                    ('extra-key', json.dumps({**good, 'broker': 'http://192.0.2.9:8787'})),
                    ('missing-peer', json.dumps({'profile': 'checkout'})), ('missing-profile', json.dumps({'peer': good['peer']})),
                    ('unknown-profile', json.dumps({**good, 'profile': 'bogus'})), ('list-profile', json.dumps({**good, 'profile': []})),
                    ('number-peer', json.dumps({**good, 'peer': 7}))] + [
                    (f'bad-peer-{i}', json.dumps({**good, 'peer': peer}))
                    for i, peer in enumerate(('', 'plain-lib', f'{OWNER}/', f'{OWNER}/..', f'{OWNER}/a/b', f'{OWNER}/a b', '-x/y', f'{OWNER}/y\n'))]:
    run('no-source-' + name, PLAIN, build_source=value, bad='no build source')

# The broker is the guest's single default IPv4 gateway. Anything else stops before the identity token is requested.
meta = run('derived-gateway', PLAIN_PEER, operation='commit-metadata', gateway='198.51.100.9')
for name, routes in [('none', route_table()), ('no-gateway-flag', route_table(('192.0.2.1', '0001'))),
                     ('malformed-hex', route_table(('192.0.2.1', '0003')).replace('010200C0', '0102ZZC0')),
                     ('short-hex', route_table(('192.0.2.1', '0003')).replace('010200C0', '0102')),
                     ('missing-file', None), ('empty-file', ''),
                     ('ambiguous', route_table(('192.0.2.1', '0003'), ('192.0.2.2', '0003')))]:
    run('gateway-' + name, PLAIN_PEER, operation='commit-metadata', before_mint=True, routes=routes, bad='default gateway')

# Each profile keeps its own input rules.
run('metadata-revision', PLAIN_PEER, revision=lock, bad='Unexpected revision')
run('checkout-revision', PLAIN, revision=lock, bad='Unexpected revision')
run('pinned-needs-revision', PINNED, operation='checkout', before_mint=True, bad='Missing pinned')
run('lock-needs-version', LOCK, revision=latest, bad='version tag')
run('xcode-dispatch-only', PLAIN, dispatch=True, expected_merge=latest, bad='Unsupported dispatch')
