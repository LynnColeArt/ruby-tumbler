#!/usr/bin/env python3
"""Audit independent boundary controls and preserve their production evidence."""
import json
import shutil
import statistics
from rails_boundary import ROOT, MODES, OPTIONS, UNITS
from rails_dispatch import digest


def main():
    results = ROOT/'benchmarks/results'
    matrices = [('yjit', 1), ('off', 1), ('yjit', 4)]
    names = [f'rails-boundary-benchmark-{jit}-c{c}.json' for jit, c in matrices]
    extra = ['rails-boundary-semantic-check.json', 'rails-boundary-upstream-test.json', 'rails-boundary-verify-yjit-c1.json']
    reports = [json.loads((results/name).read_text()) for name in names]
    other = {name: json.loads((results/name).read_text()) for name in extra}
    reference = reports[0]
    hashes = {name: digest(ROOT/f'build/rails-boundary/{name}/tumbler_class.so') for name in UNITS}
    contents = set()
    for report in reports+list(other.values()):
        assert report['image'] == reference['image']
        assert report['app'] == reference['app'] and report['lock_sha256'] == digest(ROOT/'experiments/rails/Gemfile.lock')
        assert all(value == digest(ROOT/name) for name, value in report['source_sha256'].items())
        assert {name: a['binary_sha256'] for name, a in report['artifacts'].items()} == hashes
        for mode, (shadow, ordinary) in OPTIONS.items():
            for kind in ('controller', 'tag'):
                manifest = report['artifacts'][f'{kind}-{mode}']['manifest']
                assert manifest['direct_shadow'] == shadow and manifest['ordinary_calls'] == ordinary
                assert manifest['direct_calls'] and manifest['lexical_constants'] and manifest['frame_roots']
                assert manifest['safe_interpolation'] == (kind=='tag')
                assert len(manifest['methods']) == (9 if kind=='controller' else 1)
        if 'samples' in report:
            for sample in report['samples']:
                assert sample['checks'] == 14 and sample['production'] and not sample['test_gems_loaded']
                contents.add(tuple(sorted(sample['content_hashes'].items())))
    assert len(contents) == 1
    rows, comparisons = [], []
    for report, (jit, concurrency) in zip(reports, matrices):
        assert len(report['samples']) == 25
        by_mode = {}
        for mode in MODES:
            subset = [s for s in report['samples'] if s['mode']==mode]
            assert len(subset)==5 and sorted(s['order_position'] for s in subset)==[1,2,3,4,5]
            assert all(s['requests']==500 and s['concurrency']==concurrency and s['offered_rps']==250 and
                       s['yjit']==(jit=='yjit') and len(s['installed'])==(0 if mode=='ruby' else 10) for s in subset)
            med = lambda f: statistics.median(f(s) for s in subset)
            times = [s['cpu_seconds']*1000 for s in subset]
            row = {'jit': jit, 'concurrency': concurrency, 'mode': mode,
                'cpu_ms': statistics.median(times), 'cpu_ms_range': [min(times), max(times)],
                'objects_per_request': med(lambda s:s['allocated_objects']/500),
                'rss_after_gc_mib': med(lambda s:s['after_gc']['rss_kib']/1024),
                'peak_rss_mib': med(lambda s:s['after_burst']['peak_rss_kib']/1024),
                'ruby_object_bytes_after_gc': med(lambda s:s['after_gc']['ruby_object_bytes']),
                'p95_ms': med(lambda s:s['latency_ms']['p95']), 'p99_ms': med(lambda s:s['latency_ms']['p99']),
                'service_p95_ms': med(lambda s:s['service_latency_ms']['p95']),
                'dispatch_lateness_p95_ms': med(lambda s:s['dispatch_lateness_ms']['p95']),
                'gc_count': med(lambda s:s['gc_count']), 'gc_time_ms': med(lambda s:s['gc_time_ms'])}
            if mode != 'ruby':
                shadow, ordinary = OPTIONS[mode.removeprefix('boundary-')]
                expected = {'fused': 27250, 'fallback': 0, 'direct_calls': 109000, 'context_calls': 0,
                    'lexical_calls': 54500, 'root_entries': 27250,
                    'ancestor_arrays': 0 if shadow else 27250, 'shadow_checks': 27250 if shadow else 0,
                    'ordinary_calls': 109000 if ordinary else 0, 'keyword_api_calls': 0 if ordinary else 109000}
                for key, value in expected.items():
                    assert all(s['native_after'][key]-s['native_before'][key]==value for s in subset), (mode,key)
                    row[key+'_per_batch'] = value
                assert all(s['native_before']['active_frames']==s['native_after']['active_frames']==0 for s in subset)
            rows.append(row)
            by_mode[mode] = row
        for mode in MODES[1:]:
            value = by_mode[mode]
            samples_by_repeat = {s['repeat']:s for s in report['samples'] if s['mode']==mode}
            ruby_by_repeat = {s['repeat']:s for s in report['samples'] if s['mode']=='ruby'}
            base_by_repeat = {s['repeat']:s for s in report['samples'] if s['mode']=='boundary-base'}
            paired_ruby = [100*(samples_by_repeat[i]['cpu_seconds']/ruby_by_repeat[i]['cpu_seconds']-1) for i in range(1,6)]
            paired_base = [100*(samples_by_repeat[i]['cpu_seconds']/base_by_repeat[i]['cpu_seconds']-1) for i in range(1,6)]
            comparisons.append({'jit':jit, 'concurrency':concurrency, 'mode':mode,
                'cpu_vs_ruby_pct': 100*(value['cpu_ms']/by_mode['ruby']['cpu_ms']-1),
                'cpu_vs_base_pct': 100*(value['cpu_ms']/by_mode['boundary-base']['cpu_ms']-1),
                'paired_cpu_vs_ruby_pct':paired_ruby, 'paired_cpu_vs_base_pct':paired_base,
                'paired_cpu_vs_ruby_median_pct':statistics.median(paired_ruby),
                'paired_cpu_vs_base_median_pct':statistics.median(paired_base),
                'allocations_vs_ruby_pct': 100*(value['objects_per_request']/by_mode['ruby']['objects_per_request']-1),
                'objects_removed_per_request_vs_base': by_mode['boundary-base']['objects_per_request']-value['objects_per_request']})
    semantics = other['rails-boundary-semantic-check.json']
    for mode in OPTIONS:
        assert semantics['results'][f'tag-{mode}']['checks']==320
        assert len(semantics['results'][f'tag-{mode}']['independently_verified_fallbacks'])==18
    assert sum(r['checks'] for r in semantics['results'].values())==3030
    assert all(value == digest(ROOT/f'build/boundary-tests/{name}/tumbler_class.so') for name,value in semantics['test_artifacts'].items())
    assert other['rails-boundary-upstream-test.json']['summary']=='12 runs, 48 assertions, 0 failures, 0 errors, 0 skips'
    assert len(other['rails-boundary-verify-yjit-c1.json']['samples'])==5
    audit = {'schema_version':1, 'date':'2026-10-04', 'image':reference['image'], 'app':reference['app'], 'host':reference['host'],
        'focused_checks':3030, 'upstream_summary':other['rails-boundary-upstream-test.json']['summary'],
        'production_verify_checks':70, 'timing_samples':75, 'timed_requests':37500, 'benchmark_functionality_checks':1050,
        'rebuilt_binaries_match_measured_hashes':hashes,
        'binary_bytes':{name:artifact['binary_bytes'] for name,artifact in reference['artifacts'].items()},
        'configurations':rows, 'comparisons':comparisons,
        'audit_source_sha256':digest(ROOT/'tools/rails_boundary_audit.py'),
        'raw_evidence_sha256':{name:digest(results/name) for name in names+extra}}
    path = results/'rails-boundary-audit.json'
    path.write_text(json.dumps(audit, indent=2)+'\n')
    for name in names+extra+['rails-boundary-audit.json']:
        shutil.copy2(results/name, ROOT/'docs/results'/name)
    print(json.dumps({'focused_checks':3030, 'configurations':rows, 'comparisons':comparisons,
                     'binary_bytes':audit['binary_bytes']}, indent=2))


if __name__ == '__main__':
    main()
