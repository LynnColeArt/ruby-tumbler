#!/usr/bin/env python3
"""Measure guarded C dispatch against the Ruby context bridge and ordinary Rails."""
import argparse
import hashlib
import json
import platform
import re
import subprocess
from pathlib import Path

from rails_milestone import ROOT, IMAGE, TAG_SOURCE, container, run

UNITS = {
    'controller-context': (False, False, 'work/rails/store/app/controllers/products_controller.rb'),
    'controller-direct': (True, False, 'work/rails/store/app/controllers/products_controller.rb'),
    'tag-context': (False, True, TAG_SOURCE),
    'tag-direct': (True, False, TAG_SOURCE),
    'tag-fused-direct': (True, True, TAG_SOURCE),
}
MODES = ['ruby', 'context', 'direct', 'fused-direct']


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=('build', 'semantic-check', 'upstream-test', 'isolate', 'verify', 'benchmark'))
    parser.add_argument('--jit', choices=('off', 'yjit'), default='yjit')
    parser.add_argument('--concurrency', type=int, choices=(1, 4), default=1)
    parser.add_argument('--repeat', type=int, default=4)
    args = parser.parse_args()
    if args.repeat < 1:
        parser.error('--repeat must be positive')
    image = subprocess.check_output(['docker', 'image', 'inspect', '--format', '{{.Id}}', IMAGE], text=True).strip()
    flags = ['--yjit'] if args.jit == 'yjit' else ['--disable-yjit']
    results = ROOT / 'benchmarks/results'
    results.mkdir(parents=True, exist_ok=True)
    if args.action == 'build':
        for name, (direct, fused, source) in UNITS.items():
            base = container(image, True)
            env = ['--env', f'TUMBLER_DIRECT_CALLS={int(direct)}', '--env', f'TUMBLER_SAFE_INTERPOLATION={int(fused)}']
            if name.startswith('tag-'):
                env += ['--env', 'TUMBLER_CLASS_OWNER=ActionView::Helpers::TagHelper::TagBuilder',
                        '--env', 'TUMBLER_CLASS_METHODS=content_tag_string']
            run(base[:-1] + env + [image, 'ruby', 'compiler/class_methods.rb', source, f'build/rails-dispatch/{name}'])
        for name, direct in [('context', False), ('direct', True)]:
            base = container(image, True)
            run(base[:-1] + ['--env', f'TUMBLER_DIRECT_CALLS={int(direct)}', image, 'ruby',
                'compiler/class_methods.rb', 'tests/class_dispatch_fixture.rb', f'build/dispatch-tests/{name}'])
        return
    if args.action == 'upstream-test':
        base = container(image)
        output = run(base[:-1] + ['--env', 'TUMBLER_DISPATCH_TEST=1', '--env', 'RAILS_ENV=test',
            '--env', 'BUNDLE_WITHOUT=development', '--env', 'CI=1', '--env', 'PARALLEL_WORKERS=1',
            image, 'sh', '-c', 'cp -R /tumbler/work/rails/store /tmp/store && cd /tmp/store && ruby bin/rails db:prepare && ruby -r /tumbler/experiments/rails/compiled_test_boot.rb bin/rails test'], True)
        summary = re.search(r'\d+ runs, \d+ assertions, \d+ failures, \d+ errors, \d+ skips', output.stdout)
        assert summary and summary.group() == '12 runs, 48 assertions, 0 failures, 0 errors, 0 skips'
        report = {'image': image, 'summary': summary.group(), 'stdout': output.stdout, 'stderr': output.stderr,
                  'binary_sha256': {name: digest(ROOT/'build/rails-dispatch'/name/'tumbler_class.so')
                                    for name in ('controller-direct', 'tag-fused-direct')}}
        path = results / 'rails-dispatch-upstream.json'
    elif args.action == 'semantic-check':
        report = {'image': image, 'results': {}}
        for name in ('context', 'direct'):
            output = run(container(image) + ['ruby', 'tests/class_dispatch_verify.rb', f'/tumbler/build/dispatch-tests/{name}'], True)
            report['results'][name] = json.loads(output.stdout)
        report['fixture_sha256'] = digest(ROOT / 'tests/class_dispatch_fixture.rb')
        report['verify_sha256'] = digest(ROOT / 'tests/class_dispatch_verify.rb')
        path = results / 'rails-dispatch-semantics.json'
    else:
        samples = []
        modes = ['ruby', 'context', 'direct'] if args.action == 'isolate' else MODES
        repeats = 1 if args.action == 'verify' else args.repeat
        if args.action == 'benchmark' and repeats % len(modes):
            parser.error('benchmark repetitions must be a multiple of four for balanced order')
        for repeat in range(repeats):
            shift = repeat % len(modes)
            for position, mode in enumerate(modes[shift:] + modes[:shift]):
                base = container(image)
                if args.action == 'isolate':
                    command = base + ['ruby', *flags, '/tumbler/experiments/class_dispatch.rb', mode,
                                      f'/tumbler/build/dispatch-tests/{mode}']
                else:
                    command = base + ['sh', '-c', 'cp -R /tumbler/work/rails-production /tmp/store && cd /tmp/store && exec ruby ' +
                        ' '.join(flags + ['/tumbler/experiments/rails/production.rb', args.action, mode, args.jit, str(args.concurrency)])]
                sample = json.loads(run(command, True).stdout)
                sample.update(repeat=repeat+1, order_position=position+1)
                samples.append(sample)
                print(mode, repeat+1, sample.get('cpu_seconds', 'isolated'), flush=True)
        if args.action != 'isolate':
            assert len({tuple(sorted(s['content_hashes'].items())) for s in samples}) == 1
            assert all(s['production'] and s['checks'] == 14 and not s['test_gems_loaded'] and
                       s['yjit'] == (args.jit == 'yjit') for s in samples)
            if args.action == 'benchmark':
                assert all(s['requests'] == 500 for s in samples)
                for sample in samples:
                    if sample['mode'] != 'ruby':
                        before, after = sample['native_before'], sample['native_after']
                        assert after['context_calls'] > before['context_calls']
                        assert (after['direct_calls'] > before['direct_calls']) == (sample['mode'] != 'context')
                        assert after['fused'] - before['fused'] == (0 if sample['mode'] == 'direct' else 27250)
                        assert after['fallback'] == before['fallback']
        artifacts = {}
        directories = {name: ROOT/'build/dispatch-tests'/name for name in ('context', 'direct')} if args.action == 'isolate' else {
            name: ROOT/'build/rails-dispatch'/name for name in UNITS}
        for name, directory in directories.items():
            artifacts[name] = {'manifest': json.loads((directory/'manifest.json').read_text()),
                               'binary_sha256': digest(directory/'tumbler_class.so'),
                               'binary_bytes': (directory/'tumbler_class.so').stat().st_size}
        report = {'schema_version': 1, 'image': image, 'samples': samples, 'artifacts': artifacts,
                  'app': json.loads((ROOT/'experiments/rails/app.json').read_text()),
                  'lock_sha256': digest(ROOT/'experiments/rails/Gemfile.lock'),
                  'probe_sha256': digest(ROOT/('experiments/class_dispatch.rb' if args.action == 'isolate' else 'experiments/rails/production.rb')),
                  'loader_sha256': digest(ROOT/'compiler/class_loader.rb'),
                  'compiler_sha256': digest(ROOT/'compiler/class_methods.rb'),
                  'runtime_sha256': digest(ROOT/'runtime/class_methods.c'),
                  'host': {'kernel': platform.release(), 'architecture': platform.machine(), 'cpu_pinned': False,
                           'cpu': next(line.split(':', 1)[1].strip() for line in Path('/proc/cpuinfo').read_text().splitlines() if line.startswith('model name'))}}
        if args.action == 'isolate':
            report['isolation'] = {'calls_per_method': 100000, 'warmup_calls_per_method': 2000,
                                   'driver': 'captured UnboundMethod#bind_call with the same positional argument Array'}
        else:
            report.update(warmup_requests=200, products=100)
        path = results / f'rails-dispatch-{args.action}-{args.jit}-c{args.concurrency}.json'
    path.write_text(json.dumps(report, indent=2) + '\n')
    print(json.dumps(report['results'], indent=2) if args.action == 'semantic-check' else path)


if __name__ == '__main__':
    main()
