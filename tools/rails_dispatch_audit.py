#!/usr/bin/env python3
"""Audit dispatch measurements against current sources/binaries and save evidence."""
import json
import shutil
import statistics

from rails_dispatch import ROOT, UNITS, MODES, digest


def main():
    results = ROOT/'benchmarks/results'
    reports = [json.loads((results/f'rails-dispatch-benchmark-{jit}-c{concurrency}.json').read_text())
               for jit, concurrency in [('yjit', 1), ('off', 1), ('yjit', 4)]]
    verify = json.loads((results/'rails-dispatch-verify-yjit-c1.json').read_text())
    reference = reports[0]
    expected_hashes = {name: digest(ROOT/'build/rails-dispatch'/name/'tumbler_class.so') for name in UNITS}
    source_paths = {'probe_sha256': 'experiments/rails/production.rb', 'loader_sha256': 'compiler/class_loader.rb',
                    'compiler_sha256': 'compiler/class_methods.rb', 'runtime_sha256': 'runtime/class_methods.c'}
    content = set()
    rows = []
    samples = []
    for report in reports + [verify]:
        assert report['image'] == reference['image']
        assert report['app'] == reference['app'] and report['lock_sha256'] == digest(ROOT/'experiments/rails/Gemfile.lock')
        assert all(report[field] == digest(ROOT/path) for field, path in source_paths.items())
        assert {n: a['binary_sha256'] for n, a in report['artifacts'].items()} == expected_hashes
        assert all(s['checks'] == 14 and s['production'] and not s['test_gems_loaded'] for s in report['samples'])
        content.update(tuple(sorted(s['content_hashes'].items())) for s in report['samples'])
    assert len(content) == 1
    assert len(verify['samples']) == 4
    isolation_rows = []
    for jit in ('yjit', 'off'):
        isolation = json.loads((results/f'rails-dispatch-isolate-{jit}-c1.json').read_text())
        assert isolation['image'] == reference['image']
        assert isolation['probe_sha256'] == digest(ROOT/'experiments/class_dispatch.rb')
        assert isolation['compiler_sha256'] == digest(ROOT/'compiler/class_methods.rb')
        assert isolation['runtime_sha256'] == digest(ROOT/'runtime/class_methods.c')
        assert len(isolation['samples']) == 9
        for name, artifact in isolation['artifacts'].items():
            assert artifact['binary_sha256'] == digest(ROOT/'build/dispatch-tests'/name/'tumbler_class.so')
        for mode in ('ruby', 'context', 'direct'):
            subset = [s for s in isolation['samples'] if s['mode'] == mode]
            assert len(subset) == 3 and sorted(s['order_position'] for s in subset) == [1, 2, 3]
            assert all(s['yjit'] == (jit == 'yjit') for s in subset)
            for name in ('explicit', 'implicit', 'literal_self', 'keyword', 'zero', 'nesting'):
                method_samples = [m for s in subset for m in s['samples'] if m['method'] == name]
                assert len(method_samples) == 3
                expected_crefs = 10000 if name == 'nesting' and mode != 'ruby' else 5000 if mode == 'context' else 0
                assert all(m['calls'] == 100000 and m['imemo_snapshot_calls'] == 5000 and
                           m['retained_imemo_delta'].get('imemo_cref', 0) == expected_crefs for m in method_samples)
                isolation_rows.append({'jit': jit, 'mode': mode, 'method': name,
                    'objects_per_call': statistics.median(m['allocated_objects']/m['calls'] for m in method_samples),
                    'cpu_ms_per_100000': statistics.median(m['cpu_seconds']*1000 for m in method_samples),
                    'imemo_crefs_per_5000': expected_crefs})
    median = statistics.median
    for report, (jit, concurrency) in zip(reports, [('yjit', 1), ('off', 1), ('yjit', 4)]):
        assert len(report['samples']) == 16
        for mode in MODES:
            subset = [s for s in report['samples'] if s['mode'] == mode]
            assert len(subset) == 4 and sorted(s['order_position'] for s in subset) == [1, 2, 3, 4]
            assert all(s['requests'] == 500 and s['offered_rps'] == 250 and s['concurrency'] == concurrency and
                       s['yjit'] == (jit == 'yjit') and len(s['installed']) == (0 if mode == 'ruby' else 10) for s in subset)
            row = {'jit': jit, 'concurrency': concurrency, 'mode': mode,
                   'cpu_ms': median(s['cpu_seconds']*1000 for s in subset),
                   'cpu_ms_range': [min(s['cpu_seconds']*1000 for s in subset), max(s['cpu_seconds']*1000 for s in subset)],
                   'objects_per_request': median(s['allocated_objects']/500 for s in subset),
                   'rss_before_mib': median(s['before']['rss_kib']/1024 for s in subset),
                   'rss_after_gc_mib': median(s['after_gc']['rss_kib']/1024 for s in subset),
                   'peak_rss_mib': median(s['after_burst']['peak_rss_kib']/1024 for s in subset),
                   'ruby_object_bytes_after_gc': median(s['after_gc']['ruby_object_bytes'] for s in subset),
                   'p95_ms': median(s['latency_ms']['p95'] for s in subset),
                   'p99_ms': median(s['latency_ms']['p99'] for s in subset),
                   'service_p95_ms': median(s['service_latency_ms']['p95'] for s in subset),
                   'dispatch_lateness_p95_ms': median(s['dispatch_lateness_ms']['p95'] for s in subset),
                   'gc_count': median(s['gc_count'] for s in subset), 'gc_time_ms': median(s['gc_time_ms'] for s in subset)}
            if mode != 'ruby':
                for key in ('direct_calls', 'context_calls', 'fused', 'fallback'):
                    counts = [s['native_after'][key] - s['native_before'][key] for s in subset]
                    assert len(set(counts)) == 1
                    row[key+'_per_batch'] = counts[0]
                assert row['fallback_per_batch'] == 0
                assert row['fused_per_batch'] == (0 if mode == 'direct' else 27250)
                assert (row['direct_calls_per_batch'] > 0) == (mode != 'context')
            rows.append(row)
        samples.extend(report['samples'])
    semantics = json.loads((results/'rails-dispatch-semantics.json').read_text())
    prior = json.loads((results/'rails-class-semantics.json').read_text())
    assert semantics['image'] == prior['image'] == reference['image']
    assert semantics['fixture_sha256'] == digest(ROOT/'tests/class_dispatch_fixture.rb')
    assert semantics['verify_sha256'] == digest(ROOT/'tests/class_dispatch_verify.rb')
    assert sum(s['checks'] for s in prior['results'].values()) == 506
    assert sum(s['checks'] for s in semantics['results'].values()) == 134
    upstream = json.loads((results/'rails-dispatch-upstream.json').read_text())
    assert upstream['image'] == reference['image']
    assert upstream['summary'] == '12 runs, 48 assertions, 0 failures, 0 errors, 0 skips'
    assert upstream['binary_sha256'] == {name: expected_hashes[name] for name in ('controller-direct', 'tag-fused-direct')}
    assert digest(ROOT/'build/rails-class/controller/tumbler_class.so') == expected_hashes['controller-direct']
    assert digest(ROOT/'build/rails-class/tag-fused/tumbler_class.so') == expected_hashes['tag-fused-direct']
    files = ['compiler/class_methods.rb', 'compiler/class_loader.rb', 'runtime/class_methods.c',
             'tools/rails_dispatch.py', 'tools/rails_dispatch_audit.py', 'experiments/class_dispatch.rb',
             'experiments/rails/production.rb', 'experiments/rails/compiled_test_boot.rb',
             'tests/class_dispatch_fixture.rb', 'tests/class_dispatch_verify.rb',
             'tests/class_verify.rb', 'tests/rails_tag_verify.rb', 'tests/rails_lookup_verify.rb']
    audit = {'schema_version': 1, 'date': '2026-10-03', 'image': reference['image'],
             'app': reference['app'], 'app_patches': [], 'host': reference['host'],
             'toolchain': {'ruby': '4.0.7', 'prism': '1.8.1', 'llvm': '22.1.3', 'clang': '22.1.3',
                           'rails': '8.1.2', 'sqlite': '2.9.0', 'puma': '7.1.0'},
             'timing_samples': len(samples), 'timed_requests': sum(s['requests'] for s in samples),
             'focused_checks': 640, 'upstream_summary': upstream['summary'],
             'production_verify_checks': 56, 'benchmark_functionality_checks': sum(s['checks'] for s in samples),
             'content_hashes': samples[0]['content_hashes'], 'rebuilt_binaries_match_measured_hashes': expected_hashes,
             'source_sha256': {name: digest(ROOT/name) for name in files},
             'binary_bytes': {name: artifact['binary_bytes'] for name, artifact in reference['artifacts'].items()},
             'configurations': rows, 'isolation': isolation_rows}
    path = results/'rails-dispatch-audit.json'
    path.write_text(json.dumps(audit, indent=2)+'\n')
    selected = ['rails-dispatch-audit.json', 'rails-dispatch-semantics.json', 'rails-dispatch-upstream.json',
                'rails-dispatch-verify-yjit-c1.json', 'rails-dispatch-isolate-yjit-c1.json', 'rails-dispatch-isolate-off-c1.json']
    selected += [f'rails-dispatch-benchmark-{jit}-c{c}.json' for jit, c in [('yjit', 1), ('off', 1), ('yjit', 4)]]
    for name in selected:
        shutil.copy2(results/name, ROOT/'docs/results'/name)
    shutil.copy2(results/'rails-class-semantics.json', ROOT/'docs/results/rails-dispatch-class-semantics.json')
    print(json.dumps(audit, indent=2))


if __name__ == '__main__':
    main()
