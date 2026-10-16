#!/usr/bin/env python3
"""Verify block dispatch independently of application placement and timing."""
import argparse
import json
from source_corpus import ROOT, RESULTS, CONFIG, sha
from semantic import command
from graphlient import checked

MODES = {'public': {'TUMBLER_BLOCK_DISPATCH': '1'},
         'direct': {'TUMBLER_BLOCK_DISPATCH': '1', 'TUMBLER_PRIVATE_BLOCK_DISPATCH': '1'},
         'mismatch': {'TUMBLER_BLOCK_DISPATCH': '1', 'TUMBLER_PRIVATE_BLOCK_DISPATCH': '1', 'TUMBLER_LOOKUP_BUILD_ID_FOR_TEST': '00' * 20},
         'context': {'TUMBLER_BLOCK_DISPATCH': '1', 'TUMBLER_PRIVATE_BLOCK_DISPATCH': '1', 'TUMBLER_DIRECT_CALLS': '0'},
         'slot-roots': {'TUMBLER_BLOCK_DISPATCH': '1', 'TUMBLER_PRIVATE_BLOCK_DISPATCH': '1', 'TUMBLER_FRAME_ROOTS': '0'}}
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('action', choices=('build', 'verify'))
args = parser.parse_args()
image = json.loads((CONFIG / 'manifest.json').read_text())['base_image']
paths = [p for folder, pattern in [('compiler', '*.rb'), ('runtime', '*.c')] for p in sorted((ROOT / folder).glob(pattern))]
paths += [ROOT / p for p in ('tests/block_dispatch_fixture.rb', 'tests/block_dispatch_verify.rb', 'tools/block_dispatch.py')]
report = {'schema_version': 1, 'date': '2026-10-15', 'cpu': 4, 'image': image,
          'source_sha256': {str(p.relative_to(ROOT)): sha(p) for p in paths}, 'results': {}}
base = 'build/block-dispatch-fixture'
def artifacts():
    return {str(p.relative_to(ROOT)): sha(p) for p in sorted((ROOT / base).rglob('*')) if p.is_file()}
before = artifacts()
if args.action == 'build':
    for mode, extra in MODES.items():
        env = {'TUMBLER_CLASS_OWNER': 'BlockDispatchFixture', 'TUMBLER_CLASS_SIGNATURES': '1', 'TUMBLER_FRAME_ROOTS': '1',
               'TUMBLER_LEXICAL_CONSTANTS': '1', 'TUMBLER_ORDINARY_CALLS': '1', **extra}
        report['results'][mode] = checked(command(image, ['ruby', 'compiler/class_methods.rb', 'tests/block_dispatch_fixture.rb', base + '/' + mode], env, writable=True, cpu=4))
else:
    for mode in MODES:
        probes = ['normal', 'gc-load']
        if mode in ('public', 'direct'):
            probes += ['trace-after']
        if mode == 'direct':
            probes += ['startup-replace', 'startup-alias', 'startup-prepend', 'trace-before']
        for jit in ('off', 'yjit'):
            for probe in probes:
                row = checked(command(image, ['ruby', '--disable-yjit' if jit == 'off' else '--yjit', 'tests/block_dispatch_verify.rb', base + '/' + mode, probe], cpu=4))
                row['verification'] = json.loads(row['stdout'])
                report['results'][f'{mode}/{jit}/{probe}'] = row
            print('verified dispatch', mode, jit, flush=True)
    assert before == artifacts(), 'artifacts changed during verification'
report['artifacts_sha256'] = artifacts()
assert all(sha(ROOT / p) == digest for p, digest in report['source_sha256'].items())
path = RESULTS / ('block-dispatch-' + args.action + '.json')
path.write_text(json.dumps(report, indent=2) + '\n')
print(path)
