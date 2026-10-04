#!/usr/bin/env python3
"""Longer pinned HTTP measurements and separate complete-route diagnostics."""
import argparse
import json
import os
import platform
import subprocess
from pathlib import Path
from rails_boundary import SOURCES
from rails_milestone import ROOT, IMAGE, container, run
from rails_dispatch import digest

MODES = ['ruby', 'boundary-base', 'boundary-combined']
UNITS = [f'{kind}-{mode}' for mode in ('base', 'combined') for kind in ('controller', 'tag')]
MEASURED_SOURCES = SOURCES + ['experiments/rails/steady_support.rb', 'tools/rails_steady.py']


def topology(cpu):
    base = Path(f'/sys/devices/system/cpu/cpu{cpu}')
    return {'cpu': cpu, 'core_id': int((base/'topology/core_id').read_text()),
            'package_id': int((base/'topology/physical_package_id').read_text()),
            'siblings': (base/'topology/thread_siblings_list').read_text().strip(),
            'governor': (base/'cpufreq/scaling_governor').read_text().strip()}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=('verify', 'benchmark', 'profile'))
    parser.add_argument('--jit', choices=('off', 'yjit'), default='yjit')
    parser.add_argument('--concurrency', type=int, choices=(1, 4), default=1)
    parser.add_argument('--repeat', type=int, default=3)
    parser.add_argument('--requests', type=int)
    parser.add_argument('--warmup', type=int)
    parser.add_argument('--rate', type=int, default=250)
    parser.add_argument('--server-cpu', type=int, default=4)
    parser.add_argument('--client-cpu', type=int, default=5)
    args = parser.parse_args()
    count = args.requests if args.requests is not None else {'verify': 100, 'benchmark': 5000, 'profile': 2000}[args.action]
    warmup = args.warmup if args.warmup is not None else (100 if args.action == 'verify' else 2000)
    if args.repeat < 1 or (args.action == 'benchmark' and args.repeat % 3) or count < 1 or warmup < 1 or args.rate < 1:
        parser.error('positive load counts and balanced repetitions required')
    if args.action != 'profile' and count % 2:
        parser.error('mixed routes require an even request count')
    assert {args.server_cpu, args.client_cpu} <= os.sched_getaffinity(0)
    placement = [topology(cpu) for cpu in (args.server_cpu, args.client_cpu)]
    assert len({(p['package_id'], p['core_id']) for p in placement}) == 2, 'different physical cores required'
    image = subprocess.check_output(['docker', 'image', 'inspect', '--format', '{{.Id}}', IMAGE], text=True).strip()
    prior = json.loads((ROOT/'docs/results/rails-boundary-audit.json').read_text())
    assert image == prior['image']
    binaries = {name: digest(ROOT/f'build/rails-boundary/{name}/tumbler_class.so') for name in UNITS}
    assert all(value == prior['rebuilt_binaries_match_measured_hashes'][name] for name, value in binaries.items())
    sources = {name: digest(ROOT/name) for name in MEASURED_SOURCES}
    prepared = {str(p.relative_to(ROOT)):digest(p) for p in sorted((ROOT/'work/rails-production').rglob('*')) if p.is_file()}
    metadata = {f'build/rails-boundary/{name}/{file}':digest(ROOT/f'build/rails-boundary/{name}/{file}')
                for name in UNITS for file in ('manifest.json', 'expected.marshal')}
    report = {'schema_version': 1, 'date': '2026-10-04', 'image': image, 'action': args.action,
        'host': {'kernel': platform.release(), 'architecture': platform.machine(), 'cpu_pinned': True,
                 'placement': placement, 'exclusive_cores': False,
                 'cpu': next(line.split(':', 1)[1].strip() for line in Path('/proc/cpuinfo').read_text().splitlines() if line.startswith('model name'))},
        'source_sha256': sources, 'binary_sha256': binaries, 'prepared_sha256': prepared, 'metadata_sha256': metadata,
        'semantic_provenance': {'commit': '469d2adee503276455790707466284eccba28b27',
            'audit_sha256': digest(ROOT/'docs/results/rails-boundary-audit.json'), 'focused_checks': 3030,
            'upstream_summary': prior['upstream_summary']},
        'app': json.loads((ROOT/'experiments/rails/app.json').read_text()),
        'lock_sha256': digest(ROOT/'experiments/rails/Gemfile.lock'),
        'measurement': {'requests': count, 'warmup_requests': warmup, 'offered_rps': args.rate, 'products': 100}, 'samples': []}
    if args.action == 'profile':
        plan = [(1, i+1, mode, route, kind) for i, (mode, route, kind) in enumerate(
            (m, r, k) for m in ('ruby', 'boundary-combined') for r in ('index', 'detail') for k in ('cpu', 'object'))]
    else:
        plan = []
        for repeat in range(args.repeat if args.action == 'benchmark' else 1):
            shift = repeat % 3
            plan.extend((repeat+1, i+1, mode, 'mix', None) for i, mode in enumerate(MODES[shift:]+MODES[:shift]))
    suffix = f'-{args.jit}-c{args.concurrency}'
    path = ROOT/f'benchmarks/results/rails-steady-{args.action}{suffix}.json'
    path.parent.mkdir(parents=True, exist_ok=True)
    for repeat, position, mode, route, kind in plan:
        env = {'TUMBLER_STEADY': '1', 'TUMBLER_SERVER_CPU': str(args.server_cpu), 'TUMBLER_CLIENT_CPU': str(args.client_cpu),
               'TUMBLER_REQUESTS': str(count), 'TUMBLER_WARMUP': str(warmup), 'TUMBLER_ROUTE': route, 'TUMBLER_RATE': str(args.rate)}
        if kind:
            env['TUMBLER_PROFILE'] = kind
        base = container(image)
        additions = ['--cpuset-cpus', f'{args.server_cpu},{args.client_cpu}']
        for key, value in env.items():
            additions += ['--env', f'{key}={value}']
        flags = '--yjit' if args.jit == 'yjit' else '--disable-yjit'
        command = base[:-1]+additions+[image, 'sh', '-c',
            'cp -R /tumbler/work/rails-production /tmp/store && cd /tmp/store && exec ruby '+
            f'{flags} /tumbler/experiments/rails/production.rb benchmark {mode} {args.jit} {args.concurrency}']
        sample = json.loads(run(command, True).stdout)
        sample.update(repeat=repeat, order_position=position)
        assert sample['checks'] == 14 and sample['production'] and not sample['test_gems_loaded']
        assert sample['diagnostic_only'] == bool(kind) and sample['profiler_loaded'] == bool(kind)
        assert sample['requests'] == count and sample['warmup_requests'] == warmup and sample['yjit'] == (args.jit == 'yjit')
        report['samples'].append(sample)
        assert all(value == digest(ROOT/name) for name, value in sources.items()), 'source changed during run'
        assert all(value == digest(ROOT/f'build/rails-boundary/{name}/tumbler_class.so') for name, value in binaries.items())
        assert all(value == digest(ROOT/name) for name, value in {**prepared, **metadata}.items()), 'prepared input changed'
        report['complete'] = len(report['samples']) == len(plan)
        path.write_text(json.dumps(report, indent=2)+'\n')
        print(mode, route, kind or 'timing', repeat, round(sample['cpu_seconds']*1000, 2), 'ms', flush=True)
    assert len({tuple(sorted(s['content_hashes'].items())) for s in report['samples']}) == 1
    print(path, flush=True)


if __name__ == '__main__':
    main()
