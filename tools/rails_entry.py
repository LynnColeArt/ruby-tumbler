#!/usr/bin/env python3
"""Isolate lexical Proc calls and frame-root entry costs in production Rails."""
import argparse
import json
import platform
import re
import subprocess
from pathlib import Path
from rails_milestone import ROOT, IMAGE, TAG_SOURCE, container, run
from rails_dispatch import digest

MODES = ['ruby', 'bridge', 'lexical', 'rooted']
OPTIONS = {'bridge': (False, False), 'lexical': (True, False), 'rooted': (True, True)}
UNITS = [f'{kind}-{mode}' for mode in OPTIONS for kind in ('controller', 'tag')]


def build(image, source, output, mode, owner=None, selected=None, fused=False, mismatch=False):
    lexical, roots = OPTIONS[mode]
    base = container(image, True)
    env = ['--env', 'TUMBLER_DIRECT_CALLS=1', '--env', f'TUMBLER_LEXICAL_CONSTANTS={int(lexical)}',
           '--env', f'TUMBLER_FRAME_ROOTS={int(roots)}', '--env', f'TUMBLER_SAFE_INTERPOLATION={int(fused)}']
    if owner:
        env += ['--env', f'TUMBLER_CLASS_OWNER={owner}']
    if selected:
        env += ['--env', f'TUMBLER_CLASS_METHODS={selected}']
    if mismatch:
        env += ['--env', 'TUMBLER_LOOKUP_BUILD_ID_FOR_TEST='+'0'*40]
    run(base[:-1]+env+[image, 'ruby', 'compiler/class_methods.rb', source, output])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=('build', 'semantic-check', 'upstream-test', 'isolate', 'verify', 'benchmark'))
    parser.add_argument('--jit', choices=('off', 'yjit'), default='yjit')
    parser.add_argument('--concurrency', type=int, choices=(1, 4), default=1)
    parser.add_argument('--repeat', type=int, default=4)
    args = parser.parse_args()
    if args.repeat < 1 or (args.action in ('benchmark', 'isolate') and args.repeat % 4):
        parser.error('timing repetitions must be a positive multiple of four')
    image = subprocess.check_output(['docker', 'image', 'inspect', '--format', '{{.Id}}', IMAGE], text=True).strip()
    results = ROOT/'benchmarks/results'
    results.mkdir(parents=True, exist_ok=True)
    if args.action == 'build':
        for mode in OPTIONS:
            build(image, 'work/rails/store/app/controllers/products_controller.rb', f'build/rails-entry/controller-{mode}', mode)
            build(image, TAG_SOURCE, f'build/rails-entry/tag-{mode}', mode,
                  'ActionView::Helpers::TagHelper::TagBuilder', 'content_tag_string', True)
            for name, owner in [('constants', 'ConstantFixtureScope::Child'), ('roots', None), ('class', None), ('dispatch', None)]:
                source = 'tests/class_fixture.rb' if name == 'class' else f'tests/class_{name}_fixture.rb'
                build(image, source, f'build/entry-tests/{name}-{mode}', mode, owner)
        build(image, TAG_SOURCE, 'build/rails-entry/tag-mismatch', 'rooted',
              'ActionView::Helpers::TagHelper::TagBuilder', 'content_tag_string', True, True)
        return
    report = {'schema_version': 1, 'image': image}
    if args.action == 'semantic-check':
        parsed = {}
        for mode in OPTIONS:
            for name in ('constants', 'roots', 'class', 'dispatch', 'tag'):
                script = f'/tumbler/tests/rails_tag_verify.rb' if name == 'tag' else f'/tumbler/tests/class_{name}_verify.rb' if name != 'class' else '/tumbler/tests/class_verify.rb'
                directory = f'/tumbler/build/rails-entry/tag-{mode}' if name == 'tag' else f'/tumbler/build/entry-tests/{name}-{mode}'
                command = container(image)+['ruby', script, directory]
                if name == 'tag':
                    command = container(image)+['sh', '-c', f'cp -R /tumbler/work/rails-production /tmp/store && cd /tmp/store && exec ruby {script} {directory}']
                output = run(command, True)
                parsed[f'{name}-{mode}'] = json.loads(output.stdout.strip().splitlines()[-1])
        output = run(container(image)+['sh', '-c', 'cp -R /tumbler/work/rails-production /tmp/store && cd /tmp/store && exec ruby /tumbler/tests/rails_lookup_verify.rb /tumbler/build/rails-entry/tag-mismatch'], True)
        parsed['lookup-mismatch'] = json.loads(output.stdout.strip().splitlines()[-1])
        report['results'] = parsed
        print('Focused checks:', sum(r['checks'] for r in parsed.values()))
    elif args.action == 'upstream-test':
        base = container(image)
        output = run(base[:-1]+['--env', 'TUMBLER_ENTRY_TEST=1', '--env', 'RAILS_ENV=test', '--env', 'BUNDLE_WITHOUT=development',
            '--env', 'CI=1', '--env', 'PARALLEL_WORKERS=1', image, 'sh', '-c',
            'cp -R /tumbler/work/rails/store /tmp/store && cd /tmp/store && ruby bin/rails db:prepare && ruby -r /tumbler/experiments/rails/compiled_test_boot.rb bin/rails test'], True)
        report.update(stdout=output.stdout, stderr=output.stderr)
        report['summary'] = re.search(r'\d+ runs, \d+ assertions, \d+ failures, \d+ errors, \d+ skips', output.stdout).group()
        assert report['summary'] == '12 runs, 48 assertions, 0 failures, 0 errors, 0 skips'
    else:
        flags = ['--yjit'] if args.jit == 'yjit' else ['--disable-yjit']
        samples = []
        for repeat in range(1 if args.action == 'verify' else args.repeat):
            shift = repeat % 4
            for position, mode in enumerate(MODES[shift:]+MODES[:shift]):
                if args.action == 'isolate':
                    command = container(image)+['ruby', *flags, '/tumbler/experiments/class_constants.rb', mode,
                                                f'/tumbler/build/entry-tests/constants-{mode}']
                else:
                    command = container(image)+['sh', '-c', 'cp -R /tumbler/work/rails-production /tmp/store && cd /tmp/store && exec ruby '+
                        ' '.join(flags+['/tumbler/experiments/rails/production.rb', args.action, mode, args.jit, str(args.concurrency)])]
                sample = json.loads(run(command, True).stdout)
                sample.update(repeat=repeat+1, order_position=position+1)
                samples.append(sample)
                print(mode, repeat+1, sample.get('cpu_seconds', 'isolated'), flush=True)
        report['samples'] = samples
        if args.action != 'isolate':
            assert len({tuple(sorted(s['content_hashes'].items())) for s in samples}) == 1
            assert all(s['checks']==14 and s['production'] and not s['test_gems_loaded'] and s['yjit']==(args.jit=='yjit') for s in samples)
    names = [f'constants-{mode}' for mode in OPTIONS] if args.action == 'isolate' else UNITS
    base = ROOT/'build/entry-tests' if args.action == 'isolate' else ROOT/'build/rails-entry'
    report['artifacts'] = {name: {'manifest': json.loads((base/name/'manifest.json').read_text()),
        'binary_sha256': digest(base/name/'tumbler_class.so'), 'binary_bytes': (base/name/'tumbler_class.so').stat().st_size} for name in names}
    report.update(app=json.loads((ROOT/'experiments/rails/app.json').read_text()), lock_sha256=digest(ROOT/'experiments/rails/Gemfile.lock'))
    report['source_sha256'] = {name: digest(ROOT/name) for name in ['compiler/class_methods.rb', 'compiler/class_loader.rb', 'runtime/class_methods.c',
        'experiments/rails/production.rb', 'experiments/rails/compiled_test_boot.rb', 'experiments/class_constants.rb', 'tools/rails_entry.py']}
    report['host'] = {'kernel': platform.release(), 'architecture': platform.machine(), 'cpu_pinned': False,
        'cpu': next(line.split(':', 1)[1].strip() for line in Path('/proc/cpuinfo').read_text().splitlines() if line.startswith('model name'))}
    report['measurement'] = {'offered_rps': 250, 'requests': 500, 'warmup_requests': 200, 'products': 100} if args.action != 'isolate' else {
        'calls_per_method': 100000, 'warmup_calls': 2000, 'census_calls': 5000, 'driver': 'same captured UnboundMethod#bind_call'}
    suffix = f'-{args.jit}-c{args.concurrency}' if args.action in ('isolate', 'verify', 'benchmark') else ''
    path = results/f'rails-entry-{args.action}{suffix}.json'
    path.write_text(json.dumps(report, indent=2)+'\n')
    print(path)


if __name__ == '__main__':
    main()
