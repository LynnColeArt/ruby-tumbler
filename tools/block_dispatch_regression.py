#!/usr/bin/env python3
"""Regress class paths and instrument block dispatch and identity fallbacks."""
import json
import io
import tarfile
import subprocess
from source_corpus import ROOT, RESULTS, CONFIG, sha, execute
from semantic import command
from graphlient import checked
from rails_milestone import TAG_SOURCE

image = json.loads((CONFIG / 'manifest.json').read_text())['base_image']
paths = [p for folder, pattern in [('compiler', '*.rb'), ('runtime', '*.c')] for p in sorted((ROOT / folder).glob(pattern))]
paths += [ROOT / p for p in ('tests/block_dispatch_fixture.rb', 'tests/block_dispatch_verify.rb', 'tests/block_capture_verify.rb',
                            'tests/signature_fixture.rb', 'tests/signature_verify.rb', 'tests/signature_load_gc_verify.rb',
                            'tests/binding_sanitize_build.rb', 'tests/block_checkpoint_build.rb', 'tests/block_checkpoint_verify.rb', 'tools/block_dispatch_regression.py')]
report = {'schema_version': 1, 'date': '2026-10-15', 'cpu': 4, 'image': image,
          'source_sha256': {str(p.relative_to(ROOT)): sha(p) for p in paths}, 'results': {}}
for action in ('build', 'verify'):
    row = checked(['python3', 'tools/graphlient.py', action, '--report-suffix', 'blocks'], timeout=300)
    row['report_sha256'] = sha(RESULTS / ('graphlient-' + action + '-blocks.json'))
    report['results']['literal-' + action] = row
    print('completed literal/class regression', action, flush=True)
out = 'build/block-regression/tag'
env = {'TUMBLER_CLASS_OWNER': 'ActionView::Helpers::TagHelper::TagBuilder', 'TUMBLER_CLASS_METHODS': 'content_tag_string',
       'TUMBLER_SAFE_INTERPOLATION': '1', 'TUMBLER_FRAME_ROOTS': '1', 'TUMBLER_LEXICAL_CONSTANTS': '1', 'TUMBLER_ORDINARY_CALLS': '1'}
report['results']['tag-build'] = checked(command(image, ['ruby', 'compiler/class_methods.rb', TAG_SOURCE, out], env, writable=True, cpu=4))
for jit in ('off', 'yjit'):
    flag = '--disable-yjit' if jit == 'off' else '--yjit'
    argv = ['sh', '-c', 'cp -R /tumbler/work/rails-production /tmp/store && cd /tmp/store && exec ruby ' + flag + ' /tumbler/tests/rails_tag_verify.rb /tumbler/' + out]
    row = checked(command(image, argv, cpu=4))
    row['verification'] = json.loads(row['stdout'].strip().splitlines()[-1])
    report['results']['tag/' + jit] = row
    for script in ('signature_load_gc_verify.rb', 'block_capture_verify.rb'):
        row = checked(command(image, ['ruby', flag, 'tests/' + script, 'build/block-signature-fixture/direct'], cpu=4))
        row['verification'] = json.loads(row['stdout'])
        report['results'][jit + '/' + script] = row
    print('verified Rails and capture identity', jit, flush=True)
# Ruby replaces its signal alt stack. The preloaded GCC ASan runtime on musl
# otherwise attempts to munmap Ruby's non-page-aligned stack at thread teardown.
thread_probe = "require 'timeout'; q=Queue.new; t=Thread.new { q << true; sleep }; t.report_on_exception=false; Timeout.timeout(5){q.pop}; t.raise(Interrupt); begin;t.value;rescue Interrupt;end; puts 'ok'"
for alternate in (True, False):
    options = 'detect_leaks=0:detect_stack_use_after_return=0:abort_on_error=1' + ('' if alternate else ':use_sigaltstack=0')
    env = {'LD_PRELOAD': '/usr/lib/libasan.so.8:/usr/lib/libubsan.so.1', 'ASAN_OPTIONS': options, 'UBSAN_OPTIONS': 'halt_on_error=1:print_stacktrace=1'}
    row = execute(command(image, ['ruby', '-e', thread_probe], env, cpu=4), 180)
    if alternate:
        assert row['exit_code'] != 0 and 'AddressSanitizer failed to deallocate' in row['stderr']
    else:
        assert row['exit_code'] == 0 and row['stdout'].strip() == 'ok'
    report['results']['ruby-asan-thread/altstack-' + str(alternate)] = row
for kind, base in [('signature', 'build/block-signature-fixture/direct'), ('dispatch', 'build/block-dispatch-fixture/direct')]:
    out = 'build/block-' + kind + '-sanitizer'
    row = checked(command(image, ['ruby', 'tests/binding_sanitize_build.rb', base, out], writable=True, cpu=4))
    row['instrumentation'] = json.loads(row['stdout'])
    report['results']['sanitizer-build/' + kind] = row
    env = {'LD_PRELOAD': row['instrumentation']['preload'], 'ASAN_OPTIONS': 'detect_leaks=0:detect_stack_use_after_return=0:abort_on_error=1:use_sigaltstack=0',
           'UBSAN_OPTIONS': 'halt_on_error=1:print_stacktrace=1'}
    for jit in ('off', 'yjit'):
        tests = [('signature_load_gc_verify.rb', None), ('block_capture_verify.rb', None)] if kind == 'signature' else [
            ('block_dispatch_verify.rb', probe) for probe in ('normal', 'gc-load', 'startup-alias', 'trace-after')]
        for script, probe in tests:
            argv = ['ruby', '--disable-yjit' if jit == 'off' else '--yjit', 'tests/' + script, out] + ([probe] if probe else [])
            row = checked(command(image, argv, env, cpu=4))
            row['verification'] = json.loads(row['stdout'])
            report['results'][f'sanitizer/{kind}/{jit}/{script}/{probe}'] = row
        print('verified instrumented blocks', kind, jit, flush=True)
# Reproduce the previous adapter's identity mismatch, independently of the
# bind_call reference path that originally hid it.
snapshot = ROOT / 'work/block-prior'
snapshot.mkdir(parents=True, exist_ok=True)
archive = subprocess.check_output(['git', 'archive', '--format=tar', '9a6fcf0', 'compiler', 'runtime'], cwd=ROOT)
with tarfile.open(fileobj=io.BytesIO(archive)) as bundle:
    bundle.extractall(snapshot, filter='data')
env = {'TUMBLER_CLASS_OWNER': 'SignatureFixture', 'TUMBLER_CLASS_SIGNATURES': '1', 'TUMBLER_ARRAY_PREDICATE': '1',
       'TUMBLER_FRAME_ROOTS': '1', 'TUMBLER_LEXICAL_CONSTANTS': '1', 'TUMBLER_ORDINARY_CALLS': '1'}
old = 'build/signature-fixture/native'
report['results']['prior-build'] = checked(command(image, ['ruby', 'work/block-prior/compiler/class_methods.rb', 'tests/signature_fixture.rb', old], env, writable=True, cpu=4))
prior = json.loads((ROOT / 'docs/results/graphlient-constructor-2026-10-14-build.json').read_text())
for name in ('manifest.json', 'expected.marshal', 'methods.ll', 'tumbler_class.so'):
    assert sha(ROOT / old / name) == prior['artifacts_sha256'][old + '/' + name], 'prior build did not reproduce'
report['prior_artifacts_sha256'] = {old + '/' + name: sha(ROOT / old / name) for name in ('manifest.json', 'expected.marshal', 'methods.ll', 'tumbler_class.so')}
probe = "require './tests/signature_fixture'; require './compiler/class_loader'; SignatureFixture.send(:alias_method, :ruby_block_value, :block_value); info=Tumbler::ClassLoader.install(ARGV[0],source:File.expand_path('tests/signature_fixture.rb')); h=SignatureFixture.new; p=proc{}; p.define_singleton_method(:marker){1}; values=[Class.new(Proc).new{},p]; expected=values.map{|v|h.ruby_block_value(&v).equal?(v)}; actual=values.map{|v|h.block_value(&v).equal?(v)}; puts JSON.generate(expected:expected,actual:actual)"
for jit in ('off', 'yjit'):
    for name, base in [('prior', old), ('corrected', 'build/block-signature-fixture/direct')]:
        row = checked(command(image, ['ruby', '--disable-yjit' if jit == 'off' else '--yjit', '-e', probe, base], cpu=4))
        row['diagnostic'] = json.loads(row['stdout'])
        assert row['diagnostic']['expected'] == [True, True]
        assert row['diagnostic']['actual'] == ([False, False] if name == 'prior' else [True, True])
        report['results'][name + '/identity/' + jit] = row
for kind in ('block-checkpoint', 'block-checkpoint-negative'):
    out = 'build/' + kind
    row = checked(command(image, ['ruby', 'tests/block_checkpoint_build.rb', out], writable=True, cpu=4))
    row['instrumentation'] = json.loads(row['stdout'])
    report['results'][kind + '/build'] = row
    for jit in ('off', 'yjit'):
        row = checked(command(image, ['ruby', '--disable-yjit' if jit == 'off' else '--yjit', 'tests/block_checkpoint_verify.rb', out], cpu=4))
        row['verification'] = json.loads(row['stdout'])
        report['results'][kind + '/' + jit] = row
report['checkpoint_artifacts_sha256'] = {str(p.relative_to(ROOT)): sha(p) for name in ('block-checkpoint', 'block-checkpoint-negative') for p in sorted((ROOT / ('build/' + name)).iterdir())}
report['provenance'] = {}
for name in ('graphlient-blocks-build', 'graphlient-blocks-verify', 'graphlient-blocks-benchmark', 'graphlient-blocks-costs', 'block-dispatch-build', 'block-dispatch-verify'):
    path = RESULTS / (name + '.json')
    data = json.loads(path.read_text())
    assert all(sha(ROOT / p) == digest for p, digest in data['source_sha256'].items()), 'recorded source changed'
    assert all(sha(ROOT / p) == digest for p, digest in data['artifacts_sha256'].items()), 'recorded artifact changed'
    report['provenance'][name] = sha(path)
assert all(sha(ROOT / p) == digest for p, digest in report['source_sha256'].items()), 'regression source changed'
report['sanitizer_artifacts_sha256'] = {str(p.relative_to(ROOT)): sha(p) for name in ('signature', 'dispatch') for p in sorted((ROOT / ('build/block-' + name + '-sanitizer')).iterdir())}
path = RESULTS / 'graphlient-blocks-regression.json'
path.write_text(json.dumps(report, indent=2) + '\n')
print(path)
