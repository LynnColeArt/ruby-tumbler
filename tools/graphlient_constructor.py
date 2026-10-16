#!/usr/bin/env python3
"""Verify native keyword/block signatures and measure an unchanged constructor."""
import argparse
import json
import platform
import statistics
from source_corpus import CONFIG, ROOT, RESULTS, container, sha, validate, validate_dependencies, tag
from semantic import command
from graphlient import checked

BASE = 'build/graphlient-constructor'
FIXTURE = 'build/signature-fixture'
MODES = {'native': {}, 'cache': {'TUMBLER_BINDING_CACHE': '1'},
         'context': {'TUMBLER_DIRECT_CALLS': '0', 'TUMBLER_LEXICAL_CONSTANTS': '0'},
         'slot-roots': {'TUMBLER_FRAME_ROOTS': '0'}}


def main():
    global BASE, FIXTURE, MODES
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=('build', 'verify', 'benchmark'))
    parser.add_argument('--samples', type=int, default=5)
    parser.add_argument('--blocks', action='store_true', help='isolated public/private block dispatch experiment')
    args = parser.parse_args()
    report_prefix = 'graphlient-constructor'
    if args.blocks:
        BASE, FIXTURE, report_prefix = 'build/graphlient-blocks', 'build/block-signature-fixture', 'graphlient-blocks'
        MODES = {'public': {'TUMBLER_BLOCK_DISPATCH': '1'},
                 'direct': {'TUMBLER_BLOCK_DISPATCH': '1', 'TUMBLER_PRIVATE_BLOCK_DISPATCH': '1'},
                 'mismatch': {'TUMBLER_BLOCK_DISPATCH': '1', 'TUMBLER_PRIVATE_BLOCK_DISPATCH': '1', 'TUMBLER_LOOKUP_BUILD_ID_FOR_TEST': '00' * 20},
                 'context': {'TUMBLER_BLOCK_DISPATCH': '1', 'TUMBLER_PRIVATE_BLOCK_DISPATCH': '1', 'TUMBLER_DIRECT_CALLS': '0'},
                 'slot-roots': {'TUMBLER_BLOCK_DISPATCH': '1', 'TUMBLER_PRIVATE_BLOCK_DISPATCH': '1', 'TUMBLER_FRAME_ROOTS': '0'}}
    if args.samples < 1:
        parser.error('positive sample count required')
    manifest = json.loads((CONFIG / 'manifest.json').read_text())
    project = next(p for p in manifest['projects'] if p['id'] == 'ashkan18--graphlient')
    source = validate(project)
    prepared = json.loads((RESULTS / 'source-corpus-build-repaired.json').read_text())['projects'][project['id']]
    validate_dependencies(project, prepared, True)
    runtime = prepared['image']
    assert checked(['docker', 'image', 'inspect', '--format', '{{.Id}}', tag(project, True)])['stdout'].strip() == runtime
    image = manifest['base_image']
    paths = [p for folder, pattern in [('compiler', '*.rb'), ('runtime', '*.c')] for p in sorted((ROOT / folder).glob(pattern))]
    paths += [ROOT / p for p in ('tests/signature_fixture.rb', 'tests/signature_verify.rb', 'tests/constructor_verify.rb',
                                'tools/graphlient_constructor.py', 'tools/source_corpus.py', 'tools/graphlient.py',
                                'benchmarks/graphlient_constructor.rb', 'experiments/graphlient/constructor_boot.rb')]
    report = {'schema_version': 1, 'date': '2026-10-15' if args.blocks else '2026-10-14', 'cpu': 4, 'base_image': image, 'runtime_image': runtime,
              'host': platform.uname()._asdict(), 'upstream_commit': project['commit'],
              'upstream_source_sha256': sha(source / 'lib/graphlient/query/serializer.rb'),
              'lock_sha256': prepared['resolved_lockfile_sha256'],
              'source_sha256': {str(p.relative_to(ROOT)): sha(p) for p in paths}, 'results': {}}
    def artifacts():
        return {str(p.relative_to(ROOT)): sha(p) for base in (BASE, FIXTURE)
                for p in sorted((ROOT / base).rglob('*')) if p.is_file()}
    before = artifacts()
    env = {'TUMBLER_FRAME_ROOTS': '1', 'TUMBLER_LEXICAL_CONSTANTS': '1', 'TUMBLER_ORDINARY_CALLS': '1'}
    def prefix(extra=None):
        base = container(runtime, 4)
        options = ['--mount', f'type=bind,source={ROOT},target=/tumbler,readonly']
        options += [v for k, value in (extra or {}).items() for v in ('--env', f'{k}={value}')]
        return base[:-1] + options + [runtime]
    if args.action == 'build':
        for name, extra in MODES.items():
            options = {**env, 'TUMBLER_CLASS_OWNER': 'SignatureFixture', 'TUMBLER_CLASS_SIGNATURES': '1', 'TUMBLER_ARRAY_PREDICATE': '1', **extra}
            report['results']['fixture/' + name] = checked(command(image, ['ruby', 'compiler/class_methods.rb', 'tests/signature_fixture.rb', FIXTURE + '/' + name], options, writable=True, cpu=4))
        source_path = str((source / 'lib/graphlient/query/serializer.rb').relative_to(ROOT))
        builds = [('indent', source_path, 'Graphlient::Query::Serializer', 'indent', {'TUMBLER_LITERAL_REPEAT': '1'}),
                  ('predicates', source_path[:-3] + '/arguments.rb', 'Graphlient::Query::Serializer::Arguments', 'field_args,hash_arg',
                   {'TUMBLER_ARRAY_PREDICATE': '1', 'TUMBLER_PREDICATE_GUARDS': '1', 'TUMBLER_PREDICATE_IDS': '1', 'TUMBLER_PREDICATE_EACH_GUARD': '0'}),
                  ('constructor', source_path, 'Graphlient::Query::Serializer', 'initialize', {'TUMBLER_CLASS_SIGNATURES': '1'})]
        if args.blocks:
            builds += [(name, source_path, 'Graphlient::Query::Serializer', 'initialize', {'TUMBLER_CLASS_SIGNATURES': '1', **extra}) for name, extra in MODES.items() if name != 'slot-roots']
        for name, path, owner, selected, extra in builds:
            options = {**env, 'TUMBLER_CLASS_OWNER': owner, 'TUMBLER_CLASS_METHODS': selected, **extra}
            report['results'][name] = checked(command(image, ['ruby', 'compiler/class_methods.rb', path, BASE + '/' + name], options, writable=True, cpu=4))
            print('built', name, flush=True)
    elif args.action == 'verify':
        for jit in ('off', 'yjit'):
            flag = '--disable-yjit' if jit == 'off' else '--yjit'
            for name in MODES:
                row = checked(command(image, ['ruby', flag, 'tests/signature_verify.rb', FIXTURE + '/' + name], cpu=4))
                row['verification'] = json.loads(row['stdout'])
                report['results'][jit + '/' + name] = row
            for name in (('constructor', 'public', 'direct', 'mismatch', 'context') if args.blocks else ('constructor',)):
                options = {'TUMBLER_GRAPHLIENT_CONSTRUCTOR_BASE': '/tumbler/' + BASE, 'TUMBLER_GRAPHLIENT_CONSTRUCTOR_MODE': name}
                row = checked(prefix(options) + ['ruby', flag, '/tumbler/tests/constructor_verify.rb'])
                row['verification'] = json.loads(row['stdout'])
                report['results'][jit + '/constructor/' + name] = row
                config = {'prepare_argv': None, 'test_argv': project['test_argv'], 'native_boot': '/tumbler/experiments/graphlient/constructor_boot.rb'}
                row = checked(prefix({**options, 'RUBY_YJIT_ENABLE': '1' if jit == 'yjit' else '0'}) + ['ruby', '/tumbler/experiments/source-corpus/run.rb', json.dumps(config)])
                row['execution'] = json.loads(row.pop('stdout'))
                output = row['execution']['stages'][-1]['stdout']
                assert '96 examples, 0 failures' in output, output
                report['results'][jit + '/upstream/' + name] = row
            print('verified signatures, constructor and upstream', jit, flush=True)
    else:
        for jit in ('off', 'yjit'):
            flag = '--disable-yjit' if jit == 'off' else '--yjit'
            for workload, iterations in [('small', 60_000), ('nested', 10_000)]:
                modes = ('ruby', 'selective', 'constructor', 'public', 'direct') if args.blocks else ('ruby', 'selective', 'constructor')
                for sample in range(args.samples):
                    for offset in range(len(modes)):
                        mode = modes[(sample + offset) % len(modes)]
                        row = checked(prefix({'TUMBLER_GRAPHLIENT_CONSTRUCTOR_BASE': '/tumbler/' + BASE}) + ['ruby', flag, '/tumbler/benchmarks/graphlient_constructor.rb', mode, workload, str(iterations), '10000'])
                        row['measurement'] = json.loads(row['stdout'])
                        assert row['measurement']['yjit'] == (jit == 'yjit')
                        report['results'][f'{jit}/{workload}/{sample}/{mode}'] = row
                    print('measured', jit, workload, sample + 1, flush=True)
        report['summary'] = {}
        for jit in ('off', 'yjit'):
            for workload in ('small', 'nested'):
                rows = {}
                for mode in (('ruby', 'selective', 'constructor', 'public', 'direct') if args.blocks else ('ruby', 'selective', 'constructor')):
                    values = [v['measurement'] for v in report['results'].values() if v['measurement']['mode'] == mode
                              and v['measurement']['workload'] == workload and v['measurement']['yjit'] == (jit == 'yjit')]
                    rows[mode] = {key: statistics.median(v[key] / v['iterations'] for v in values) for key in ('cpu_seconds', 'allocations', 'collections')}
                    rows[mode]['cpu_range'] = [min(v['cpu_seconds'] / v['iterations'] for v in values), max(v['cpu_seconds'] / v['iterations'] for v in values)]
                    rows[mode]['rss_median'] = statistics.median(v['memory_after']['VmRSS'] for v in values)
                report['summary'][jit + '/' + workload] = rows
    validate(project)
    if args.action != 'build':
        assert before == artifacts(), 'artifacts changed during execution'
    report['artifacts_sha256'] = artifacts()
    assert all(sha(ROOT / p) == digest for p, digest in report['source_sha256'].items()), 'sources changed during execution'
    path = RESULTS / (report_prefix + '-' + args.action + '.json')
    path.write_text(json.dumps(report, indent=2) + '\n')
    print(path)


if __name__ == '__main__':
    main()
