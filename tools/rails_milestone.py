#!/usr/bin/env python3
"""Build class units and run a prepared production Rails app on local Puma."""
import argparse
import hashlib
import json
import os
import platform
import re
from pathlib import Path
import shutil
import subprocess

ROOT = Path(__file__).resolve().parents[1]
IMAGE = 'tumbler-rails-compiler:local'
TAG_SOURCE = '/usr/local/bundle/gems/actionview-8.1.2/lib/action_view/helpers/tag_helper.rb'


def container(image, writable=False):
    return ['docker', 'run', '--rm', '--network', 'none', '--read-only', '--tmpfs', '/tmp:rw,size=256m',
            '--memory', '1g', '--pids-limit', '128', '--user', f'{os.getuid()}:{os.getgid()}',
            '--env', 'RAILS_ENV=production', '--env', 'BUNDLE_WITHOUT=development:test',
            '--env', 'DISABLE_BOOTSNAP=1', '--env', 'RAILS_LOG_LEVEL=warn',
            '--env', 'SECRET_KEY_BASE=tumbler-local-fixture-only',
            '--mount', f'type=bind,source={ROOT},target=/tumbler' + ('' if writable else ',readonly'), image]


def run(command, capture=False):
    result = subprocess.run(command, cwd=ROOT, capture_output=capture, text=True)
    if result.returncode:
        if capture:
            print(result.stdout)
            print(result.stderr)
        result.check_returncode()
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=('build', 'prepare', 'verify', 'benchmark', 'semantic-check', 'upstream-test'))
    parser.add_argument('--jit', choices=('off', 'yjit'), default='yjit')
    parser.add_argument('--concurrency', type=int, choices=(1, 4), default=1)
    parser.add_argument('--repeat', type=int, default=4)
    args = parser.parse_args()
    if args.repeat < 1:
        parser.error('--repeat must be positive')
    image = subprocess.check_output(['docker', 'image', 'inspect', '--format', '{{.Id}}', IMAGE], text=True).strip()
    if args.action == 'build':
        commands = [('controller', 'work/rails/store/app/controllers/products_controller.rb', []),
                    ('tag-generic', TAG_SOURCE, ['--env', 'TUMBLER_CLASS_OWNER=ActionView::Helpers::TagHelper::TagBuilder', '--env', 'TUMBLER_CLASS_METHODS=content_tag_string']),
                    ('tag-fused', TAG_SOURCE, ['--env', 'TUMBLER_CLASS_OWNER=ActionView::Helpers::TagHelper::TagBuilder', '--env', 'TUMBLER_CLASS_METHODS=content_tag_string', '--env', 'TUMBLER_SAFE_INTERPOLATION=1'])]
        for name, source, env in commands:
            base = container(image, True)
            run(base[:-1] + env + [base[-1], 'ruby', 'compiler/class_methods.rb', source, f'build/rails-class/{name}'])
        return
    if args.action == 'prepare':
        source = ROOT / 'work/rails/store'
        config = json.loads((ROOT/'experiments/rails/app.json').read_text())
        actual = subprocess.check_output(['git', '-C', str(source), 'rev-parse', 'HEAD'], text=True).strip()
        assert actual == config['commit']
        assert not subprocess.check_output(['git', '-C', str(source), 'status', '--porcelain'], text=True).strip()
        target = ROOT / 'work/rails-production'
        if target.exists():
            shutil.rmtree(target)
        shutil.copytree(source, target, ignore=shutil.ignore_patterns('.git'))
        run(container(image, True) + ['sh', '-c', 'cd /tumbler/work/rails-production && ruby bin/rails db:prepare assets:precompile && ruby /tumbler/experiments/rails/seed_production.rb'])
        return
    if args.action == 'semantic-check':
        run(container(image, True) + ['ruby', 'compiler/class_methods.rb', 'tests/class_fixture.rb', 'build/class-tests'])
        base = container(image, True)
        run(base[:-1] + ['--env', 'TUMBLER_CLASS_OWNER=ActionView::Helpers::TagHelper::TagBuilder',
            '--env', 'TUMBLER_CLASS_METHODS=content_tag_string', '--env', 'TUMBLER_SAFE_INTERPOLATION=1',
            '--env', 'TUMBLER_LOOKUP_BUILD_ID_FOR_TEST=' + '0'*40, image, 'ruby',
            'compiler/class_methods.rb', TAG_SOURCE, 'build/rails-class/tag-mismatch'])
        reports = {}
        reports['class'] = run(container(image) + ['ruby', 'tests/class_verify.rb'], True).stdout
        base = container(image)
        reports['tag'] = run(base + ['sh', '-c', 'cp -R /tumbler/work/rails-production /tmp/store && cd /tmp/store && exec ruby /tumbler/tests/rails_tag_verify.rb'], True).stdout
        reports['lookup_mismatch'] = run(base + ['sh', '-c', 'cp -R /tumbler/work/rails-production /tmp/store && cd /tmp/store && exec ruby /tumbler/tests/rails_lookup_verify.rb'], True).stdout
        parsed = {name: json.loads(output.strip().splitlines()[-1]) for name, output in reports.items()}
        path = ROOT/'benchmarks/results/rails-class-semantics.json'
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps({'image': image, 'results': parsed}, indent=2)+'\n')
        print(json.dumps(parsed, indent=2))
        return
    if args.action == 'upstream-test':
        base = container(image)
        result = run(base[:-1] + ['--env', 'RAILS_ENV=test', '--env', 'BUNDLE_WITHOUT=development',
            '--env', 'CI=1', '--env', 'PARALLEL_WORKERS=1', image, 'sh', '-c',
            'cp -R /tumbler/work/rails/store /tmp/store && cd /tmp/store && ruby bin/rails db:prepare && ruby -r /tumbler/experiments/rails/compiled_test_boot.rb bin/rails test'], True)
        summary = re.search(r'\d+ runs, \d+ assertions, \d+ failures, \d+ errors, \d+ skips', result.stdout)
        assert summary, 'missing upstream test result'
        path = ROOT/'benchmarks/results/rails-class-upstream.json'
        path.write_text(json.dumps({'image': image, 'summary': summary.group(),
                                   'stdout': result.stdout, 'stderr': result.stderr}, indent=2)+'\n')
        print(summary.group())
        return
    modes = ['ruby', 'controller', 'generic', 'fused']
    samples = []
    repeats = args.repeat if args.action == 'benchmark' else 1
    for repeat in range(repeats):
        shift = repeat % len(modes)
        for position, mode in enumerate(modes[shift:] + modes[:shift]):
            base = container(image)
            flags = ['--yjit'] if args.jit == 'yjit' else ['--disable-yjit']
            command = base + ['sh', '-c', 'cp -R /tumbler/work/rails-production /tmp/store && cd /tmp/store && exec ruby ' +
                             ' '.join(flags + ['/tumbler/experiments/rails/production.rb', args.action, mode, args.jit, str(args.concurrency)])]
            result = run(command, True)
            sample = json.loads(result.stdout)
            sample.update(repeat=repeat+1, order_position=position+1)
            samples.append(sample)
            print(mode, repeat+1, sample.get('cpu_seconds'), flush=True)
    hashes = {tuple(sorted(s['content_hashes'].items())) for s in samples}
    assert len(hashes) == 1, 'different page content between modes'
    assert all(s['production'] and s['checks'] == 14 and not s['test_gems_loaded'] and
               s['yjit'] == (args.jit == 'yjit') for s in samples)
    artifacts = {}
    for name in ('controller', 'tag-generic', 'tag-fused'):
        directory = ROOT/'build/rails-class'/name
        artifacts[name] = {'manifest': json.loads((directory/'manifest.json').read_text()),
                           'binary_sha256': hashlib.sha256((directory/'tumbler_class.so').read_bytes()).hexdigest(),
                           'binary_bytes': (directory/'tumbler_class.so').stat().st_size}
    report = {'schema_version': 1, 'image': image, 'samples': samples,
              'app': json.loads((ROOT/'experiments/rails/app.json').read_text()),
              'lock_sha256': hashlib.sha256((ROOT/'experiments/rails/Gemfile.lock').read_bytes()).hexdigest(),
              'probe_sha256': hashlib.sha256((ROOT/'experiments/rails/production.rb').read_bytes()).hexdigest(),
              'loader_sha256': hashlib.sha256((ROOT/'compiler/class_loader.rb').read_bytes()).hexdigest(),
              'warmup_requests': 200, 'products': 100, 'artifacts': artifacts,
              'host': {'kernel': platform.release(), 'architecture': platform.machine(),
                       'cpu': next((line.split(':', 1)[1].strip() for line in Path('/proc/cpuinfo').read_text().splitlines() if line.startswith('model name')), None),
                       'cpu_pinned': False}}
    path = ROOT/f'benchmarks/results/rails-production-{args.action}-{args.jit}-c{args.concurrency}.json'
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(report, indent=2)+'\n')
    print(path)


if __name__ == '__main__':
    main()
