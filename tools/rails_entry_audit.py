#!/usr/bin/env python3
"""Validate the entry experiment, retain raw controls, and summarize medians."""
import json
import re
import shutil
import statistics
from rails_entry import ROOT, MODES, OPTIONS, UNITS
from rails_dispatch import digest


def main():
    results = ROOT/'benchmarks/results'
    names = [f'rails-entry-benchmark-{jit}-c{c}.json' for jit, c in [('yjit', 1), ('off', 1), ('yjit', 4)]]
    reports = [json.loads((results/name).read_text()) for name in names]
    reference = reports[0]
    expected = {name: digest(ROOT/'build/rails-entry'/name/'tumbler_class.so') for name in UNITS}
    content = set()
    verify_name = 'rails-entry-verify-yjit-c1.json'
    semantics_name = 'rails-entry-semantic-check.json'
    upstream_name = 'rails-entry-upstream-test.json'
    isolate_names = [f'rails-entry-isolate-{jit}-c1.json' for jit in ('yjit', 'off')]
    for report in reports+[json.loads((results/name).read_text()) for name in [verify_name, semantics_name, upstream_name]+isolate_names]:
        assert report['image'] == reference['image']
        assert report['app'] == reference['app'] and report['lock_sha256'] == digest(ROOT/'experiments/rails/Gemfile.lock')
        assert all(value == digest(ROOT/path) for path, value in report['source_sha256'].items())
        for name, artifact in report['artifacts'].items():
            base = ROOT/'build/entry-tests' if name.startswith('constants-') else ROOT/'build/rails-entry'
            assert artifact['binary_sha256'] == digest(base/name/'tumbler_class.so')
        if 'samples' in report and 'content_hashes' in report['samples'][0]:
            assert all(s['checks']==14 and s['production'] and not s['test_gems_loaded'] for s in report['samples'])
            content.update(tuple(sorted(s['content_hashes'].items())) for s in report['samples'])
    assert len(content) == 1
    rows = []
    for report, (jit, concurrency) in zip(reports, [('yjit', 1), ('off', 1), ('yjit', 4)]):
        assert len(report['samples']) == 16
        for mode in MODES:
            subset = [s for s in report['samples'] if s['mode'] == mode]
            assert len(subset)==4 and sorted(s['order_position'] for s in subset)==[1,2,3,4]
            assert all(s['requests']==500 and s['concurrency']==concurrency and s['offered_rps']==250 and
                       s['yjit']==(jit=='yjit') and len(s['installed'])==(0 if mode=='ruby' else 10) for s in subset)
            med = lambda f: statistics.median(f(s) for s in subset)
            row = {'jit':jit, 'concurrency':concurrency, 'mode':mode,
                'cpu_ms': med(lambda s:s['cpu_seconds']*1000),
                'cpu_ms_range':[min(s['cpu_seconds']*1000 for s in subset),max(s['cpu_seconds']*1000 for s in subset)],
                'objects_per_request':med(lambda s:s['allocated_objects']/500),
                'rss_after_gc_mib':med(lambda s:s['after_gc']['rss_kib']/1024),
                'peak_rss_mib':med(lambda s:s['after_burst']['peak_rss_kib']/1024),
                'ruby_object_bytes_after_gc':med(lambda s:s['after_gc']['ruby_object_bytes']),
                'p95_ms':med(lambda s:s['latency_ms']['p95']), 'p99_ms':med(lambda s:s['latency_ms']['p99']),
                'service_p95_ms':med(lambda s:s['service_latency_ms']['p95']),
                'dispatch_lateness_p95_ms':med(lambda s:s['dispatch_lateness_ms']['p95']),
                'gc_count':med(lambda s:s['gc_count']), 'gc_time_ms':med(lambda s:s['gc_time_ms'])}
            if mode != 'ruby':
                lexical, rooted = OPTIONS[mode]
                for kind in ('controller', 'tag'):
                    manifest = report['artifacts'][f'{kind}-{mode}']['manifest']
                    assert manifest['lexical_constants']==lexical and manifest['frame_roots']==rooted and manifest['direct_calls']
                for key, number in {'fused':27250, 'fallback':0, 'direct_calls':109000,
                                    'context_calls':0 if lexical else 54500, 'lexical_calls':54500 if lexical else 0,
                                    'root_entries':27250 if rooted else 0}.items():
                    assert all(s['native_after'][key]-s['native_before'][key]==number for s in subset)
                    row[key+'_per_batch'] = number
                assert all(s['native_before']['active_frames']==s['native_after']['active_frames']==0 for s in subset)
            rows.append(row)
    semantics = json.loads((results/semantics_name).read_text())
    assert sum(r['checks'] for r in semantics['results'].values()) == 2243
    upstream = json.loads((results/upstream_name).read_text())
    assert upstream['summary']=='12 runs, 48 assertions, 0 failures, 0 errors, 0 skips'
    probe = json.loads((results/'rails-entry-root-probe.json').read_text())
    assert probe['image']==reference['image'] and probe['verify_sha256']==digest(ROOT/'tests/class_roots_verify.rb')
    assert probe['probe_sha256']==digest(ROOT/'experiments/root_mark_probe.c')
    assert probe['results']['rooted']['probe']['native_mark_calls']>0 and probe['results']['lexical']['probe']['native_mark_calls']==0
    for mode, result in probe['results'].items():
        assert result['binary_sha256']==digest(ROOT/f'build/entry-tests/roots-{mode}/tumbler_class.so')
    isolation = []
    for name, jit in zip(isolate_names, ('yjit','off')):
        report = json.loads((results/name).read_text())
        assert len(report['samples'])==16
        for mode in MODES:
            subset=[s for s in report['samples'] if s['mode']==mode]
            assert len(subset)==4 and sorted(s['order_position'] for s in subset)==[1,2,3,4]
            assert all(s['yjit']==(jit=='yjit') for s in subset)
            for method in ('literal','own','inherited','outer','qualified','rooted','repeated'):
                a=[m for s in subset for m in s['samples'] if m['method']==method]
                crefs = (10000 if method=='repeated' else 0 if method=='literal' else 5000) if mode=='bridge' else 0
                assert len(a)==4 and all(m['calls']==100000 and m['retained_imemo_delta'].get('imemo_cref',0)==crefs for m in a)
                isolation.append({'jit':jit,'mode':mode,'method':method,
                    'objects_per_call':statistics.median(m['allocated_objects']/100000 for m in a),
                    'cpu_ms':statistics.median(m['cpu_seconds']*1000 for m in a),'crefs_per_5000':crefs})
    slots = re.findall(r'struct tumbler_frame frame = \{slots, (\d+), 0', (ROOT/'build/rails-entry/tag-lexical/runtime.c').read_text())
    assert slots==['16']
    disassembly=(results/'rails-entry-root-api-disassembly.txt').read_text()
    assert 'ruby_xmalloc@plt' in disassembly and 'ruby_xfree@plt' in disassembly
    archived = json.loads((results/'rails-entry-benchmark-yjit-c4-first.json').read_text())
    assert {n:a['binary_sha256'] for n,a in archived['artifacts'].items()}==expected
    assert len(archived['samples'])==16 and all(s['content_hashes']==reports[0]['samples'][0]['content_hashes'] and
        s['checks']==14 and s['production'] and not s['test_gems_loaded'] for s in archived['samples'])
    audit={'schema_version':1,'date':'2026-10-03','image':reference['image'],'app':reference['app'],'host':reference['host'],
        'focused_checks':2243,'root_probe_checks':sum(v['test']['checks'] for v in probe['results'].values()),
        'timing_samples':48,'timed_requests':24000,'retained_extra_samples':16,'retained_extra_requests':8000,
        'retained_extra_reason':'The diagnostic action was briefly added to the CLI during this matrix; HTTP measurement logic/native binaries were unchanged. CLI was restored, the matrix rerun, and the first result retained.',
        'upstream_summary':upstream['summary'],'production_verify_checks':56,'benchmark_functionality_checks':672,
        'rebuilt_binaries_match_measured_hashes':expected,
        'binary_bytes':{n:a['binary_bytes'] for n,a in reference['artifacts'].items()},
        'tag_root_slots':16,'tag_root_registration_pairs_removed_per_batch':436000,
        'native_gc_mark_probe':probe['results']['rooted']['probe'],
        'source_sha256':{str(p.relative_to(ROOT)):digest(p) for p in [ROOT/'tools/rails_entry_audit.py', ROOT/'tools/root_probe.py']+
                         list((ROOT/'tests').glob('class_*verify.rb'))+[ROOT/'tests/rails_tag_verify.rb',ROOT/'tests/rails_lookup_verify.rb']},
        'configurations':rows,'isolation':isolation}
    path=results/'rails-entry-audit.json'
    path.write_text(json.dumps(audit,indent=2)+'\n')
    for file in names+[verify_name, semantics_name, upstream_name]+isolate_names+['rails-entry-audit.json','rails-entry-root-probe.json',
            'rails-entry-root-api-disassembly.txt','rails-entry-benchmark-yjit-c4-first.json']:
        shutil.copy2(results/file,ROOT/'docs/results'/file)
    print(json.dumps({'focused_checks':2243,'configurations':rows,'binary_bytes':audit['binary_bytes'],
                      'mark_probe':audit['native_gc_mark_probe']},indent=2))


if __name__=='__main__':
    main()
