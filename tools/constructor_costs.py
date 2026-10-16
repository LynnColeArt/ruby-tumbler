#!/usr/bin/env python3
"""Attribute constructor allocations, separately from complete-query timing."""
import json
import argparse
from source_corpus import ROOT, RESULTS, CONFIG, container, sha, validate, validate_dependencies
from graphlient import checked

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--blocks', action='store_true')
args = parser.parse_args()
base = 'build/graphlient-blocks' if args.blocks else 'build/graphlient-constructor'
modes = ('ruby', 'constructor', 'public', 'direct') if args.blocks else ('ruby', 'native')
manifest = json.loads((CONFIG / 'manifest.json').read_text())
project = next(p for p in manifest['projects'] if p['id'] == 'ashkan18--graphlient')
validate(project)
prepared = json.loads((RESULTS / 'source-corpus-build-repaired.json').read_text())['projects'][project['id']]
validate_dependencies(project, prepared, True)
image = prepared['image']
prefix = container(image, 4)
prefix[-1:-1] = ['--mount', f'type=bind,source={ROOT},target=/tumbler,readonly', '--env', 'TUMBLER_GRAPHLIENT_CONSTRUCTOR_BASE=/tumbler/' + base]
paths = [p for folder, pattern in [('compiler', '*.rb'), ('runtime', '*.c')] for p in sorted((ROOT / folder).glob(pattern))]
paths += [ROOT / p for p in ('tests/constructor_cost_probe.rb', 'tools/constructor_costs.py')]
report = {'schema_version': 1, 'date': '2026-10-15' if args.blocks else '2026-10-14', 'cpu': 4, 'runtime_image': image,
          'upstream_commit': project['commit'], 'source_sha256': {str(p.relative_to(ROOT)): sha(p) for p in paths},
          'artifacts_sha256': {str(f.relative_to(ROOT)): sha(f) for mode in modes if mode != 'ruby' for f in sorted((ROOT / base / ('constructor' if mode == 'native' else mode)).iterdir())}, 'results': {}}
for jit in ('off', 'yjit'):
    for kind in ('none', 'proc', 'literal'):
        for mode in modes:
            row = checked(prefix + ['ruby', '--disable-yjit' if jit == 'off' else '--yjit', '/tumbler/tests/constructor_cost_probe.rb', mode, kind])
            row['diagnostic'] = json.loads(row['stdout'])
            report['results'][f'{jit}/{kind}/{mode}'] = row
            print(jit, kind, mode, row['diagnostic']['per_call'], row['diagnostic']['imemo_deltas'], flush=True)
        ruby = report['results'][f'{jit}/{kind}/ruby']['diagnostic']
        for mode in modes[1:]:
            native = report['results'][f'{jit}/{kind}/{mode}']['diagnostic']
            extra = 0 if kind == 'none' or mode == 'direct' else 1000
            assert native['allocations'] - ruby['allocations'] == extra
            assert native['imemo_deltas'].get('imemo_cref', 0) - ruby['imemo_deltas'].get('imemo_cref', 0) == extra
            if mode == 'direct':
                assert native['stats']['block_private_calls'] == (0 if kind == 'none' else 2000)
assert all(sha(ROOT / p) == digest for p, digest in report['source_sha256'].items())
assert all(sha(ROOT / p) == digest for p, digest in report['artifacts_sha256'].items())
validate(project)
path = RESULTS / ('graphlient-blocks-costs.json' if args.blocks else 'graphlient-constructor-costs.json')
path.write_text(json.dumps(report, indent=2) + '\n')
print(path)
