#!/usr/bin/env python3
"""Independent ancestry/ordinary-dispatch controls through production Rails."""
import argparse
import json
import platform
import re
import subprocess
from pathlib import Path
from rails_milestone import ROOT, IMAGE, TAG_SOURCE, container, run
from rails_dispatch import digest

OPTIONS = {'base': (False, False), 'shadow': (True, False), 'ordinary': (False, True), 'combined': (True, True)}
MODES = ['ruby']+[f'boundary-{name}' for name in OPTIONS]
UNITS = [f'{kind}-{mode}' for mode in OPTIONS for kind in ('controller', 'tag')]
SOURCES = ['compiler/class_methods.rb', 'compiler/class_loader.rb', 'runtime/class_methods.c', 'runtime/native.c',
           'runtime/method_lookup.c', 'experiments/rails/production.rb', 'experiments/rails/compiled_test_boot.rb',
           'tools/rails_boundary.py', 'tests/class_verify.rb', 'tests/class_dispatch_verify.rb',
           'tests/class_constants_verify.rb', 'tests/class_roots_verify.rb', 'tests/rails_tag_verify.rb', 'tests/rails_lookup_verify.rb']


def build(image, source, output, mode, owner=None, selected=None, fused=False, mismatch=False):
    shadow, ordinary = OPTIONS[mode]
    base = container(image, True)
    env = ['--env', 'TUMBLER_DIRECT_CALLS=1', '--env', 'TUMBLER_LEXICAL_CONSTANTS=1', '--env', 'TUMBLER_FRAME_ROOTS=1',
           '--env', f'TUMBLER_DIRECT_SHADOW={int(shadow)}', '--env', f'TUMBLER_ORDINARY_CALLS={int(ordinary)}',
           '--env', f'TUMBLER_SAFE_INTERPOLATION={int(fused)}']
    if owner:
        env += ['--env', f'TUMBLER_CLASS_OWNER={owner}']
    if selected:
        env += ['--env', f'TUMBLER_CLASS_METHODS={selected}']
    if mismatch:
        env += ['--env', 'TUMBLER_LOOKUP_BUILD_ID_FOR_TEST='+'0'*40]
    run(base[:-1]+env+[image, 'ruby', 'compiler/class_methods.rb', source, output])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=('build', 'semantic-check', 'upstream-test', 'verify', 'benchmark'))
    parser.add_argument('--jit', choices=('off', 'yjit'), default='yjit')
    parser.add_argument('--concurrency', type=int, choices=(1, 4), default=1)
    parser.add_argument('--repeat', type=int, default=5)
    args = parser.parse_args()
    if args.repeat < 1 or (args.action == 'benchmark' and args.repeat % len(MODES)):
        parser.error('timing repetitions must be a positive multiple of five')
    image = subprocess.check_output(['docker', 'image', 'inspect', '--format', '{{.Id}}', IMAGE], text=True).strip()
    if args.action == 'build':
        for mode in OPTIONS:
            build(image, 'work/rails/store/app/controllers/products_controller.rb', f'build/rails-boundary/controller-{mode}', mode)
            build(image, TAG_SOURCE, f'build/rails-boundary/tag-{mode}', mode,
                  'ActionView::Helpers::TagHelper::TagBuilder', 'content_tag_string', True)
            for name, owner in [('constants', 'ConstantFixtureScope::Child'), ('roots', None), ('class', None), ('dispatch', None)]:
                source = 'tests/class_fixture.rb' if name == 'class' else f'tests/class_{name}_fixture.rb'
                build(image, source, f'build/boundary-tests/{name}-{mode}', mode, owner)
        build(image, TAG_SOURCE, 'build/rails-boundary/tag-mismatch', 'combined',
              'ActionView::Helpers::TagHelper::TagBuilder', 'content_tag_string', True, True)
        return
    source_hashes = {name: digest(ROOT/name) for name in SOURCES}
    report = {'schema_version': 1, 'date': '2026-10-04', 'image': image}
    if args.action == 'semantic-check':
        parsed = {}
        for mode in OPTIONS:
            for name in ('constants', 'roots', 'class', 'dispatch', 'tag'):
                script = '/tumbler/tests/rails_tag_verify.rb' if name == 'tag' else f'/tumbler/tests/class_{name}_verify.rb' if name != 'class' else '/tumbler/tests/class_verify.rb'
                directory = f'/tumbler/build/rails-boundary/tag-{mode}' if name == 'tag' else f'/tumbler/build/boundary-tests/{name}-{mode}'
                command = container(image)+['ruby', script, directory]
                if name == 'tag':
                    command = container(image)+['sh', '-c', f'cp -R /tumbler/work/rails-production /tmp/store && cd /tmp/store && exec ruby {script} {directory}']
                output = run(command, True)
                parsed[f'{name}-{mode}'] = json.loads(output.stdout.strip().splitlines()[-1])
                print('semantic', name, mode, parsed[f'{name}-{mode}']['checks'], flush=True)
        output = run(container(image)+['sh', '-c', 'cp -R /tumbler/work/rails-production /tmp/store && cd /tmp/store && exec ruby /tumbler/tests/rails_lookup_verify.rb /tumbler/build/rails-boundary/tag-mismatch'], True)
        parsed['lookup-mismatch'] = json.loads(output.stdout.strip().splitlines()[-1])
        report['results'] = parsed
        print('Focused checks:', sum(r['checks'] for r in parsed.values()))
    elif args.action == 'upstream-test':
        base = container(image)
        output = run(base[:-1]+['--env', 'TUMBLER_BOUNDARY_TEST=1', '--env', 'RAILS_ENV=test', '--env', 'BUNDLE_WITHOUT=development',
            '--env', 'CI=1', '--env', 'PARALLEL_WORKERS=1', image, 'sh', '-c',
            'cp -R /tumbler/work/rails/store /tmp/store && cd /tmp/store && ruby bin/rails db:prepare && ruby -r /tumbler/experiments/rails/compiled_test_boot.rb bin/rails test'], True)
        report.update(stdout=output.stdout, stderr=output.stderr)
        report['summary'] = re.search(r'\d+ runs, \d+ assertions, \d+ failures, \d+ errors, \d+ skips', output.stdout).group()
        assert report['summary'] == '12 runs, 48 assertions, 0 failures, 0 errors, 0 skips'
    else:
        flags = ['--yjit'] if args.jit == 'yjit' else ['--disable-yjit']
        samples = []
        for repeat in range(1 if args.action == 'verify' else args.repeat):
            shift = repeat % len(MODES)
            for position, mode in enumerate(MODES[shift:]+MODES[:shift]):
                command = container(image)+['sh', '-c', 'cp -R /tumbler/work/rails-production /tmp/store && cd /tmp/store && exec ruby '+
                    ' '.join(flags+['/tumbler/experiments/rails/production.rb', args.action, mode, args.jit, str(args.concurrency)])]
                sample = json.loads(run(command, True).stdout)
                sample.update(repeat=repeat+1, order_position=position+1)
                samples.append(sample)
                print(mode, repeat+1, round(sample.get('cpu_seconds', 0)*1000, 2), flush=True)
        report['samples'] = samples
        assert len({tuple(sorted(s['content_hashes'].items())) for s in samples}) == 1
        assert all(s['checks']==14 and s['production'] and not s['test_gems_loaded'] and s['yjit']==(args.jit=='yjit') for s in samples)
    base = ROOT/'build/rails-boundary'
    report['artifacts'] = {name: {'manifest': json.loads((base/name/'manifest.json').read_text()),
        'binary_sha256': digest(base/name/'tumbler_class.so'), 'binary_bytes': (base/name/'tumbler_class.so').stat().st_size} for name in UNITS}
    if args.action == 'semantic-check':
        report['test_artifacts'] = {f'{name}-{mode}': digest(ROOT/f'build/boundary-tests/{name}-{mode}/tumbler_class.so')
            for mode in OPTIONS for name in ('constants', 'roots', 'class', 'dispatch')}
    report.update(app=json.loads((ROOT/'experiments/rails/app.json').read_text()), lock_sha256=digest(ROOT/'experiments/rails/Gemfile.lock'))
    # Reject an edited runner/runtime instead of silently mixing timing evidence.
    assert all(value == digest(ROOT/name) for name, value in source_hashes.items()), 'sources changed during run'
    report['source_sha256'] = source_hashes
    report['host'] = {'kernel': platform.release(), 'architecture': platform.machine(), 'cpu_pinned': False,
        'cpu': next(line.split(':', 1)[1].strip() for line in Path('/proc/cpuinfo').read_text().splitlines() if line.startswith('model name'))}
    report['measurement'] = {'offered_rps': 250, 'requests': 500, 'warmup_requests': 200, 'products': 100}
    suffix = f'-{args.jit}-c{args.concurrency}' if args.action in ('verify', 'benchmark') else ''
    path = ROOT/f'benchmarks/results/rails-boundary-{args.action}{suffix}.json'
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(report, indent=2)+'\n')
    print(path)


if __name__ == '__main__':
    main()
