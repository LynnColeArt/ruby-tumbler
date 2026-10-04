#!/usr/bin/env python3
"""Untimed proof that actual GC invokes the compiled unit's marking callback."""
import json
import re
import subprocess
from rails_milestone import ROOT, IMAGE, container, run
from rails_dispatch import digest

image = subprocess.check_output(['docker', 'image', 'inspect', '--format', '{{.Id}}', IMAGE], text=True).strip()
run(container(image, True)+['clang', '-shared', '-fPIC', '-O2', 'experiments/root_mark_probe.c',
                           '-ldl', '-o', 'build/entry-tests/root_mark_probe.so'])
report = {'image': image, 'results': {}, 'probe_sha256': digest(ROOT/'experiments/root_mark_probe.c')}
for mode in ('lexical', 'rooted'):
    base = container(image)
    output = run(base[:-1]+['--env', 'LD_PRELOAD=/tumbler/build/entry-tests/root_mark_probe.so', image,
        'ruby', 'tests/class_roots_verify.rb', f'/tumbler/build/entry-tests/roots-{mode}'], True)
    probe = json.loads(re.search(r'TUMBLER_ROOT_PROBE (\{.*\})', output.stderr).group(1))
    assert (probe['native_mark_calls'] > 0) == (mode == 'rooted')
    report['results'][mode] = {'test': json.loads(output.stdout), 'probe': probe,
        'binary_sha256': digest(ROOT/f'build/entry-tests/roots-{mode}/tumbler_class.so')}
report['verify_sha256'] = digest(ROOT/'tests/class_roots_verify.rb')
path = ROOT/'benchmarks/results/rails-entry-root-probe.json'
path.write_text(json.dumps(report, indent=2)+'\n')
print(json.dumps(report, indent=2))
