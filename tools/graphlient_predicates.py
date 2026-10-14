#!/usr/bin/env python3
"""Compile unchanged module predicates, verify live callbacks, and time complete queries."""
import argparse
import json
import platform
import statistics
from source_corpus import CONFIG, ROOT, RESULTS, container, sha, validate, validate_dependencies, tag
from semantic import command
from graphlient import checked

BASE = 'build/graphlient-predicates'
MODES = {'generic': {}, 'native': {'TUMBLER_ARRAY_PREDICATE': '1'},
         'mismatch': {'TUMBLER_ARRAY_PREDICATE': '1', 'TUMBLER_LOOKUP_BUILD_ID_FOR_TEST': '00' * 20},
         'context': {'TUMBLER_ARRAY_PREDICATE': '1', 'TUMBLER_LEXICAL_CONSTANTS': '0', 'TUMBLER_DIRECT_CALLS': '0'},
         'selective': {'TUMBLER_ARRAY_PREDICATE': '1'}, 'selective-generic': {}}


def main():
    global BASE, MODES
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=('build', 'verify', 'benchmark'))
    parser.add_argument('--bindings', action='store_true', help='isolated weak-binding-cache experiment and matched controls')
    parser.add_argument('--samples', type=int, default=5)
    parser.add_argument('--jit', choices=('off', 'yjit'))
    parser.add_argument('--placement', choices=('all', 'selective'), default='all')
    args = parser.parse_args()
    fixture_base, indent_base = 'build/predicate-fixture', 'build/graphlient/repeat'
    report_prefix = 'graphlient-predicates'
    if args.bindings:
        BASE, fixture_base, indent_base = 'build/graphlient-bindings', 'build/binding-fixture', 'build/binding-indent'
        MODES = {**MODES, **{name + '-cache': {**env, 'TUMBLER_BINDING_CACHE': '1'} for name, env in MODES.items()}}
        report_prefix = 'graphlient-bindings'
    if args.samples < 1:
        parser.error('positive sample count required')
    manifest = json.loads((CONFIG / 'manifest.json').read_text())
    project = next(p for p in manifest['projects'] if p['id'] == 'ashkan18--graphlient')
    source = validate(project)
    prepared = json.loads((RESULTS / 'source-corpus-build-repaired.json').read_text())['projects'][project['id']]
    validate_dependencies(project, prepared, True)
    assert checked(['docker', 'image', 'inspect', '--format', '{{.Id}}', tag(project, True)])['stdout'].strip() == prepared['image']
    image, runtime = manifest['base_image'], prepared['image']
    paths = [str(p.relative_to(ROOT)) for folder, suffix in [('compiler', '*.rb'), ('runtime', '*.c')]
             for p in sorted((ROOT / folder).glob(suffix))]
    paths += ['tests/predicate_fixture.rb', 'tests/predicate_verify.rb', 'tests/predicate_loader_verify.rb', 'tests/predicate_select_probe.rb',
              'tests/binding_cache_verify.rb', 'tools/graphlient_predicates.py', 'tools/graphlient.py', 'tools/source_corpus.py',
              'experiments/graphlient/predicate_boot.rb', 'experiments/source-corpus/run.rb', 'benchmarks/graphlient_predicates.rb']
    report = {'schema_version': 1, 'date': '2026-10-14', 'cpu': 4, 'base_image': image,
              'runtime_image': runtime, 'upstream_commit': project['commit'],
              'lock_sha256': prepared['resolved_lockfile_sha256'], 'host': platform.uname()._asdict(),
              'source_sha256': {p: sha(ROOT / p) for p in paths},
              'upstream_source_sha256': {p: sha(source / p) for p in ('lib/graphlient/query/serializer.rb', 'lib/graphlient/query/serializer/arguments.rb')}, 'results': {}}
    def artifacts():
        return {str(p.relative_to(ROOT)): sha(p) for base, modes in [(BASE, MODES), (fixture_base, MODES), (indent_base.rsplit('/', 1)[0], [indent_base.rsplit('/', 1)[1]])]
                for mode in modes for name in ('manifest.json', 'expected.marshal', 'methods.ll', 'tumbler_class.so')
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
                    ('PredicateFixture::Helpers', 'tests/predicate_fixture.rb', fixture_base + '/' + mode, 'rejected,selected,detected'),
                    ('Graphlient::Query::Serializer::Arguments', str((source / 'lib/graphlient/query/serializer/arguments.rb').relative_to(ROOT)), BASE + '/' + mode,
                     'field_args,hash_arg' if mode.startswith('selective') else 'field_args,directive_args,hash_arg')]:
                env = {'TUMBLER_CLASS_OWNER': owner, 'TUMBLER_CLASS_METHODS': selected, 'TUMBLER_FRAME_ROOTS': '1',
                       'TUMBLER_LEXICAL_CONSTANTS': '1', 'TUMBLER_ORDINARY_CALLS': '1', **extra}
                report['results'][mode + '/' + owner] = checked(command(image, ['ruby', 'compiler/class_methods.rb', path, out], env, writable=True, cpu=4))
                print('built', mode, owner, flush=True)
        env = {'TUMBLER_CLASS_OWNER': 'Graphlient::Query::Serializer', 'TUMBLER_CLASS_METHODS': 'indent',
               'TUMBLER_FRAME_ROOTS': '1', 'TUMBLER_LEXICAL_CONSTANTS': '1', 'TUMBLER_ORDINARY_CALLS': '1', 'TUMBLER_LITERAL_REPEAT': '1'}
        report['results']['indent'] = checked(command(image, ['ruby', 'compiler/class_methods.rb', str((source / 'lib/graphlient/query/serializer.rb').relative_to(ROOT)), indent_base], env, writable=True, cpu=4))
    elif args.action == 'verify':
        for mode in MODES:
            plain_mode = mode.removesuffix('-cache')
            for jit in ('off', 'yjit'):
                flags = ['--disable-yjit'] if jit == 'off' else ['--yjit']
                row = checked(command(image, ['ruby', *flags, 'tests/predicate_verify.rb', fixture_base + '/' + mode, plain_mode], cpu=4))
                row['verification'] = json.loads(row['stdout'])
                report['results'][mode + '/' + jit] = row
                row = checked(command(image, ['ruby', *flags, 'tests/predicate_loader_verify.rb', fixture_base + '/' + mode], cpu=4))
                report['results'][mode + '/' + jit + '/loader'] = row
                if plain_mode in ('native', 'context'):
                    row = checked(command(image, ['ruby', *flags, 'tests/predicate_verify.rb', fixture_base + '/' + mode, plain_mode, 'late-trace'], cpu=4))
                    row['verification'] = json.loads(row['stdout'])
                    report['results'][mode + '/' + jit + '/late-trace'] = row
                env = {'TUMBLER_GRAPHLIENT_PREDICATES': '/tumbler/' + BASE + '/' + mode, 'TUMBLER_GRAPHLIENT_INDENT': '/tumbler/' + indent_base, 'RUBY_YJIT_ENABLE': '1' if jit == 'yjit' else '0'}
                config = {'prepare_argv': None, 'test_argv': project['test_argv'], 'native_boot': '/tumbler/experiments/graphlient/predicate_boot.rb'}
                row = checked(prefix(env) + ['ruby', '/tumbler/experiments/source-corpus/run.rb', json.dumps(config)])
                row['execution'] = json.loads(row.pop('stdout'))
                output = row['execution']['stages'][-1]['stdout']
                assert '96 examples, 0 failures' in output
                stats = next(json.loads(line)['tumbler_graphlient_predicates'] for line in output.splitlines() if line.startswith('{"tumbler_graphlient_predicates":'))
                assert stats['yjit'] == (jit == 'yjit')
                assert (stats['array_predicates'] > 0) == (plain_mode in ('native', 'context', 'selective'))
                assert stats['indent_repeats'] == 394
                report['results'][mode + '/' + jit + '/upstream'] = row
                if args.bindings and mode.endswith('-cache'):
                    row = checked(command(image, ['ruby', *flags, 'tests/binding_cache_verify.rb', fixture_base + '/' + mode, plain_mode], cpu=4))
                    row['verification'] = json.loads(row['stdout'])
                    report['results'][mode + '/' + jit + '/cache'] = row
                    if plain_mode == 'native':
                        for probe in ('hash', 'weakkey', 'missing', 'override', 'bind', 'gc-load'):
                            row = checked(command(image, ['ruby', *flags, 'tests/binding_cache_verify.rb', fixture_base + '/' + mode, plain_mode, probe], cpu=4))
                            row['verification'] = json.loads(row['stdout'])
                            report['results'][mode + '/' + jit + '/cache/' + probe] = row
                print('verified', mode, jit, flush=True)
        for jit in ('off', 'yjit'):
            flags = ['--disable-yjit'] if jit == 'off' else ['--yjit']
            row = checked(command(image, ['ruby', *flags, 'tests/predicate_select_probe.rb'], cpu=4))
            row['diagnostic'] = json.loads(row['stdout'])
            assert row['diagnostic']['yjit'] == (jit == 'yjit')
            report['results']['select-diagnostic/' + jit] = row
    else:
        for jit in [args.jit] if args.jit else ('off', 'yjit'):
            flags = ['--disable-yjit'] if jit == 'off' else ['--yjit']
            for workload, iterations in [('small', 60_000), ('nested', 10_000)]:
                modes = ('ruby', 'repeat', 'generic', 'native') if args.placement == 'all' else ('ruby', 'repeat', 'selective-generic', 'selective')
                if args.bindings:
                    modes = modes + tuple(mode + '-cache' for mode in modes[2:])
                for sample in range(args.samples):
                    for offset in range(len(modes)):
                        mode = modes[(sample + offset) % len(modes)]
                        row = checked(prefix({'TUMBLER_GRAPHLIENT_BASE': '/tumbler/' + BASE, 'TUMBLER_GRAPHLIENT_INDENT': '/tumbler/' + indent_base}) + ['ruby', *flags, '/tumbler/benchmarks/graphlient_predicates.rb', mode, workload, str(iterations), '10000'])
                        row['measurement'] = json.loads(row['stdout'])
                        assert row['measurement']['yjit'] == (jit == 'yjit')
                        report['results'][f'{jit}/{workload}/{sample}/{mode}'] = row
                    print('measured', jit, workload, sample + 1, flush=True)
        report['summary'] = {}
        for key in sorted({k.rsplit('/', 2)[0] for k in report['results']}):
            report['summary'][key] = {}
            for mode in modes:
                rows = [r['measurement'] for k, r in report['results'].items() if k.startswith(key + '/') and k.endswith('/' + mode)]
                result = {metric: statistics.median(r[metric] / r['iterations'] for r in rows) for metric in ('cpu_seconds', 'allocations', 'collections')}
                result['cpu_range'] = [min(r['cpu_seconds'] / r['iterations'] for r in rows), max(r['cpu_seconds'] / r['iterations'] for r in rows)]
                result['rss_bytes'] = statistics.median(r['memory_after']['VmRSS'] for r in rows)
                report['summary'][key][mode] = result
    validate(project)
    final = artifacts()
    if args.action != 'build':
        assert final == report['artifacts_sha256'], 'native artifacts changed during execution'
    report['artifacts_sha256'] = final
    dest = RESULTS / (report_prefix + '-' + args.action + ('-selective' if args.action == 'benchmark' and args.placement == 'selective' else '') + ('-' + args.jit if args.action == 'benchmark' and args.jit else '') + '.json')
    dest.write_text(json.dumps(report, indent=2) + '\n')
    print(dest)


if __name__ == '__main__':
    main()
