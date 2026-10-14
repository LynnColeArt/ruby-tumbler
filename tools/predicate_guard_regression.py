#!/usr/bin/env python3
"""Check guard lifetimes, startup changes, preceding paths and instrumented C."""
import json
from urllib.request import urlopen
from source_corpus import ROOT, RESULTS, CONFIG, sha
from semantic import command
from graphlient import checked
from rails_milestone import TAG_SOURCE

image = json.loads((CONFIG / 'manifest.json').read_text())['base_image']
paths = [p for folder, pattern in [('compiler', '*.rb'), ('runtime', '*.c')] for p in sorted((ROOT / folder).glob(pattern))]
paths += [ROOT / p for p in ('tests/predicate_guard_lifetime_verify.rb', 'tests/predicate_guard_startup_verify.rb', 'tests/predicate_guard_verify.rb',
                            'tests/predicate_each_verify.rb', 'tests/predicate_identity_probe.rb', 'tests/binding_sanitize_build.rb', 'tools/predicate_guard_regression.py')]
report = {'schema_version': 1, 'date': '2026-10-14', 'cpu': 4, 'image': image,
          'source_sha256': {str(p.relative_to(ROOT)): sha(p) for p in paths}, 'results': {}}
reference = ROOT / 'work/cruby-source/229531a6cfbf07e3caef30dbac24a2a3f3fed482'
reference_hashes = {'method.h': '0d17a321f4dbfdf74d3098ccc9b7068f71d72fe26808d70d675cc195c11bf20e', 'internal/imemo.h': '905989df46bea151b592ee776ff7b9a0a5fe4e295ddc87c062e03608a0f7d0e4', 'vm_method.c': '0fd63c218d50ee77ef40da96f25051779ff7fc7cb3390bb2557b3d53291c9080', 'array.c': 'be7fa780517422acfd21b6e83b76399555faa307a4bf5ff11b6dedcbf27b7610'}
for name, digest in reference_hashes.items():
    path = reference / name
    if not path.exists():
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(urlopen('https://raw.githubusercontent.com/ruby/ruby/' + reference.name + '/' + name, timeout=30).read())
    assert sha(path) == digest, 'pinned CRuby reference changed'
report['cruby_reference'] = {'commit': reference.name, 'sha256': reference_hashes}
for action in ('build', 'verify'):
    row = checked(['python3', 'tools/graphlient.py', action, '--report-suffix', 'guards'], timeout=300)
    row['report_sha256'] = sha(RESULTS / ('graphlient-' + action + '-guards.json'))
    report['results']['literal-' + action] = row
    print('completed literal/class regression', action, flush=True)
out = 'build/guard-regression/tag'
env = {'TUMBLER_CLASS_OWNER': 'ActionView::Helpers::TagHelper::TagBuilder', 'TUMBLER_CLASS_METHODS': 'content_tag_string',
       'TUMBLER_SAFE_INTERPOLATION': '1', 'TUMBLER_FRAME_ROOTS': '1', 'TUMBLER_LEXICAL_CONSTANTS': '1', 'TUMBLER_ORDINARY_CALLS': '1'}
report['results']['tag-build'] = checked(command(image, ['ruby', 'compiler/class_methods.rb', TAG_SOURCE, out], env, writable=True, cpu=4))
for jit in ('off', 'yjit'):
    flag = '--disable-yjit' if jit == 'off' else '--yjit'
    argv = ['sh', '-c', 'cp -R /tumbler/work/rails-production /tmp/store && cd /tmp/store && exec ruby ' + flag + ' /tumbler/tests/rails_tag_verify.rb /tumbler/' + out]
    row = checked(command(image, argv, cpu=4))
    row['verification'] = json.loads(row['stdout'].strip().splitlines()[-1])
    report['results']['tag/' + jit] = row
    for mode in ('selective', 'selective-composed'):
        for script, probes in [('predicate_guard_lifetime_verify.rb', ['normal', 'gc-load'] if mode == 'selective-composed' else ['normal']),
                               ('predicate_guard_startup_verify.rb', ['remove', 'replace', 'private', 'refinement'])]:
            for probe in probes:
                row = checked(command(image, ['ruby', flag, 'tests/' + script, 'build/guard-fixture/' + mode, probe], cpu=4))
                row['verification'] = json.loads(row['stdout'])
                report['results'][f'{mode}/{jit}/{script}/{probe}'] = row
    print('verified Rails, lifetime and startup guards', jit, flush=True)
row = checked(command(image, ['ruby', 'tests/binding_sanitize_build.rb', 'build/guard-fixture/selective-composed', 'build/guard-sanitizer'], writable=True, cpu=4))
row['instrumentation'] = json.loads(row['stdout'])
report['results']['sanitizer-build'] = row
env = {'LD_PRELOAD': row['instrumentation']['preload'], 'ASAN_OPTIONS': 'detect_leaks=0:detect_stack_use_after_return=0:abort_on_error=1',
       'UBSAN_OPTIONS': 'halt_on_error=1:print_stacktrace=1'}
for jit in ('off', 'yjit'):
    flag = '--disable-yjit' if jit == 'off' else '--yjit'
    probes = [('predicate_verify.rb', ['selective']), ('predicate_guard_lifetime_verify.rb', ['gc-load'])]
    probes += [('predicate_guard_verify.rb', [operator, action]) for operator in ('reject', 'detect', 'is_a?')
               for action in ['replace', 'private', 'protected', 'remove', 'undef', 'alias', 'prepend', 'restore'] + (['tree', 'callback'] if operator == 'is_a?' else ['inside'])]
    probes += [('predicate_each_verify.rb', [action]) for action in ('replace', 'private', 'protected', 'undef', 'remove')]
    probes += [('predicate_identity_probe.rb', [operator]) for operator in ('reject', 'detect')]
    probes += [('predicate_guard_startup_verify.rb', [action]) for action in ('remove', 'replace', 'private', 'refinement')]
    for index, (script, args) in enumerate(probes):
        row = checked(command(image, ['ruby', flag, 'tests/' + script, 'build/guard-sanitizer', *args], env, cpu=4))
        row['verification'] = json.loads(row['stdout'])
        if script == 'predicate_identity_probe.rb':
            assert row['verification']['matches']
        report['results'][f'sanitizer/{jit}/{index}/{script}'] = row
    print('verified instrumented guard adapter', jit, flush=True)
report['benchmark_provenance'] = {}
for name in ('graphlient-guards-build', 'graphlient-guards-mutations', 'graphlient-guards-verify', 'graphlient-guards-benchmark'):
    path = RESULTS / (name + '.json')
    data = json.loads(path.read_text())
    assert all(sha(ROOT / p) == digest for p, digest in data['source_sha256'].items()), 'recorded source changed'
    assert all(sha(ROOT / p) == digest for p, digest in data['artifacts_sha256'].items()), 'recorded artifact changed'
    report['benchmark_provenance'][name] = sha(path)
    if name == 'graphlient-guards-benchmark':
        for row in data['results'].values():
            measurement = row['measurement']
            mode = measurement['mode']
            if mode in ('selective-guards', 'selective-composed'):
                stats = measurement['stats']['predicates']
                expected = stats['array_predicates'] + stats['predicate_builtin_items'] + stats['predicate_dynamic_items']
                if mode == 'selective-guards':
                    expected += stats['array_predicates'] // 2
                assert stats['predicate_guard_lookups'] == expected, 'unexpected timed lookup count'
report['sanitizer_artifacts_sha256'] = {str(p.relative_to(ROOT)): sha(p) for p in sorted((ROOT / 'build/guard-sanitizer').iterdir())}
dest = RESULTS / 'graphlient-guards-regression.json'
dest.write_text(json.dumps(report, indent=2) + '\n')
print(dest)
