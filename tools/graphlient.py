#!/usr/bin/env python3
"""Drive chilled-literal compatibility and an unchanged Graphlient query experiment."""
import argparse
import json
import platform
import re
import statistics
from pathlib import Path
from source_corpus import CONFIG, ROOT, RESULTS, container, execute, sha, validate, validate_dependencies, tag
from semantic import command

BASE = 'build/graphlient'
FIXTURE = 'tests/chilled_fixture.rb'
MODES = {'generic': {}, 'repeat': {'TUMBLER_LITERAL_REPEAT': '1'},
         'mismatch': {'TUMBLER_LITERAL_REPEAT': '1', 'TUMBLER_LOOKUP_BUILD_ID_FOR_TEST': '00' * 20}}


def checked(argv, timeout=180):
    result = execute(argv, timeout)
    if result['exit_code'] != 0:
        raise RuntimeError(json.dumps(result, indent=2))
    return result


def run():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=('build', 'verify', 'benchmark'))
    parser.add_argument('--samples', type=int, default=5)
    parser.add_argument('--jit', choices=('off', 'yjit'))
    parser.add_argument('--workload', choices=('small', 'nested'))
    parser.add_argument('--scale', type=int, default=1)
    parser.add_argument('--warmup', type=int, default=2_000)
    parser.add_argument('--report-suffix', default='')
    args = parser.parse_args()
    if min(args.samples, args.scale, args.warmup) < 1 or not re.fullmatch(r'[a-z0-9-]*', args.report_suffix):
        parser.error('positive sample/scale/warmup counts and a plain lowercase report suffix required')
    manifest = json.loads((CONFIG / 'manifest.json').read_text())
    project = next(p for p in manifest['projects'] if p['id'] == 'ashkan18--graphlient')
    source = validate(project)
    prepared = json.loads((RESULTS / 'source-corpus-build-repaired.json').read_text())['projects'][project['id']]
    validate_dependencies(project, prepared, True)
    inspect = checked(['docker', 'image', 'inspect', '--format', '{{.Id}}', tag(project, True)])
    assert inspect['stdout'].strip() == prepared['image']
    image, runtime = manifest['base_image'], prepared['image']
    paths = ['compiler/tumbler.rb', 'compiler/class_methods.rb', 'compiler/class_loader.rb',
             'compiler/semantic_pipeline.rb', 'compiler/literal_repeat.rb', 'compiler/array_predicate.rb', 'compiler/vm_body.rb', 'compiler/owned_runtime.rb', 'runtime/native.c',
             'runtime/class_methods.c', 'runtime/method_lookup.c', 'runtime/literal_repeat.c', 'runtime/array_predicate.c',
             FIXTURE, 'tests/chilled_verify.rb', 'tests/chilled_refinement_fixture.rb', 'tools/graphlient.py', 'benchmarks/graphlient.rb',
             'experiments/graphlient/boot.rb', 'experiments/source-corpus/run.rb']
    paths += ['tests/class_fixture.rb', 'tests/class_verify.rb']
    paths += [f'tests/class_{name}_{kind}.rb' for name in ('dispatch', 'constants', 'roots')
              for kind in ('fixture', 'verify')]
    report = {'schema_version': 1, 'date': '2026-10-14', 'cpu': 4, 'base_image': image,
              'runtime_image': runtime, 'upstream_commit': project['commit'],
              'upstream_source_sha256': sha(source / 'lib/graphlient/query/serializer.rb'),
              'lock_sha256': prepared['resolved_lockfile_sha256'],
              'source_sha256': {p: sha(ROOT / p) for p in paths}, 'results': {}}
    report['host'] = platform.uname()._asdict()
    def artifacts():
        return {str(p.relative_to(ROOT)): sha(p) for base in ('build/chilled', BASE) for mode in MODES
                for name in ('manifest.json', 'methods.ll', 'tumbler_class.so')
                if (p := ROOT / base / mode / name).exists()}
    report['artifacts_sha256'] = artifacts()
    def prefix(env=None):
        base = container(runtime, 4)
        options = ['--mount', f'type=bind,source={ROOT},target=/tumbler,readonly']
        options += [v for k, value in (env or {}).items() for v in ('--env', f'{k}={value}')]
        return base[:-1] + options + [runtime]
    if args.action == 'build':
        for mode, extra in MODES.items():
            for owner, path, out, selected in [
                    ('ChilledFixture', FIXTURE, 'build/chilled/' + mode, None),
                    ('Graphlient::Query::Serializer', str((source / 'lib/graphlient/query/serializer.rb').relative_to(ROOT)), BASE + '/' + mode, 'indent')]:
                env = {'TUMBLER_CLASS_OWNER': owner, 'TUMBLER_FRAME_ROOTS': '1',
                       'TUMBLER_LEXICAL_CONSTANTS': '1', 'TUMBLER_ORDINARY_CALLS': '1', **extra}
                if selected:
                    env['TUMBLER_CLASS_METHODS'] = selected
                report['results'][mode + '/' + owner] = checked(command(image,
                    ['ruby', 'compiler/class_methods.rb', path, out], env, writable=True, cpu=4))
                print('built', mode, owner, flush=True)
    elif args.action == 'verify':
        probe = "require './compiler/class_methods'; begin; Tumbler::ClassFrontend.new('tests/chilled_refinement_fixture.rb', owner: 'RefinedRepetition').compile; raise 'refinement wrongly accepted'; rescue Tumbler::Unsupported => e; raise unless e.message.include?('lexical refinements'); puts e.message; end"
        report['results']['refinement_rejected'] = checked(command(image, ['ruby', '-e', probe], cpu=4))
        probe = "require './compiler/owned_runtime'; front = Tumbler::OwnedFrontend.new('tests/chilled_fixture.rb', owner: 'ChilledFixture'); methods = front.compile; raise if JSON.generate(methods).include?('chilled_string'); raise unless front.rejected.any? { |row| row[:reason].include?('chilled literals are not supported') }; puts 'standalone chilled strings remain explicitly unsupported'"
        report['results']['owned_chilled_rejected'] = checked(command(image, ['ruby', '-e', probe], cpu=4))
        for name in ('class', 'dispatch', 'constants', 'roots'):
            source_path = 'tests/class_fixture.rb' if name == 'class' else f'tests/class_{name}_fixture.rb'
            out = 'build/graphlient-regression/' + name
            env = {'TUMBLER_LEXICAL_CONSTANTS': '1', 'TUMBLER_FRAME_ROOTS': '1', 'TUMBLER_DIRECT_SHADOW': '1', 'TUMBLER_ORDINARY_CALLS': '1'}
            if name == 'constants':
                env['TUMBLER_CLASS_OWNER'] = 'ConstantFixtureScope::Child'
            checked(command(image, ['ruby', 'compiler/class_methods.rb', source_path, out], env, writable=True, cpu=4))
            script = 'tests/class_verify.rb' if name == 'class' else f'tests/class_{name}_verify.rb'
            report['results']['regression/' + name] = checked(command(image, ['ruby', script, out], cpu=4))
        for mode in MODES:
            for jit in ('off', 'yjit'):
                flags = ['--disable-yjit'] if jit == 'off' else ['--yjit']
                for debug in (False, True):
                    result = checked(command(image, ['ruby', *flags,
                        *(['--debug-frozen-string-literal'] if debug else []),
                        'tests/chilled_verify.rb', 'build/chilled/' + mode, mode], cpu=4))
                    result['verification'] = json.loads(result['stdout'])
                    report['results'][f'{mode}/{jit}/debug-{debug}'] = result
                env = {'TUMBLER_GRAPHLIENT_UNIT': '/tumbler/' + BASE + '/' + mode,
                       'RUBY_YJIT_ENABLE': '1' if jit == 'yjit' else '0'}
                config = {'prepare_argv': None, 'test_argv': project['test_argv'],
                          'native_boot': '/tumbler/experiments/graphlient/boot.rb'}
                result = checked(prefix(env) + ['ruby', '/tumbler/experiments/source-corpus/run.rb', json.dumps(config)])
                result['execution'] = json.loads(result.pop('stdout'))
                output = result['execution']['stages'][-1]['stdout']
                assert '96 examples, 0 failures' in output
                stats = next(json.loads(line)['tumbler_graphlient'] for line in output.splitlines() if line.startswith('{"tumbler_graphlient":'))
                assert stats['yjit'] == (jit == 'yjit')
                if mode == 'repeat':
                    assert stats['literal_repeats'] > 0
                else:
                    assert stats['literal_repeats'] == 0
                report['results'][mode + '/' + jit + '/upstream'] = result
                print('verified', mode, jit, '96 upstream examples', flush=True)
    else:
        jits = [args.jit] if args.jit else ('off', 'yjit')
        workloads = [(w, n * args.scale) for w, n in [('small', 12_000), ('nested', 2_000)] if not args.workload or w == args.workload]
        for jit in jits:
            flags = ['--disable-yjit'] if jit == 'off' else ['--yjit']
            for workload, iterations in workloads:
                modes = ('ruby', 'generic', 'repeat')
                for sample in range(args.samples):
                    for offset in range(len(modes)):
                        mode = modes[(sample + offset) % len(modes)]
                        result = checked(prefix() + ['ruby', *flags, '/tumbler/benchmarks/graphlient.rb', mode, workload, str(iterations), str(args.warmup)])
                        result['measurement'] = json.loads(result['stdout'])
                        assert result['measurement']['yjit'] == (jit == 'yjit')
                        report['results'][f'{jit}/{workload}/{sample}/{mode}'] = result
                    print('measured', jit, workload, sample + 1, flush=True)
        report['summary'] = {}
        for jit in jits:
            for workload, _ in workloads:
                rows = {}
                for mode in ('ruby', 'generic', 'repeat'):
                    values = [v['measurement'] for v in report['results'].values()
                              if v['measurement']['mode'] == mode and v['measurement']['workload'] == workload
                              and v['measurement']['yjit'] == (jit == 'yjit')]
                    rows[mode] = {key: statistics.median(v[key] / v['iterations'] for v in values)
                                  for key in ('cpu_seconds', 'allocations', 'collections')}
                    rows[mode]['cpu_range'] = [min(v['cpu_seconds'] / v['iterations'] for v in values),
                                               max(v['cpu_seconds'] / v['iterations'] for v in values)]
                report['summary'][jit + '/' + workload] = rows
    validate(project)
    final_artifacts = artifacts()
    if args.action != 'build':
        assert report['artifacts_sha256'] == final_artifacts, 'native artifacts changed during execution'
    report['artifacts_sha256'] = final_artifacts
    dest = RESULTS / ('graphlient-' + args.action + ('-' + args.report_suffix if args.report_suffix else '') + '.json')
    dest.write_text(json.dumps(report, indent=2) + '\n')
    print(dest)


if __name__ == '__main__':
    run()
