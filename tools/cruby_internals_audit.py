#!/usr/bin/env python3
"""Verify internals-study evidence and retain the measured, pinned controls."""
import json
import shutil
from rails_milestone import ROOT, container, run
from rails_dispatch import digest
from cruby_internals import REVISION

results = ROOT/'benchmarks/results'
paths = [results/f'cruby-internals-api-{jit}.json' for jit in ('yjit', 'off')]
paths += [results/'cruby-internals-tags.json', results/'cruby-internals-source.json',
          results/'cruby-internals-api-disassembly.txt']
reports = [json.loads(p.read_text()) for p in paths[:4]]
previous = json.loads((ROOT/'docs/results/rails-entry-audit.json').read_text())
base_order = [s['operation'] for s in reports[0]['samples'][0]['samples']]
assert len(base_order) == 11 and len(set(base_order)) == 11
for report in reports[:3]:
    assert report['image'] == previous['image'] and report['revision'] == REVISION
    assert all(value == digest(ROOT/name) for name, value in report['source_sha256'].items())
    assert all(value == digest(ROOT/f'build/cruby-internals/cruby_{name}_probe.so')
               for name, value in report['probe_binary_sha256'].items())
for jit, report in zip(('yjit', 'off'), reports[:2]):
    assert len(report['samples']) == 11
    for i, sample in enumerate(report['samples']):
        assert sample['repeat'] == i+1 and sample['yjit'] == (jit=='yjit')
        assert sample['checks'] == 30 and sample['shadow_checks'] == 6 and sample['replacement_observed']
        assert [s['operation'] for s in sample['samples']] == base_order[i:]+base_order[:i]
        assert all(s['calls'] == 200000 and s['constant_cache_misses'] == 0 for s in sample['samples'])
    assert report['medians']['shadow_array']['objects_per_call'] == 1
    assert report['medians']['shadow']['objects_per_call'] == 0
for mode, sample in zip(('bridge', 'lexical', 'rooted'), reports[2]['samples']):
    assert sample['mode'] == mode and sample['tags'] == 5000 and sample['checks'] == 5004
    assert sample['binary_sha256'] == previous['rebuilt_binaries_match_measured_hashes'][f'tag-{mode}']
    assert sample['diagnostic_only'] and sample['api_counts']['ancestors'] == 5000
    assert sample['native_counters']['fused'] == 5000 and sample['native_counters']['fallback'] == 0
    assert sample['native_counters']['active_frames'] == 0
assert reports[3]['revision'] == REVISION
assert all(data['sha256'] == digest(ROOT/'work/cruby-source'/REVISION/name)
           for name, data in reports[3]['files'].items())
disassembly = paths[-1].read_text()
assert all(f'<{name}>' in disassembly for name in ('rb_funcallv', 'rb_funcallv_kw',
                                                 'rb_funcallv_public', 'rb_funcallv_public_kw', 'rb_mod_ancestors'))
output = run(container(previous['image'])+['ruby', '-rrbconfig', '-rdigest', '-rjson', '-e',
    'puts JSON.generate(ruby: RUBY_DESCRIPTION, llvm: `clang --version`.lines.first.strip, '+
    'library_sha256: Digest::SHA256.file("/usr/local/lib/libruby.so.4.0").hexdigest, '+
    'cflags: RbConfig::CONFIG["CFLAGS"])'], True)
audit = {'date': '2026-10-04', 'image': previous['image'], 'revision': REVISION,
    'runtime': json.loads(output.stdout), 'cpu_pinned': False,
    'api_processes': 22, 'api_calls_per_operation_per_jit': 2200000,
    'api_checks': sum(s['checks'] for r in reports[:2] for s in r['samples']),
    'tag_checks': sum(s['checks'] for s in reports[2]['samples']), 'untimed_tags': 15000,
    'existing_production_binaries_unchanged': True, 'new_http_performance_measurement': False,
    'audit_source_sha256': digest(ROOT/'tools/cruby_internals_audit.py'),
    'evidence_sha256': {p.name: digest(p) for p in paths},
    'findings': {
        'warm_constant_cache_misses': 0,
        'ancestry_arrays_per_real_fused_tag': 1,
        'shadow_predicate_speedup_yjit': reports[0]['medians']['shadow_array']['cpu_ms_per_200000'] / reports[0]['medians']['shadow']['cpu_ms_per_200000'],
        'shadow_predicate_speedup_off': reports[1]['medians']['shadow_array']['cpu_ms_per_200000'] / reports[1]['medians']['shadow']['cpu_ms_per_200000'],
        'guarded_public_cpu_reduction_yjit_pct': 100*(1-reports[0]['medians']['guarded_public']['cpu_ms_per_200000']/reports[0]['medians']['guarded_public_kw']['cpu_ms_per_200000']),
        'guarded_public_cpu_reduction_off_pct': 100*(1-reports[1]['medians']['guarded_public']['cpu_ms_per_200000']/reports[1]['medians']['guarded_public_kw']['cpu_ms_per_200000'])}}
path = results/'cruby-internals-audit.json'
path.write_text(json.dumps(audit, indent=2)+'\n')
for source in paths+[path]:
    shutil.copy2(source, ROOT/'docs/results'/source.name)
print(json.dumps(audit, indent=2))
