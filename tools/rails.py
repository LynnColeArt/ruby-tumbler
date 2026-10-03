#!/usr/bin/env python3
"""Fetch a pinned external Rails app and probe it under isolated local CRuby."""
import argparse
import hashlib
import json
import os
import platform
import re
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / 'work/rails/store'
CONFIG = json.loads((ROOT / 'experiments/rails/app.json').read_text())


def run(*args, **kwargs):
    try:
        return subprocess.run(args, cwd=ROOT, check=True, **kwargs)
    except subprocess.CalledProcessError as error:
        if kwargs.get('capture_output'):
            print(error.stdout, file=sys.stderr)
            print(error.stderr, file=sys.stderr)
        raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=('fetch', 'image', 'upstream-test', 'verify', 'benchmark', 'matrix', 'coverage', 'profile'))
    parser.add_argument('--jit', choices=('off', 'yjit'), default='off')
    parser.add_argument('--runtime', choices=('app', 'compiler'), default='app',
                        help='app: declared Ruby 3.4.7; compiler: current Tumbler CRuby 4.0.7')
    parser.add_argument('--repeat', type=int, default=3)
    args = parser.parse_args()
    image_tag = f'tumbler-rails-{args.runtime}:local'
    if args.repeat < 1:
        parser.error('--repeat must be positive')
    if args.action == 'matrix':
        modes = [('app', 'off'), ('app', 'yjit'), ('compiler', 'off'), ('compiler', 'yjit')]
        groups = {}
        for repeat in range(args.repeat):
            shift = repeat % len(modes)
            for position, (runtime, jit) in enumerate(modes[shift:] + modes[:shift]):
                run(sys.executable, str(Path(__file__).resolve()), 'benchmark', '--runtime', runtime,
                    '--jit', jit, '--repeat', '1')
                path = ROOT / f'benchmarks/results/rails-benchmark-{runtime}-{jit}.json'
                report = json.loads(path.read_text())
                sample = report['samples'][0]
                sample.update(repeat=repeat + 1, order_position=position + 1)
                group = groups.setdefault((runtime, jit), dict(report, samples=[]))
                group['samples'].append(sample)
        for (runtime, jit), report in groups.items():
            path = ROOT / f'benchmarks/results/rails-benchmark-{runtime}-{jit}.json'
            path.write_text(json.dumps(report, indent=2) + '\n')
        return
    if args.action == 'fetch':
        APP.mkdir(parents=True, exist_ok=True)
        if not (APP / '.git').exists():
            run('git', 'init', str(APP))
            run('git', '-C', str(APP), 'remote', 'add', 'origin', CONFIG['repository'] + '.git')
        run('git', '-C', str(APP), 'fetch', '--depth', '1', 'origin', CONFIG['commit'])
        run('git', '-C', str(APP), 'checkout', '--detach', CONFIG['commit'])
        return
    if args.action == 'image':
        base_name = 'ruby:3.4.7-alpine' if args.runtime == 'app' else 'tumbler-native-dev:local'
        base = subprocess.check_output(['docker', 'image', 'inspect', '--format', '{{.Id}}', base_name], text=True).strip()
        base_tag = 'tumbler-rails-base:' + base.removeprefix('sha256:')
        run('docker', 'image', 'tag', base, base_tag)
        run('docker', 'build', '--build-arg', f'BASE={base_tag}', '-f', 'experiments/rails/Dockerfile', '-t', image_tag, '.')
        return
    commit = subprocess.check_output(['git', '-C', str(APP), 'rev-parse', 'HEAD'], text=True).strip()
    if commit != CONFIG['commit']:
        parser.error('App commit mismatch; run fetch first')
    if subprocess.check_output(['git', '-C', str(APP), 'status', '--porcelain'], text=True).strip():
        parser.error('External app has local changes; record/apply fixes explicitly before benchmarking')
    for filename in ('Gemfile', 'Gemfile.lock'):
        if (APP / filename).read_bytes() != (ROOT / 'experiments/rails' / filename).read_bytes():
            parser.error(f'{filename} differs from pinned dependency snapshot')
    image = subprocess.check_output(['docker', 'image', 'inspect', '--format', '{{.Id}}', image_tag], text=True).strip()
    result_dir = ROOT / 'benchmarks/results'
    result_dir.mkdir(parents=True, exist_ok=True)
    flags = [] if args.jit == 'off' else ['--yjit']
    container = ['docker', 'run', '--rm', '--network', 'none', '--read-only',
                 '--tmpfs', '/tmp:rw,nosuid,size=256m', '--memory', '1g', '--pids-limit', '128',
                 '--user', f'{os.getuid()}:{os.getgid()}', '--env', 'RAILS_ENV=test',
                 '--env', 'CI=1', '--env', 'PARALLEL_WORKERS=1', '--env', 'SECRET_KEY_BASE=tumbler-local-fixture-only',
                 '--env', 'DISABLE_BOOTSNAP=1', '--env', f'TUMBLER_BUILD_IMAGE={image}',
                 '--mount', f'type=bind,source={APP},target=/source,readonly',
                 '--mount', f'type=bind,source={ROOT},target=/tumbler,readonly', image]
    if args.action == 'upstream-test':
        result = subprocess.run([*container, 'sh', '-c', 'cp -R /source /tmp/store && cd /tmp/store && bundle exec ruby bin/rails db:prepare && bundle exec ruby bin/rails test'],
                                capture_output=True, text=True)
        summary = re.search(r'\d+ runs, \d+ assertions, \d+ failures, \d+ errors, \d+ skips', result.stdout)
        report = {'app': CONFIG, 'image': image, 'exit_code': result.returncode,
                  'summary': summary.group() if summary else None,
                  'stdout': result.stdout, 'stderr': result.stderr}
        (result_dir / f'rails-upstream-{args.runtime}.json').write_text(json.dumps(report, indent=2) + '\n')
        print(result.stdout)
        print(result.stderr, file=sys.stderr)
        if result.returncode:
            raise SystemExit(result.returncode)
        return
    samples = []
    for repeat in range(args.repeat if args.action == 'benchmark' else 1):
        command = 'cp -R /source /tmp/store && cd /tmp/store && exec ruby '
        script = 'coverage.rb' if args.action == 'coverage' else 'probe.rb'
        command += ' '.join([*flags, f'/tumbler/experiments/rails/{script}', args.action])
        result = run(*container, 'sh', '-c', command, capture_output=True, text=True)
        sample = json.loads(result.stdout)
        sample['repeat'] = repeat + 1
        samples.append(sample)
    report = {'schema_version': 1, 'app': CONFIG, 'image': image,
              'lock_sha256': hashlib.sha256((APP / 'Gemfile.lock').read_bytes()).hexdigest(),
              'probe_sha256': hashlib.sha256((ROOT / 'experiments/rails' / script).read_bytes()).hexdigest(),
              'host': {'kernel': platform.release(), 'architecture': platform.machine(),
                       'cpu': next((line.split(':', 1)[1].strip() for line in Path('/proc/cpuinfo').read_text().splitlines() if line.startswith('model name')), None),
                       'cpu_pinned': False}, 'samples': samples}
    path = result_dir / f'rails-{args.action}-{args.runtime}-{args.jit}.json'
    path.write_text(json.dumps(report, indent=2) + '\n')
    print(path)
    if args.action != 'benchmark':
        print(json.dumps(samples, indent=2))


if __name__ == '__main__':
    main()
