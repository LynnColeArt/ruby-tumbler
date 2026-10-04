#!/usr/bin/env python3
"""Compare staged String output on the real product index against pristine ERB."""
import argparse
import json
import os
import platform
import re
import statistics
import subprocess
from pathlib import Path
from semantic import SOURCES, build, command, digest, parsed
from rails_milestone import ROOT, IMAGE, run
from rails_steady import topology

BASE = 'build/materialized-continuation/rails'
INPUTS = SOURCES + ['compiler/deferred_strings.rb', 'compiler/scalar_strings.rb',
                   'experiments/rails/product_renderer.rb', 'experiments/rails/steady_support.rb',
                   'tests/rails_renderer_verify.rb', 'tools/materialized_rails.py']
MODES = ['original', 'staged-ruby', 'nomaterialize', 'native']


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=('build', 'verify', 'benchmark'))
    parser.add_argument('--jit', choices=('off', 'yjit'), default='yjit')
    parser.add_argument('--concurrency', type=int, choices=(1, 4), default=1)
    parser.add_argument('--requests', type=int, default=1000)
    parser.add_argument('--warmup', type=int, default=500)
    parser.add_argument('--rate', type=int, default=100)
    args = parser.parse_args()
    if args.requests < 1 or args.warmup < 1 or args.rate < 1:
        parser.error('positive load parameters required')
    image = subprocess.check_output(['docker', 'image', 'inspect', '--format', '{{.Id}}', IMAGE], text=True).strip()
    if args.action == 'build':
        for mode, env in [('native', {}), ('nomaterialize', {'TUMBLER_DISABLE_STRING_MATERIALIZATION': '1'})]:
            build(image, 'experiments/rails/product_renderer.rb', mode, env, BASE)
        return
    sources = {name: digest(ROOT/name) for name in INPUTS}
    prepared = {str(p.relative_to(ROOT)): digest(p) for p in (ROOT/'work/rails-production').rglob('*') if p.is_file()}
    artifacts = {f'{BASE}/{mode}/{file}': digest(ROOT/BASE/mode/file)
                 for mode in ('native', 'nomaterialize') for file in ('manifest.json', 'semantic-ir.json', 'methods.ll', 'tumbler_class.so', 'expected.marshal')}
    report = {'schema_version': 1, 'image': image, 'date': '2026-10-04', 'build_root': BASE,
              'source_sha256': sources, 'prepared_sha256': prepared, 'artifact_sha256': artifacts,
              'app': json.loads((ROOT/'experiments/rails/app.json').read_text()),
              'lock_sha256': digest(ROOT/'experiments/rails/Gemfile.lock'),
              'host': {'kernel': platform.release(), 'architecture': platform.machine(), 'exclusive_cores': False},
              'jit': args.jit, 'concurrency': args.concurrency, 'samples': []}
    if args.action == 'verify':
        report['focused'] = {}
        for mode in ('native', 'nomaterialize'):
            report['focused'][mode] = parsed(image, ['sh', '-c', 'cp -R /tumbler/work/rails-production /tmp/store && cd /tmp/store && exec ruby /tumbler/tests/rails_renderer_verify.rb /tumbler/'+BASE+'/'+mode+' '+mode])
    assert {4, 5} <= os.sched_getaffinity(0)
    report['host']['placement'] = [topology(cpu) for cpu in (4, 5)]
    assert len({(p['package_id'], p['core_id']) for p in report['host']['placement']}) == 2
    requests, warmup = (20, 20) if args.action == 'verify' else (args.requests, args.warmup)
    report['measurement'] = {'requests': requests, 'warmup': warmup, 'offered_rps': args.rate, 'route': 'index', 'products': 100}
    for repeat in range(4 if args.action == 'benchmark' else 1):
        shift = repeat % 4
        for position, mode in enumerate(MODES[shift:]+MODES[:shift]):
            env = {'TUMBLER_STEADY': '1', 'TUMBLER_SERVER_CPU': '4', 'TUMBLER_CLIENT_CPU': '5',
                   'TUMBLER_REQUESTS': str(requests), 'TUMBLER_WARMUP': str(warmup),
                   'TUMBLER_ROUTE': 'index', 'TUMBLER_RATE': str(args.rate)}
            if mode != 'original':
                env['TUMBLER_PRODUCT_RENDERER'] = 'ruby' if mode == 'staged-ruby' else mode
                env['TUMBLER_RENDERER_UNIT'] = '/tumbler/'+BASE+'/'+mode
            flags = '--yjit' if args.jit == 'yjit' else '--disable-yjit'
            sample = json.loads(run(command(image, ['sh', '-c', 'cp -R /tumbler/work/rails-production /tmp/store && cd /tmp/store && exec ruby '+flags+' /tumbler/experiments/rails/production.rb benchmark ruby '+args.jit+' '+str(args.concurrency)], env, cpu='4,5'), True).stdout)
            assert sample['checks'] == 14 and sample['production'] and not sample['test_gems_loaded']
            assert not sample['diagnostic_only'] and not sample['profiler_loaded']
            assert sample['requests'] == requests and sample['yjit'] == (args.jit == 'yjit')
            if mode == 'native':
                before, after = sample['native_before'], sample['native_after']
                assert after['continuation_materialized'] - before['continuation_materialized'] == requests * 100
                assert after['continuation_fallbacks'] == before['continuation_fallbacks']
            sample.update(renderer_mode=mode, repeat=repeat+1, order_position=position+1)
            report['samples'].append(sample)
            assert all(digest(ROOT/name) == value for name, value in {**sources, **prepared, **artifacts}.items()), 'measurement input changed'
            path = ROOT/f'benchmarks/results/materialized-rails-{args.action}-{args.jit}-c{args.concurrency}.json'
            report['complete'] = len(report['samples']) == (16 if args.action == 'benchmark' else 4)
            path.write_text(json.dumps(report, indent=2)+'\n')
            print(mode, repeat+1, round(sample['cpu_seconds'], 4), sample['allocated_objects'], flush=True)
    assert len({tuple(sorted(s['content_hashes'].items())) for s in report['samples']}) == 1, 'original and staged HTTP bytes differ'
    report['response_hashes_equal'] = True
    if args.action == 'benchmark':
        report['medians'] = {mode: {'cpu_seconds': statistics.median(s['cpu_seconds'] for s in report['samples'] if s['renderer_mode'] == mode),
            'allocated_objects': statistics.median(s['allocated_objects'] for s in report['samples'] if s['renderer_mode'] == mode),
            'rss_kib': statistics.median(s['after_gc']['rss_kib'] for s in report['samples'] if s['renderer_mode'] == mode),
            'peak_rss_kib': statistics.median(s['after_burst']['peak_rss_kib'] for s in report['samples'] if s['renderer_mode'] == mode),
            'p95_ms': statistics.median(s['latency_ms']['p95'] for s in report['samples'] if s['renderer_mode'] == mode)} for mode in MODES}
    path.write_text(json.dumps(report, indent=2)+'\n')
    print(path)


if __name__ == '__main__':
    main()
