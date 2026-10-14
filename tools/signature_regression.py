#!/usr/bin/env python3
"""Regress preceding paths and instrument native signature ownership boundaries."""
import json
from source_corpus import ROOT, RESULTS, CONFIG, sha
from semantic import command
from graphlient import checked
from rails_milestone import TAG_SOURCE

image = json.loads((CONFIG / 'manifest.json').read_text())['base_image']
paths = [p for folder, pattern in [('compiler', '*.rb'), ('runtime', '*.c')] for p in sorted((ROOT / folder).glob(pattern))]
paths += [ROOT / p for p in ('tests/signature_fixture.rb', 'tests/signature_verify.rb', 'tests/signature_load_gc_verify.rb',
                            'tests/binding_sanitize_build.rb', 'tools/signature_regression.py')]
report = {'schema_version': 1, 'date': '2026-10-14', 'cpu': 4, 'image': image,
          'source_sha256': {str(p.relative_to(ROOT)): sha(p) for p in paths}, 'results': {}}
for action in ('build', 'verify'):
    row = checked(['python3', 'tools/graphlient.py', action, '--report-suffix', 'constructor'], timeout=300)
    row['report_sha256'] = sha(RESULTS / ('graphlient-' + action + '-constructor.json'))
    report['results']['literal-' + action] = row
    print('completed literal/class regression', action, flush=True)
# Syntax switches must remain local to the class frontend. Audit the unchanged
# standalone frontend against the same pristine corpus as preceding milestones.
row = checked(['python3', 'tools/source_corpus.py', 'audit'], timeout=300)
row['report_sha256'] = sha(RESULTS / 'source-corpus-audit.json')
audit = json.loads((RESULTS / 'source-corpus-audit.json').read_text())
assert all(p['exit_code'] == 0 for p in audit['projects'].values())
files = [f for p in audit['projects'].values() for f in p['analysis']['files']]
methods = [m for p in audit['projects'].values() for m in p['analysis']['methods']]
report['audit_summary'] = {'files': len(files), 'compiled_files': sum(f['status'] == 'compiled' for f in files),
                         'methods': len(methods), 'isolated_frontend_accepted': sum(m['isolated_frontend_accepted'] for m in methods)}
assert not any(f['status'] == 'compiler_failure' for f in files)
assert not any('compiler_failure' in m for m in methods)
assert report['audit_summary'] == {'files': 245, 'compiled_files': 0, 'methods': 1420, 'isolated_frontend_accepted': 353}
report['results']['owned-audit'] = row
print('completed standalone corpus audit', flush=True)
env = {'TUMBLER_CLASS_OWNER': 'ActionView::Helpers::TagHelper::TagBuilder', 'TUMBLER_CLASS_METHODS': 'content_tag_string',
       'TUMBLER_SAFE_INTERPOLATION': '1', 'TUMBLER_FRAME_ROOTS': '1', 'TUMBLER_LEXICAL_CONSTANTS': '1', 'TUMBLER_ORDINARY_CALLS': '1'}
out = 'build/signature-regression/tag'
report['results']['tag-build'] = checked(command(image, ['ruby', 'compiler/class_methods.rb', TAG_SOURCE, out], env, writable=True, cpu=4))
predicate = 'build/signature-regression/predicate-cache'
env = {'TUMBLER_CLASS_OWNER': 'PredicateFixture::Helpers', 'TUMBLER_CLASS_METHODS': 'rejected,selected,detected',
       'TUMBLER_ARRAY_PREDICATE': '1', 'TUMBLER_BINDING_CACHE': '1', 'TUMBLER_FRAME_ROOTS': '1',
       'TUMBLER_LEXICAL_CONSTANTS': '1', 'TUMBLER_ORDINARY_CALLS': '1'}
report['results']['predicate-build'] = checked(command(image, ['ruby', 'compiler/class_methods.rb', 'tests/predicate_fixture.rb', predicate], env, writable=True, cpu=4))
# The non-opt-in frontend must continue rejecting the new signatures.
probe = "require './compiler/class_methods'; f = Tumbler::ClassFrontend.new('tests/signature_fixture.rb', owner: 'SignatureFixture'); begin; f.compile; rescue Tumbler::Unsupported => e; raise unless e.message == 'no supported method bodies'; end; names = f.rejected.map { |r| r[:name] }; raise unless %w[keyword only_keywords block_value forwarded initialize].all? { |n| names.include?(n) }; puts JSON.generate(checks: 5)"
row = checked(command(image, ['ruby', '-e', probe], cpu=4))
row['verification'] = json.loads(row['stdout'])
report['results']['default-frontend'] = row
for jit in ('off', 'yjit'):
    flag = '--disable-yjit' if jit == 'off' else '--yjit'
    argv = ['sh', '-c', 'cp -R /tumbler/work/rails-production /tmp/store && cd /tmp/store && exec ruby ' + flag + ' /tumbler/tests/rails_tag_verify.rb /tumbler/' + out]
    row = checked(command(image, argv, cpu=4))
    row['verification'] = json.loads(row['stdout'].strip().splitlines()[-1])
    report['results']['tag/' + jit] = row
    for script in ('predicate_verify.rb', 'binding_cache_verify.rb', 'binding_context_verify.rb'):
        row = checked(command(image, ['ruby', flag, 'tests/' + script, predicate, 'native'], cpu=4))
        row['verification'] = json.loads(row['stdout'])
        report['results'][jit + '/' + script] = row
    row = checked(command(image, ['ruby', flag, 'tests/signature_load_gc_verify.rb', 'build/signature-fixture/cache'], cpu=4))
    row['verification'] = json.loads(row['stdout'])
    report['results']['load-gc/' + jit] = row
    print('verified Rails, preceding predicates and GC-load', jit, flush=True)
row = checked(command(image, ['ruby', 'tests/binding_sanitize_build.rb', 'build/signature-fixture/cache', 'build/signature-sanitizer'], writable=True, cpu=4))
row['instrumentation'] = json.loads(row['stdout'])
report['results']['sanitizer-build'] = row
env = {'LD_PRELOAD': row['instrumentation']['preload'], 'ASAN_OPTIONS': 'detect_leaks=0:detect_stack_use_after_return=0:abort_on_error=1',
       'UBSAN_OPTIONS': 'halt_on_error=1:print_stacktrace=1'}
for jit in ('off', 'yjit'):
    row = checked(command(image, ['ruby', '--disable-yjit' if jit == 'off' else '--yjit', 'tests/signature_load_gc_verify.rb', 'build/signature-sanitizer'], env, cpu=4))
    row['verification'] = json.loads(row['stdout'])
    report['results']['sanitizer/' + jit] = row
    print('verified instrumented signatures', jit, flush=True)
report['provenance'] = {}
for name in ('graphlient-constructor-build', 'graphlient-constructor-verify', 'graphlient-constructor-benchmark'):
    path = RESULTS / (name + '.json')
    data = json.loads(path.read_text())
    assert all(sha(ROOT / p) == digest for p, digest in data['source_sha256'].items()), 'recorded source changed'
    assert all(sha(ROOT / p) == digest for p, digest in data['artifacts_sha256'].items()), 'recorded artifact changed'
    report['provenance'][name] = sha(path)
assert all(sha(ROOT / p) == digest for p, digest in report['source_sha256'].items()), 'regression source changed'
report['sanitizer_artifacts_sha256'] = {str(p.relative_to(ROOT)): sha(p) for p in sorted((ROOT / 'build/signature-sanitizer').iterdir())}
dest = RESULTS / 'graphlient-constructor-regression.json'
dest.write_text(json.dumps(report, indent=2) + '\n')
print(dest)
