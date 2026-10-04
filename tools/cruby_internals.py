#!/usr/bin/env python3
"""Pinned CRuby source audit, isolated API kernels, and untimed real-tag counts."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import platform
import statistics
import subprocess
import urllib.request
from rails_milestone import ROOT, IMAGE, container, run
from rails_dispatch import digest

REVISION = '229531a6cfbf07e3caef30dbac24a2a3f3fed482'
SOURCES = ['vm_eval.c', 'vm_insnhelper.c', 'vm_method.c', 'proc.c', 'variable.c', 'class.c',
           'vm.c', 'vm_core.h', 'insns.def', 'gc/default/default.c', 'internal/variable.h', 'internal/vm.h']


def source_audit():
    directory = ROOT/'work/cruby-source'/REVISION
    def fetch(name):
        url = f'https://raw.githubusercontent.com/ruby/ruby/{REVISION}/{name}'
        path = directory/name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(urllib.request.urlopen(url, timeout=30).read())
        return name, {'url': url, 'sha256': digest(path), 'bytes': path.stat().st_size}
    with ThreadPoolExecutor(max_workers=4) as pool:
        files = dict(pool.map(fetch, SOURCES))
    report = {'revision': REVISION, 'files': files}
    (directory/'sources.json').write_text(json.dumps(report, indent=2)+'\n')
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=('source', 'build', 'api', 'tags'))
    parser.add_argument('--jit', choices=('off', 'yjit'), default='yjit')
    args = parser.parse_args()
    results = ROOT/'benchmarks/results'
    results.mkdir(parents=True, exist_ok=True)
    if args.action == 'source':
        report = source_audit()
    else:
        image = subprocess.check_output(['docker', 'image', 'inspect', '--format', '{{.Id}}', IMAGE], text=True).strip()
        report = {'schema_version': 1, 'date': '2026-10-04', 'image': image, 'revision': REVISION,
                  'host': {'kernel': platform.release(), 'architecture': platform.machine(), 'cpu_pinned': False}}
        if args.action == 'build':
            (ROOT/'build/cruby-internals').mkdir(parents=True, exist_ok=True)
            for name in ('api', 'call'):
                command = ('require "rbconfig"; c = RbConfig::CONFIG; '+
                    f'args = ["clang", "-shared", "-fPIC", "-O2", "-Wall", "-Wextra", "-Wno-unused-parameter", '+
                    '"-I"+c["rubyhdrdir"], "-I"+c["rubyarchhdrdir"], '+
                    f'"experiments/cruby_{name}_probe.c", "-ldl", "-L/usr/local/lib", "-lruby", '+
                    f'"-o", "build/cruby-internals/cruby_{name}_probe.so"]; abort unless system(*args)')
                run(container(image, True)+['ruby', '-e', command])
            return
        report['samples'] = []
        if args.action == 'api':
            flags = ['--yjit'] if args.jit == 'yjit' else ['--disable-yjit']
            # Eleven rotations put every operation in every position, in fresh processes.
            for repeat in range(11):
                output = run(container(image)+['ruby', *flags, '/tumbler/experiments/cruby_boundaries.rb', str(repeat)], True)
                sample = json.loads(output.stdout)
                assert REVISION[:10] in sample['ruby'] and sample['yjit'] == (args.jit == 'yjit')
                sample['repeat'] = repeat+1
                report['samples'].append(sample)
                print('api', args.jit, repeat+1, flush=True)
            report['medians'] = {}
            for name in [s['operation'] for s in report['samples'][0]['samples']]:
                items = [s for sample in report['samples'] for s in sample['samples'] if s['operation']==name]
                times = [s['cpu_seconds']*1000 for s in items]
                misses = [s['constant_cache_misses'] for s in items]
                report['medians'][name] = {'cpu_ms_per_200000': statistics.median(times), 'cpu_ms_range': [min(times), max(times)],
                    'objects_per_call': statistics.median(s['allocated_objects']/s['calls'] for s in items),
                    'constant_cache_misses_range': [min(misses), max(misses)]}
        else:
            for mode in ('bridge', 'lexical', 'rooted'):
                base = container(image)
                output = run(base[:-1]+['--env', 'LD_PRELOAD=/tumbler/build/cruby-internals/cruby_call_probe.so', image,
                    'sh', '-c', 'cp -R /tumbler/work/rails-production /tmp/store && cd /tmp/store && exec ruby --yjit '+
                    '/tumbler/experiments/cruby_tag_probe.rb '+mode], True)
                sample = json.loads(output.stdout)
                sample['binary_sha256'] = digest(ROOT/f'build/rails-entry/tag-{mode}/tumbler_class.so')
                report['samples'].append(sample)
                print('diagnostic tags', mode, sample['api_counts'], flush=True)
        report['source_sha256'] = {name: digest(ROOT/name) for name in ['experiments/cruby_api_probe.c',
            'experiments/cruby_call_probe.c', 'experiments/cruby_boundaries.rb', 'experiments/cruby_tag_probe.rb',
            'tools/cruby_internals.py', 'runtime/class_methods.c', 'compiler/class_methods.rb']}
        report['probe_binary_sha256'] = {name: digest(ROOT/f'build/cruby-internals/cruby_{name}_probe.so') for name in ('api', 'call')}
    suffix = '-'+args.jit if args.action == 'api' else ''
    path = results/f'cruby-internals-{args.action}{suffix}.json'
    path.write_text(json.dumps(report, indent=2)+'\n')
    print(path)


if __name__ == '__main__':
    main()
