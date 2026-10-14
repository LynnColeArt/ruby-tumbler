#!/usr/bin/env python3
"""Recheck the changed loader's Rails proof and standalone corpus boundary."""
import hashlib
import json
from collections import Counter
from source_corpus import ROOT, RESULTS, sha
from semantic import command
from graphlient import checked
from rails_milestone import TAG_SOURCE

image = json.loads((ROOT / 'experiments/source-corpus/manifest.json').read_text())['base_image']
paths = [p for folder, pattern in [('compiler', '*.rb'), ('runtime', '*.c')] for p in sorted((ROOT / folder).glob(pattern))]
paths += [ROOT / p for p in ['tools/graphlient_predicate_regression.py', 'tests/predicate_trace_probe.rb', 'tests/rails_tag_verify.rb']]
report = {'schema_version': 1, 'date': '2026-10-14', 'cpu': 4, 'image': image,
          'source_sha256': {str(p.relative_to(ROOT)): sha(p) for p in paths}, 'results': {}}
for action in ('build', 'verify'):
    report['results']['literal-' + action] = checked(['python3', 'tools/graphlient.py', action, '--report-suffix', 'predicates'], timeout=300)
    report['results']['literal-' + action]['report_sha256'] = sha(RESULTS / ('graphlient-' + action + '-predicates.json'))
    print('completed literal/class regression', action, flush=True)
out = 'build/graphlient-predicate-regression/tag'
env = {'TUMBLER_CLASS_OWNER': 'ActionView::Helpers::TagHelper::TagBuilder', 'TUMBLER_CLASS_METHODS': 'content_tag_string',
       'TUMBLER_SAFE_INTERPOLATION': '1', 'TUMBLER_FRAME_ROOTS': '1', 'TUMBLER_LEXICAL_CONSTANTS': '1', 'TUMBLER_ORDINARY_CALLS': '1'}
report['results']['tag-build'] = checked(command(image, ['ruby', 'compiler/class_methods.rb', TAG_SOURCE, out], env, writable=True, cpu=4))
for jit in ('off', 'yjit'):
    flag = '--disable-yjit' if jit == 'off' else '--yjit'
    argv = ['sh', '-c', 'cp -R /tumbler/work/rails-production /tmp/store && cd /tmp/store && exec ruby ' + flag + ' /tumbler/tests/rails_tag_verify.rb /tumbler/' + out]
    row = checked(command(image, argv, cpu=4))
    row['verification'] = json.loads(row['stdout'].strip().splitlines()[-1])
    report['results']['tag/' + jit] = row
    row = checked(command(image, ['ruby', flag, 'tests/predicate_trace_probe.rb', 'build/predicate-fixture/native'], cpu=4))
    row['diagnostic'] = json.loads(row['stdout'])
    assert ['c_return', 'reject'] not in row['diagnostic']['native'][1]
    assert ['c_return', 'reject'] in row['diagnostic']['ruby'][1]
    report['results']['trace-boundary/' + jit] = row
    print('verified Rails tag and tracing boundary', jit, flush=True)
report['results']['corpus-audit'] = checked(['python3', 'tools/source_corpus.py', 'audit'], timeout=300)
audit_path = RESULTS / 'source-corpus-audit.json'
audit = json.loads(audit_path.read_text())
summary = {}
for name, row in audit['projects'].items():
    analysis = row['analysis']
    assert row['exit_code'] == 0
    assert all(f['status'] == 'unsupported' for f in analysis['files'])
    assert all('compiler_failure' not in m for m in analysis['methods'])
    summary[name] = {'files': len(analysis['files']), 'methods': len(analysis['methods']),
                     'isolated_accepted': sum(m['isolated_frontend_accepted'] for m in analysis['methods']),
                     'file_statuses': dict(Counter(f['status'] for f in analysis['files'])),
                     'compiler_sha256': analysis['compiler_sha256']}
assert sum(p['files'] for p in summary.values()) == 245
assert sum(p['methods'] for p in summary.values()) == 1420
assert sum(p['isolated_accepted'] for p in summary.values()) == 353
report['corpus_summary'] = summary
report['raw_corpus_audit_sha256'] = sha(audit_path)
report['benchmark_provenance'] = {}
repairs = [
    {'before': '@terminal_predicate = node.body&.body&.length == 1 ? node.body.body.first : nil',
     'after': '@terminal_predicate = node.body.is_a?(Prism::StatementsNode) && node.body.body.length == 1 ? node.body.body.first : nil'},
    {'before': 'block.parameters.locals.empty? && block.body&.body&.length == 1',
     'after': 'block.parameters.locals.empty? && block.body.is_a?(Prism::StatementsNode) && block.body.body.length == 1'},
    {'before': '', 'after': "          reject(node, 'class/module rescue bodies remain in CRuby') if node.body && !node.body.is_a?(Prism::StatementsNode)\n"}]
compiler_source = (ROOT / 'compiler/class_methods.rb').read_text()
for stem in ('graphlient-predicates-benchmark', 'graphlient-predicates-benchmark-selective'):
    path = RESULTS / (stem + '.json')
    timed = json.loads(path.read_text())
    differences = {p: {'measured': digest, 'final': sha(ROOT / p)} for p, digest in timed['source_sha256'].items()
                   if sha(ROOT / p) != digest}
    core_differences = {p for p in differences if p.startswith(('compiler/', 'runtime/'))}
    assert core_differences <= {'compiler/class_methods.rb'}, 'runtime changed; rerun benchmarks'
    if core_differences:
        measured_source = compiler_source
        for repair in repairs:
            assert measured_source.count(repair['after']) == 1
            measured_source = measured_source.replace(repair['after'], repair['before'])
        assert hashlib.sha256(measured_source.encode()).hexdigest() == timed['source_sha256']['compiler/class_methods.rb'], 'compiler changed beyond parser repair; rerun benchmarks'
    assert all(sha(ROOT / p) == digest for p, digest in timed['artifacts_sha256'].items()), 'measured native artifacts changed; rerun benchmarks'
    report['benchmark_provenance'][stem] = {'report_sha256': sha(path), 'source_differences': differences,
        'parser_repairs': repairs if core_differences else [],
        'all_measured_artifacts_identical': True, 'artifact_count': len(timed['artifacts_sha256'])}
report['artifacts_sha256'] = {str(p.relative_to(ROOT)): sha(p) for base in [out, 'build/predicate-fixture/native']
                              for name in ('manifest.json', 'expected.marshal', 'methods.ll', 'tumbler_class.so')
                              for p in [ROOT / base / name]}
assert all(sha(ROOT / p) == digest for p, digest in report['source_sha256'].items())
dest = RESULTS / 'graphlient-predicates-regression.json'
dest.write_text(json.dumps(report, indent=2) + '\n')
print(dest)
