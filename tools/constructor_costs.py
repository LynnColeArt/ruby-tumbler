#!/usr/bin/env python3
"""Attribute constructor allocations, separately from complete-query timing."""
import json
from source_corpus import ROOT, RESULTS, CONFIG, container, sha, validate, validate_dependencies
from graphlient import checked

manifest = json.loads((CONFIG / 'manifest.json').read_text())
project = next(p for p in manifest['projects'] if p['id'] == 'ashkan18--graphlient')
validate(project)
prepared = json.loads((RESULTS / 'source-corpus-build-repaired.json').read_text())['projects'][project['id']]
validate_dependencies(project, prepared, True)
image = prepared['image']
prefix = container(image, 4)
prefix[-1:-1] = ['--mount', f'type=bind,source={ROOT},target=/tumbler,readonly']
paths = [p for folder, pattern in [('compiler', '*.rb'), ('runtime', '*.c')] for p in sorted((ROOT / folder).glob(pattern))]
paths += [ROOT / p for p in ('tests/constructor_cost_probe.rb', 'tools/constructor_costs.py')]
report = {'schema_version': 1, 'date': '2026-10-14', 'cpu': 4, 'runtime_image': image,
          'upstream_commit': project['commit'], 'source_sha256': {str(p.relative_to(ROOT)): sha(p) for p in paths},
          'artifacts_sha256': {str(f.relative_to(ROOT)): sha(f) for f in sorted((ROOT / 'build/graphlient-constructor/constructor').iterdir())}, 'results': {}}
for jit in ('off', 'yjit'):
    for kind in ('none', 'proc', 'literal'):
        for mode in ('ruby', 'native'):
            row = checked(prefix + ['ruby', '--disable-yjit' if jit == 'off' else '--yjit', '/tumbler/tests/constructor_cost_probe.rb', mode, kind])
            row['diagnostic'] = json.loads(row['stdout'])
            report['results'][f'{jit}/{kind}/{mode}'] = row
            print(jit, kind, mode, row['diagnostic']['per_call'], row['diagnostic']['imemo_deltas'], flush=True)
        native = report['results'][f'{jit}/{kind}/native']['diagnostic']
        ruby = report['results'][f'{jit}/{kind}/ruby']['diagnostic']
        extra = 0 if kind == 'none' else 1000
        assert native['allocations'] - ruby['allocations'] == extra
        assert native['imemo_deltas'].get('imemo_cref', 0) - ruby['imemo_deltas'].get('imemo_cref', 0) == extra
assert all(sha(ROOT / p) == digest for p, digest in report['source_sha256'].items())
assert all(sha(ROOT / p) == digest for p, digest in report['artifacts_sha256'].items())
validate(project)
path = RESULTS / 'graphlient-constructor-costs.json'
path.write_text(json.dumps(report, indent=2) + '\n')
print(path)
