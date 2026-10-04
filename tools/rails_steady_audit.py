#!/usr/bin/env python3
"""Audit pinned measurements, semantic provenance and separate route profiles."""
import json
import shutil
import statistics
from pathlib import Path
from rails_steady import ROOT, MODES, UNITS, MEASURED_SOURCES
from rails_dispatch import digest

CONFIGS = [('yjit', 1), ('off', 1), ('yjit', 4)]


def affinity(snapshot, cpu):
    assert snapshot['cpu'] == cpu and snapshot['tasks']
    assert all(t['allowed'] == str(cpu) for t in snapshot['tasks'].values())


def native(sample):
    if sample['mode'] == 'ruby':
        assert not sample['native_before'] and not sample['native_after']
        return
    count = sample['requests']
    tags = {'mix': 109*count//2, 'index': 104*count, 'detail': 5*count}[sample['route']]
    assert sample['route'] != 'mix' or count % 2 == 0
    combined = sample['mode'] == 'boundary-combined'
    expected = {'fused': tags, 'fallback': 0, 'direct_calls': 4*tags, 'context_calls': 0,
        'lexical_calls': 2*tags, 'root_entries': tags,
        'ancestor_arrays': 0 if combined else tags, 'shadow_checks': tags if combined else 0,
        'ordinary_calls': 4*tags if combined else 0, 'keyword_api_calls': 0 if combined else 4*tags}
    for key, value in expected.items():
        assert sample['native_after'][key]-sample['native_before'][key] == value, (sample['mode'], key, value)
    assert sample['native_before']['active_frames'] == sample['native_after']['active_frames'] == 0


def component(frame):
    name, file = frame['name'], frame['file'] or ''
    if name in ('(marking)', '(sweeping)', '(garbage collection)'):
        return 'GC'
    if name.endswith('#content_tag_string'):
        return 'selected tag body'
    if file.startswith('/tmp/store/'):
        return 'application views' if '/views/' in file else 'application other'
    for gem in ('actionview', 'activerecord', 'activesupport', 'actionpack', 'puma', 'rack', 'propshaft', 'sqlite3'):
        if f'/gems/{gem}-' in file:
            return gem
    if file == '<cfunc>':
        return 'Ruby/native functions'
    return 'other Ruby/library'


def summarize_profile(sample):
    p = sample['profile']
    assert p['mode'] in ('cpu', 'object') and p['interval'] == 1000 and p['samples'] > 0
    assert sample['profiler_version'] == '0.2.28'
    frames = p['frames']
    assert len({f['id'] for f in frames}) == len(frames)
    # Exclusive self samples can be added; inclusive totals cannot.
    groups = {}
    for f in frames:
        label = component(f)
        groups[label] = groups.get(label, 0)+f['samples']
    return {'mode': sample['mode'], 'route': sample['route'], 'profile_kind': p['mode'],
        'requests': sample['requests'], 'samples': p['samples'], 'gc_samples': p['gc_samples'],
        'missed_samples': p['missed_samples'], 'frame_count': len(frames), 'self_sample_sum': sum(groups.values()),
        'groups': [{'component': k, 'self_samples': v, 'share_pct': 100*v/p['samples']}
                   for k, v in sorted(groups.items(), key=lambda pair: pair[1], reverse=True)],
        'top_self_frames': [{**{k:f.get(k) for k in ('name', 'file', 'line', 'samples', 'total_samples')},
                             'self_share_pct': 100*f['samples']/p['samples']}
                            for f in sorted(frames, key=lambda f:f['samples'], reverse=True)[:25]],
        'tag_frames': [{k:f.get(k) for k in ('name', 'file', 'samples', 'total_samples')}
                       for f in frames if 'content_tag_string' in f['name']],
        'focus_frames': [{**{k:f.get(k) for k in ('name','file','samples','total_samples')},
                          'self_share_pct':100*f['samples']/p['samples'],
                          'inclusive_share_pct':100*f['total_samples']/p['samples']}
                         for f in frames if f['name'] in {
                             'File.file?', 'ActionDispatch::FileHandler#find_file',
                             'ActionDispatch::FileHandler#attempt', 'ActionView::Helpers::UrlHelper#link_to',
                             'ActionView::Helpers::TagHelper#content_tag',
                             'ActionView::Helpers::TagHelper::TagBuilder#content_tag_string',
                             'SQLite3::Statement#step', 'ActiveModel::LazyAttributeSet#initialize'}],
        'cpu_sample_loss_pct': 100*p['missed_samples']/(p['samples']+p['missed_samples']) if p['mode']=='cpu' else None}


def main():
    base = ROOT/'benchmarks/results'
    names = [f'rails-steady-benchmark-{jit}-c{c}.json' for jit, c in CONFIGS]
    extra = ['rails-steady-verify-yjit-c1.json', 'rails-steady-profile-yjit-c1.json']
    static_name = 'rails-steady-static-lookup.json'
    default_name = 'rails-steady-default-verify.json'
    reports = {name:json.loads((base/name).read_text()) for name in names+extra}
    reference = reports[names[0]]
    binaries = {name:digest(ROOT/f'build/rails-boundary/{name}/tumbler_class.so') for name in UNITS}
    sources = {name:digest(ROOT/name) for name in MEASURED_SOURCES}
    contents = set()
    for report in reports.values():
        assert report['complete'] and report['image'] == reference['image']
        assert report['binary_sha256'] == binaries and report['source_sha256'] == sources
        assert report['prepared_sha256'] == reference['prepared_sha256'] and report['metadata_sha256'] == reference['metadata_sha256']
        assert set(report['prepared_sha256']) == {str(p.relative_to(ROOT)) for p in (ROOT/'work/rails-production').rglob('*') if p.is_file()}
        assert all(value == digest(ROOT/name) for name, value in {**report['prepared_sha256'], **report['metadata_sha256']}.items())
        assert report['app'] == reference['app'] and report['lock_sha256'] == digest(ROOT/'experiments/rails/Gemfile.lock')
        assert report['host']['cpu_pinned'] and not report['host']['exclusive_cores']
        assert report['host']['placement'] == reference['host']['placement']
        for s in report['samples']:
            assert s['production'] and s['checks'] == 14 and not s['test_gems_loaded']
            assert len(s['installed']) == (0 if s['mode'] == 'ruby' else 10)
            assert s['requests'] == report['measurement']['requests']
            assert s['warmup_requests'] == report['measurement']['warmup_requests']
            assert s['offered_rps'] == report['measurement']['offered_rps']
            assert s['diagnostic_only'] == (report['action'] == 'profile') == s['profiler_loaded']
            server, client = (p['cpu'] for p in report['host']['placement'])
            for phase in ('before', 'after'):
                affinity(s[f'server_affinity_{phase}'], server)
                affinity(s[f'client_affinity_{phase}'], client)
            assert len(s['client_worker_affinity']) == s['concurrency']
            for snap in s['client_worker_affinity']:
                affinity(snap, client)
            native(s)
            contents.add(tuple(sorted(s['content_hashes'].items())))
    assert len(contents) == 1
    # Prior semantic results remain applicable to unchanged compiler/runtime and binaries.
    prior = json.loads((ROOT/'docs/results/rails-boundary-semantic-check.json').read_text())
    excluded = {'experiments/rails/production.rb'}
    assert all(value == digest(ROOT/name) for name, value in prior['source_sha256'].items() if name not in excluded)
    assert sum(r['checks'] for r in prior['results'].values()) == 3030
    assert all(value == digest(ROOT/f'build/boundary-tests/{name}/tumbler_class.so') for name, value in prior['test_artifacts'].items())
    prior_audit = json.loads((ROOT/'docs/results/rails-boundary-audit.json').read_text())
    assert all(value == prior_audit['rebuilt_binaries_match_measured_hashes'][name] for name, value in binaries.items())
    assert all(json.loads((ROOT/f'build/rails-boundary/{name}/manifest.json').read_text()) == prior['artifacts'][name]['manifest'] for name in UNITS)
    assert all(r['semantic_provenance']['audit_sha256'] == digest(ROOT/'docs/results/rails-boundary-audit.json') for r in reports.values())
    rows, comparisons = [], []
    for filename, (jit, c) in zip(names, CONFIGS):
        report = reports[filename]
        assert len(report['samples']) == 9
        assert report['measurement'] == {'requests':5000, 'warmup_requests':2000, 'offered_rps':250, 'products':100}
        by_mode = {}
        for mode in MODES:
            subset = [s for s in report['samples'] if s['mode'] == mode]
            assert len(subset) == 3 and sorted(s['order_position'] for s in subset) == [1,2,3]
            assert all(s['yjit'] == (jit == 'yjit') and s['concurrency'] == c and s['route'] == 'mix' for s in subset)
            med = lambda fn:statistics.median(fn(s) for s in subset)
            cpu = [s['cpu_seconds']*1000 for s in subset]
            row = {'jit':jit, 'concurrency':c, 'mode':mode, 'cpu_ms':statistics.median(cpu),
                'cpu_ms_range':[min(cpu),max(cpu)], 'objects_per_request':med(lambda s:s['allocated_objects']/s['requests']),
                'rss_after_gc_mib':med(lambda s:s['after_gc']['rss_kib']/1024),
                'peak_rss_mib':med(lambda s:s['after_burst']['peak_rss_kib']/1024),
                'ruby_object_bytes_after_gc':med(lambda s:s['after_gc']['ruby_object_bytes']),
                'p95_ms':med(lambda s:s['latency_ms']['p95']), 'p99_ms':med(lambda s:s['latency_ms']['p99']),
                'service_p95_ms':med(lambda s:s['service_latency_ms']['p95']),
                'lateness_p95_ms':med(lambda s:s['dispatch_lateness_ms']['p95']),
                'wall_seconds':med(lambda s:s['wall_seconds']), 'gc_count':med(lambda s:s['gc_count']),
                'gc_time_ms':med(lambda s:s['gc_time_ms']),
                'host_load_1m_range': [min(float(s[f'server_affinity_{phase}']['loadavg'].split()[0]) for s in subset for phase in ('before','after')),
                                       max(float(s[f'server_affinity_{phase}']['loadavg'].split()[0]) for s in subset for phase in ('before','after'))],
                'server_frequency_khz_range': [min(s[f'server_affinity_{phase}']['frequency_khz'] for s in subset for phase in ('before','after')),
                                              max(s[f'server_affinity_{phase}']['frequency_khz'] for s in subset for phase in ('before','after'))]}
            rows.append(row)
            by_mode[mode] = row
        for mode in MODES[1:]:
            samples = {s['repeat']:s for s in report['samples'] if s['mode']==mode}
            ruby = {s['repeat']:s for s in report['samples'] if s['mode']=='ruby'}
            control = {s['repeat']:s for s in report['samples'] if s['mode']=='boundary-base'}
            paired = [100*(samples[i]['cpu_seconds']/ruby[i]['cpu_seconds']-1) for i in range(1,4)]
            paired_base = [100*(samples[i]['cpu_seconds']/control[i]['cpu_seconds']-1) for i in range(1,4)]
            comparisons.append({'jit':jit,'concurrency':c,'mode':mode,
                'cpu_vs_ruby_pct':100*(by_mode[mode]['cpu_ms']/by_mode['ruby']['cpu_ms']-1),
                'cpu_vs_base_pct':100*(by_mode[mode]['cpu_ms']/by_mode['boundary-base']['cpu_ms']-1),
                'paired_cpu_vs_ruby_pct':paired, 'paired_cpu_vs_ruby_median_pct':statistics.median(paired),
                'paired_cpu_vs_base_pct':paired_base, 'paired_cpu_vs_base_median_pct':statistics.median(paired_base),
                'allocations_vs_ruby_pct':100*(by_mode[mode]['objects_per_request']/by_mode['ruby']['objects_per_request']-1),
                'objects_removed_per_request_vs_base':by_mode['boundary-base']['objects_per_request']-by_mode[mode]['objects_per_request']})
    profiles = reports[extra[1]]['samples']
    assert len(profiles) == 8
    assert {(s['mode'],s['route'],s['profile']['mode']) for s in profiles} == {
        (m,r,k) for m in ('ruby','boundary-combined') for r in ('index','detail') for k in ('cpu','object')}
    assert all(s['requests']==2000 and s['warmup_requests']==2000 and s['yjit'] and s['concurrency']==1 for s in profiles)
    assert all(s['profile_sampling']=='postponed CPU jobs; allocation tracepoint' for s in profiles)
    verify = reports[extra[0]]['samples']
    assert len(verify) == 3 and {s['mode'] for s in verify} == set(MODES)
    static = json.loads((base/static_name).read_text())
    assert static['image'] == reference['image'] and static['checks'] == 8 and static['diagnostic_only']
    assert static['probe_sha256'] == digest(ROOT/'experiments/rails/static_lookup_probe.rb')
    assert static['runner_sha256'] == digest(ROOT/'tools/rails_static_lookup.py')
    assert all(static['results'][p]['file_checks']==9 and static['results'][p]['found'] is None for p in ('/products','/products/1'))
    assert static['results']['/icon.png']['file_checks']==1 and static['results']['/icon.png']['found']
    defaults = json.loads((base/default_name).read_text())
    assert defaults['image'] == reference['image'] and defaults['source_sha256'] == sources
    assert {s['mode'] for s in defaults['samples']} == {'ruby','boundary-combined'} and len(defaults['samples']) == 2
    for s in defaults['samples']:
        assert s['checks']==14 and s['requests']==20 and s['warmup_requests']==200 and s['offered_rps']==250
        assert s['production'] and s['yjit'] and not s['test_gems_loaded'] and not s['profiler_loaded'] and not s['diagnostic_only']
        assert not s['client_worker_affinity']
        assert all(s[f'{side}_affinity_{phase}'] is None for side in ('server','client') for phase in ('before','after'))
        assert tuple(sorted(s['content_hashes'].items())) in contents
        native(s)
    audit = {'schema_version':1, 'date':'2026-10-04', 'image':reference['image'], 'host':reference['host'],
        'app':reference['app'], 'semantic_provenance':reference['semantic_provenance'],
        'timing_samples':27, 'timed_requests':135000, 'timing_warmup_requests':54000,
        'timing_functionality_checks':378, 'smoke_functionality_checks':42,
        'profile_requests':16000, 'profile_warmup_requests':16000, 'profile_functionality_checks':112,
        'configurations':rows, 'comparisons':comparisons,
        'profile_summaries':[summarize_profile(s) for s in profiles],
        'static_lookup_checks':8, 'static_lookup':static,
        'legacy_default_functionality_checks':28,
        'source_sha256':sources,'binary_sha256':binaries,'audit_source_sha256':digest(ROOT/'tools/rails_steady_audit.py'),
        'prepared_sha256':reference['prepared_sha256'], 'metadata_sha256':reference['metadata_sha256'],
        'raw_evidence_sha256':{name:digest(base/name) for name in names+extra+[static_name,default_name]}}
    out = base/'rails-steady-audit.json'
    out.write_text(json.dumps(audit, indent=2)+'\n')
    for name in names+extra+[static_name,default_name,out.name]:
        shutil.copy2(base/name, ROOT/'docs/results'/name)
    print(json.dumps({'configurations':rows,'comparisons':comparisons}, indent=2))


if __name__ == '__main__':
    main()
