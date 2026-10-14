#!/usr/bin/env python3
"""Run class/literal/Rails regressions and instrument the new binding adapter."""
import json
from source_corpus import ROOT, RESULTS, CONFIG, sha, execute
from semantic import command
from graphlient import checked
from rails_milestone import TAG_SOURCE

image = json.loads((CONFIG / 'manifest.json').read_text())['base_image']
paths = [p for folder, pattern in [('compiler', '*.rb'), ('runtime', '*.c')] for p in sorted((ROOT / folder).glob(pattern))]
paths += [ROOT / p for p in ('tests/binding_cache_verify.rb', 'tests/binding_context_verify.rb', 'tests/binding_sanitize_build.rb', 'tools/binding_cache_regression.py', 'tests/rails_tag_verify.rb')]
report = {'schema_version': 1, 'date': '2026-10-14', 'cpu': 4, 'image': image,
          'source_sha256': {str(p.relative_to(ROOT)): sha(p) for p in paths}, 'results': {}}
for action in ('build', 'verify'):
    row = checked(['python3', 'tools/graphlient.py', action, '--report-suffix', 'bindings'], timeout=300)
    row['report_sha256'] = sha(RESULTS / ('graphlient-' + action + '-bindings.json'))
    report['results']['literal-' + action] = row
    print('completed literal/class regression', action, flush=True)
out = 'build/binding-regression/tag'
env = {'TUMBLER_CLASS_OWNER': 'ActionView::Helpers::TagHelper::TagBuilder', 'TUMBLER_CLASS_METHODS': 'content_tag_string',
       'TUMBLER_SAFE_INTERPOLATION': '1', 'TUMBLER_FRAME_ROOTS': '1', 'TUMBLER_LEXICAL_CONSTANTS': '1', 'TUMBLER_ORDINARY_CALLS': '1'}
report['results']['tag-build'] = checked(command(image, ['ruby', 'compiler/class_methods.rb', TAG_SOURCE, out], env, writable=True, cpu=4))
for jit in ('off', 'yjit'):
    flag = '--disable-yjit' if jit == 'off' else '--yjit'
    argv = ['sh', '-c', 'cp -R /tumbler/work/rails-production /tmp/store && cd /tmp/store && exec ruby ' + flag + ' /tumbler/tests/rails_tag_verify.rb /tumbler/' + out]
    row = checked(command(image, argv, cpu=4))
    row['verification'] = json.loads(row['stdout'].strip().splitlines()[-1])
    report['results']['tag/' + jit] = row
    row = checked(command(image, ['ruby', flag, 'tests/binding_context_verify.rb', 'build/binding-fixture/native-cache'], cpu=4))
    row['verification'] = json.loads(row['stdout'])
    report['results']['binding-context/' + jit] = row
    print('verified Rails tag', jit, flush=True)
row = checked(command(image, ['ruby', 'tests/binding_sanitize_build.rb', 'build/binding-fixture/native-cache', 'build/binding-sanitizer'], writable=True, cpu=4))
row['instrumentation'] = json.loads(row['stdout'])
report['results']['sanitizer-build'] = row
env = {'LD_PRELOAD': row['instrumentation']['preload'], 'ASAN_OPTIONS': 'detect_leaks=0:detect_stack_use_after_return=0:abort_on_error=1',
       'UBSAN_OPTIONS': 'halt_on_error=1:print_stacktrace=1'}
for jit in ('off', 'yjit'):
    flag = '--disable-yjit' if jit == 'off' else '--yjit'
    for test in ('predicate_verify.rb', 'binding_cache_verify.rb', 'binding_context_verify.rb'):
        row = checked(command(image, ['ruby', flag, 'tests/' + test, 'build/binding-sanitizer', 'native'], env, cpu=4))
        row['verification'] = json.loads(row['stdout'])
        report['results']['sanitizer/' + jit + '/' + test] = row
    print('verified instrumented adapter', jit, flush=True)
report['results']['sanitizer-negative-build'] = checked(command(image, ['ruby', 'tests/binding_sanitize_build.rb', 'build/binding-fixture/native-cache', 'build/binding-sanitizer-negative'], writable=True, cpu=4))
probe = "require './tests/predicate_fixture'; require './compiler/class_loader'; Tumbler::ClassLoader.install('build/binding-sanitizer-negative', source: File.expand_path('tests/predicate_fixture.rb')); PredicateFixture::Host.new.send(:selected, [nil])"
row = execute(command(image, ['ruby', '-e', probe], env, cpu=4), 180)
assert row['exit_code'] != 0 and 'AddressSanitizer: heap-buffer-overflow' in row['stderr'], 'sanitizer failed to reject deliberate heap overrun'
report['results']['sanitizer-negative'] = row
report['benchmark_provenance'] = {}
for name in ('graphlient-bindings-benchmark', 'graphlient-bindings-benchmark-selective'):
    path = RESULTS / (name + '.json')
    timed = json.loads(path.read_text())
    assert all(sha(ROOT / p) == digest for p, digest in timed['source_sha256'].items()), 'measured source changed'
    assert all(sha(ROOT / p) == digest for p, digest in timed['artifacts_sha256'].items()), 'measured artifact changed'
    report['benchmark_provenance'][name] = sha(path)
report['sanitizer_artifacts_sha256'] = {str(p.relative_to(ROOT)): sha(p) for p in sorted((ROOT / 'build/binding-sanitizer').iterdir())}
dest = RESULTS / 'graphlient-bindings-regression.json'
dest.write_text(json.dumps(report, indent=2) + '\n')
print(dest)
