#!/usr/bin/env python3
"""Reproduce the frozen, compiler-blind external Ruby/Rails source corpus."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import time
import uuid

ROOT = Path(__file__).resolve().parents[1]
CONFIG = ROOT / 'experiments/source-corpus'
WORK = ROOT / 'work/source-corpus'
RESULTS = ROOT / 'benchmarks/results'


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def execute(argv, timeout=180, **kwargs):
    start = time.monotonic()
    name = None
    if argv[:2] == ['docker', 'run']:
        name = 'tumbler-corpus-' + uuid.uuid4().hex
        argv = argv[:2] + ['--name', name] + argv[2:]
    try:
        p = subprocess.run(argv, capture_output=True, text=True, timeout=timeout, **kwargs)
        return {'argv': argv, 'exit_code': p.returncode, 'timeout': False,
                'elapsed_seconds': time.monotonic() - start, 'stdout': p.stdout, 'stderr': p.stderr}
    except subprocess.TimeoutExpired as e:
        return {'argv': argv, 'exit_code': None, 'timeout': True,
                'elapsed_seconds': time.monotonic() - start,
                'stdout': (e.stdout or b'').decode(errors='replace') if isinstance(e.stdout, bytes) else e.stdout or '',
                'stderr': (e.stderr or b'').decode(errors='replace') if isinstance(e.stderr, bytes) else e.stderr or ''}
    finally:
        if name:
            subprocess.run(['docker', 'rm', '-f', name], capture_output=True, timeout=20)


def repository(project):
    return WORK / 'repos' / project['id']


def validate(project):
    path = repository(project)
    commit = subprocess.check_output(['git', '-C', str(path), 'rev-parse', 'HEAD'], text=True).strip()
    if commit != project['commit']:
        raise RuntimeError(f"Wrong commit: {project['id']}")
    dirty = subprocess.check_output(['git', '-C', str(path), 'status', '--porcelain', '--untracked-files=all'], text=True)
    if dirty.strip():
        raise RuntimeError(f"Dirty source: {project['id']}: {dirty}")
    for name, expected in project['tracked_files_sha256'].items():
        file = path / name
        if file.is_symlink() or not file.is_file() or sha(file) != expected:
            raise RuntimeError(f"Source mismatch: {project['id']}/{name}")
    return path


def fetch(project):
    path = repository(project)
    if not path.exists():
        path.mkdir(parents=True)
        subprocess.run(['git', 'init', '-q', str(path)], check=True)
        subprocess.run(['git', '-C', str(path), 'remote', 'add', 'origin', project['repository'] + '.git'], check=True)
        subprocess.run(['git', '-c', 'credential.helper=', '-C', str(path), 'fetch', '--depth', '1', 'origin', project['commit']], check=True)
        subprocess.run(['git', '-C', str(path), 'checkout', '-q', '--detach', project['commit']], check=True)
    # Pinned gitlinks are part of the baseline; no floating submodule branch.
    if project.get('submodules'):
        subprocess.run(['git', '-c', 'credential.helper=', '-C', str(path), 'submodule', 'update', '--init', '--depth', '1'], check=True)
    validate(project)
    return {'commit': project['commit'], 'validated': True}


def tag(project, repaired=False):
    return 'tumbler-corpus:' + project['id'].lower() + '-' + project['commit'][:12] + ('-repaired' if repaired else '')


def build(project, image, repaired=False):
    source = validate(project)
    context = WORK / 'contexts' / (project['id'] + ('-repaired' if repaired else ''))
    context.mkdir(parents=True, exist_ok=True)
    if (context / 'source').exists():
        shutil.rmtree(context / 'source')
    shutil.copytree(source, context / 'source', symlinks=True)
    patch = CONFIG / 'repairs' / (project['id'] + '.patch')
    if repaired and patch.exists():
        subprocess.run(['git', '-C', str(context / 'source'), 'apply', '--check', str(patch)], check=True)
        subprocess.run(['git', '-C', str(context / 'source'), 'apply', str(patch)], check=True)
    lock = CONFIG / 'locks' / (project['id'] + ('-repaired' if repaired else '') + '.lock')
    if lock.exists():
        shutil.copyfile(lock, context / 'source/Gemfile.lock')
    base_tag = 'tumbler-corpus-base:' + image.removeprefix('sha256:')
    subprocess.run(['docker', 'image', 'tag', image, base_tag], check=True)
    frozen = 'true' if (context / 'source/Gemfile.lock').exists() else 'false'
    dockerfile = (f'FROM {base_tag}\nUSER root\nENV RUBYOPT=-W0 BUNDLE_FROZEN={frozen} BUNDLE_WITHOUT=""\n'
                  + ('RUN apk add --no-cache git\n' if project['id'] == 'ashkan18--graphlient' else '')
                  + ('RUN apk add --no-cache bash nodejs npm\n' if project['id'] == 'yorzi--rubyllm-workbench' else '') +
                  'COPY source /opt/corpus-source\nWORKDIR /opt/corpus-source\n'
                  'RUN bundle install --jobs 2 --retry 1\n')
    if project['id'] == 'yorzi--rubyllm-workbench':
        dockerfile += 'RUN npm ci --no-audit --no-fund\n'
    (context / 'Dockerfile').write_text(dockerfile)
    result = execute(['docker', 'build', '--network', 'default', '-t', tag(project, repaired), str(context)], timeout=300)
    result['dockerfile'] = dockerfile
    result['patch_sha256'] = sha(patch) if repaired and patch.exists() else None
    result['input_lock_sha256'] = sha(context / 'source/Gemfile.lock') if frozen == 'true' else None
    result['prepared_files_sha256'] = {name: sha(context / 'source' / name)
                                      for name in project['tracked_files_sha256']}
    if result['exit_code'] == 0:
        result['image'] = subprocess.check_output(['docker', 'image', 'inspect', '--format', '{{.Id}}', tag(project, repaired)], text=True).strip()
        result['dependencies'] = execute(['docker', 'run', '--rm', '--network', 'none', '--read-only', result['image'], 'bundle', 'list'])
        lock = execute(['docker', 'run', '--rm', '--network', 'none', '--read-only', result['image'], 'cat', 'Gemfile.lock'])
        result['resolved_lockfile'] = lock['stdout']
        result['resolved_lockfile_sha256'] = hashlib.sha256(lock['stdout'].encode()).hexdigest()
        versions = execute(['docker', 'run', '--rm', '--network', 'none', '--read-only', result['image'],
                            'ruby', '-rjson', '-ropen3', '-e',
                            'puts JSON.generate(ruby: RUBY_DESCRIPTION, packages: Open3.capture2("apk", "info", "-v")[0].lines.map(&:strip))'])
        result['system_versions'] = json.loads(versions['stdout'])
    return result


def container(image, cpu):
    return ['docker', 'run', '--rm', '--network', 'none', '--read-only',
            '--tmpfs', '/tmp:rw,nosuid,exec,size=512m', '--memory', '1g', '--pids-limit', '128',
            '--cpuset-cpus', str(cpu), '--user', f'{os.getuid()}:{os.getgid()}',
            '--env', 'RUBYOPT=-W0', '--env', 'HOME=/tmp', '--env', 'CI=1',
            '--env', 'RAILS_ENV=test', '--env', 'PARALLEL_WORKERS=1',
            '--env', 'DISABLE_BOOTSNAP=1', '--env', 'AWS_EC2_METADATA_DISABLED=true',
            '--env', 'SECRET_KEY_BASE=tumbler-corpus-disposable-test-only', image]


def validate_dependencies(project, built, repaired=False):
    patch = CONFIG / 'repairs' / (project['id'] + '.patch')
    expected_patch = sha(patch) if repaired and patch.exists() else None
    assert built.get('patch_sha256') == expected_patch, 'repair changed; rebuild first'
    lock = CONFIG / 'locks' / (project['id'] + ('-repaired' if repaired else '') + '.lock')
    expected_lock = sha(lock) if lock.exists() else project['tracked_files_sha256'].get('Gemfile.lock')
    assert expected_lock, 'freeze the resolved dependency lock before execution'
    assert built['resolved_lockfile_sha256'] == expected_lock, 'dependency lock changed; rebuild first'
    return expected_patch


def baseline(project, image, cpu, profile=False, repaired=False):
    validate(project)
    # Original commands travel as JSON argument vectors to an isolated runner.
    prefix = container(image, cpu)
    prefix[-1:-1] = ['--mount', f'type=bind,source={ROOT},target=/tumbler,readonly']
    config = {key: project[key] for key in ('prepare_argv', 'test_argv')}
    if project['kind'] == 'rails':
        config['test_argv'] = config['test_argv'] + ['--seed', '90217']
    if profile and project['id'] == 'yorzi--rubyllm-workbench':
        config['test_argv'] = ['bundle', 'exec', 'ruby', 'bin/rails', 'test', 'test/models', '--seed', '90217']
    if repaired and project['id'] == 'piotrmurach--tty-logger':
        config['test_argv'] = ['bundle', 'exec', 'rspec', 'spec/unit', '--seed', '90217']
    config['profile'] = profile
    result = execute(prefix + ['ruby', '/tumbler/experiments/source-corpus/run.rb', json.dumps(config)], timeout=180)
    if not result['timeout']:
        try:
            payload = json.loads(result['stdout'])
        except json.JSONDecodeError:
            result['runner_failure'] = True
        else:
            result['stages'] = payload['stages']
            result['stdout'] = ''.join(stage['stdout'] for stage in payload['stages'])
            result['stderr'] += ''.join(stage['stderr'] for stage in payload['stages'])
            if payload['profile']:
                result['profile'] = payload['profile']
    summary = re.findall(r'\d+ (?:runs|examples),[^\n]*', result['stdout'])
    result['summaries'] = summary
    nonempty = summary and int(summary[-1].split()[0]) > 0
    result['status'] = 'timeout' if result['timeout'] else 'passed' if result['exit_code'] == 0 and nonempty else 'baseline_failed'
    if profile and result['status'] == 'passed' and 'profile' not in result:
        result['status'] = 'profile_capture_failed'
    result['repaired'] = repaired
    result['test_scope'] = 'functional spec/unit subset; original full-suite failures retained separately' if repaired and project['id'] == 'piotrmurach--tty-logger' else 'upstream suite'
    if profile and project['id'] == 'yorzi--rubyllm-workbench':
        result['test_scope'] = 'test/models diagnostic subset; complete suite is verified separately without tracing'
    result['scope'] = 'Original upstream tests; no Tumbler code installed. A zero-test exit is not a passing baseline.'
    validate(project)
    return result


def audit(project, image, cpu):
    source = validate(project)
    prefix = container(image, cpu)
    # Insert mounts before image; compiler analyzes text without loading the app.
    prefix[-1:-1] = ['--mount', f'type=bind,source={ROOT},target=/tumbler,readonly',
                     '--mount', f'type=bind,source={source},target=/source,readonly']
    result = execute(prefix + ['ruby', '/tumbler/experiments/source-corpus/audit.rb', *project['source_roots']], timeout=180)
    if result['exit_code'] == 0:
        result['analysis'] = json.loads(result.pop('stdout'))
    return result


def native_hana(project, image, cpu):
    from semantic import command
    source = validate(project) / 'lib/hana.rb'
    directory = 'build/source-corpus-hana'
    env = {'TUMBLER_CLASS_OWNER': 'Hana::Patch', 'TUMBLER_CLASS_METHODS': 'get_path',
           'TUMBLER_LEXICAL_CONSTANTS': '1', 'TUMBLER_FRAME_ROOTS': '1',
           'TUMBLER_DIRECT_SHADOW': '1', 'TUMBLER_ORDINARY_CALLS': '1'}
    build_result = execute(command(image, ['ruby', 'compiler/class_methods.rb',
                                          str(source.relative_to(ROOT)), directory], env, writable=True, cpu=cpu))
    assert build_result['exit_code'] == 0, build_result
    runtime_image = subprocess.check_output(['docker', 'image', 'inspect', '--format', '{{.Id}}', tag(project)], text=True).strip()
    prepared = json.loads((RESULTS / 'source-corpus-build.json').read_text())['projects'][project['id']]
    assert prepared['image'] == runtime_image, 'prepared image changed; rebuild first'
    validate_dependencies(project, prepared)
    samples = {}
    for jit in ('off', 'yjit'):
        prefix = container(runtime_image, cpu)
        prefix[-1:-1] = ['--mount', f'type=bind,source={ROOT},target=/tumbler,readonly',
                         '--env', 'TUMBLER_CORPUS_UNIT=/tumbler/' + directory,
                         '--env', 'RUBY_YJIT_ENABLE=' + ('1' if jit == 'yjit' else '0')]
        config = {'prepare_argv': None, 'test_argv': project['test_argv'], 'native_hana': True}
        result = execute(prefix + ['ruby', '/tumbler/experiments/source-corpus/run.rb', json.dumps(config)])
        assert result['exit_code'] == 0, result
        result['execution'] = json.loads(result.pop('stdout'))
        output = result['execution']['stages'][-1]['stdout']
        stats = next(json.loads(line)['tumbler_native_hana'] for line in output.splitlines() if line.startswith('{"tumbler_native_hana":'))
        assert stats['root_entries'] > 0
        assert stats['active_frames'] == 0
        summaries = re.findall(r'\d+ runs,[^\n]*', output)
        assert summaries and int(summaries[-1].split()[0]) > 0, 'no upstream tests executed'
        assert stats['yjit'] == (jit == 'yjit')
        samples[jit] = result
    return {'build': build_result, 'runs': samples, 'source_sha256': sha(source),
            'artifacts': {name: sha(ROOT / directory / name) for name in ('manifest.json', 'methods.ll', 'tumbler_class.so')},
            'scope': 'One unchanged Hana::Patch#get_path installed into CRuby; original upstream suite and native-entry counters. Not a standalone library/application build or performance measurement.'}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=('check', 'fetch', 'build', 'baseline', 'profile', 'audit', 'native-hana'))
    parser.add_argument('--project', action='append', help='Exact corpus ID, repeatable')
    parser.add_argument('--cpu', type=int, default=4)
    parser.add_argument('--repaired', action='store_true', help='Apply separately recorded CRuby compatibility patches; distinct images/reports')
    args = parser.parse_args()
    if args.repaired and args.action in ('check', 'fetch', 'audit', 'native-hana'):
        parser.error('source fetching/auditing always uses pristine sources; --repaired is for build/baseline/profile')
    manifest = json.loads((CONFIG / 'manifest.json').read_text())
    projects = manifest['projects']
    if args.action == 'check':
        selection = json.loads((CONFIG / 'selection.json').read_text())
        chosen = []
        for pool in selection['pools']:
            ranked = sorted(pool['ranked'], key=lambda row: hashlib.sha256(
                (selection['seed'] + ':' + row['full_name']).encode()).digest())
            assert ranked == pool['ranked'], 'nonreproducible random ranking'
            selection_rows = pool['selection_audit']
            assert [r['repository'] for r in selection_rows] == [r['full_name'] for r in ranked[:len(selection_rows)]]
            chosen.extend(r['repository'] for r in selection_rows if r['disposition'].startswith('selected;'))
        assert chosen == [p['repository'].removeprefix('https://github.com/') for p in projects]
        for project in projects:
            validate(project)
        print(json.dumps({'projects': len(projects), 'selection_reproduced': True, 'source_fingerprints_valid': True}))
        return
    if args.project:
        selected = set(args.project)
        if selected - {p['id'] for p in projects}:
            parser.error('unknown project ID')
        projects = [p for p in projects if p['id'] in selected]
    if args.action == 'native-hana':
        projects = [p for p in projects if p['id'] == 'tenderlove--hana']
    image = manifest['base_image']
    actual = subprocess.check_output(['docker', 'image', 'inspect', '--format', '{{.Id}}', image], text=True).strip()
    assert actual == image
    RESULTS.mkdir(parents=True, exist_ok=True)
    dest = RESULTS / f'source-corpus-{args.action}{"-repaired" if args.repaired else ""}.json'
    report = {'schema_version': 1, 'date': '2026-10-12', 'base_image': image,
              'manifest_sha256': sha(CONFIG / 'manifest.json'), 'selection_sha256': sha(CONFIG / 'selection.json'),
              'harness_sha256': sha(Path(__file__)), 'cpu': args.cpu, 'projects': {}}
    report['support_sha256'] = {p.name: sha(p) for p in CONFIG.glob('*.rb')}
    if args.project and dest.exists():
        previous = json.loads(dest.read_text())
        if previous['manifest_sha256'] == report['manifest_sha256']:
            report['projects'] = previous['projects']
    for project in projects:
        if args.action == 'fetch':
            result = fetch(project)
        elif args.action == 'build':
            result = build(project, image, args.repaired)
        elif args.action == 'audit':
            result = audit(project, image, args.cpu)
        elif args.action == 'native-hana':
            result = native_hana(project, image, args.cpu)
        else:
            inspected = execute(['docker', 'image', 'inspect', '--format', '{{.Id}}', tag(project, args.repaired)])
            if inspected['exit_code'] == 0:
                build_path = RESULTS / f'source-corpus-build{"-repaired" if args.repaired else ""}.json'
                built = json.loads(build_path.read_text())['projects'][project['id']]
                assert built['image'] == inspected['stdout'].strip(), 'prepared image changed; rebuild first'
                expected_patch = validate_dependencies(project, built, args.repaired)
                result = baseline(project, built['image'], args.cpu, args.action == 'profile', args.repaired)
                result['prepared_image'] = built['image']
                result['patch_sha256'] = expected_patch
                result['resolved_lockfile_sha256'] = built['resolved_lockfile_sha256']
            else:
                result = {'status': 'dependency_preparation_failed', 'inspection': inspected}
        result['harness_sha256'] = sha(Path(__file__))
        report['projects'][project['id']] = result
        dest.write_text(json.dumps(report, indent=2) + '\n')
        print(project['id'], result.get('status', result.get('exit_code', 'ok')), result.get('summaries', ''), flush=True)
    print(dest)


if __name__ == '__main__':
    main()
