#!/usr/bin/env python3
"""Archive completed prefix experiments after checking provenance and controls."""
import json
import shutil
from semantic import digest
from rails_milestone import ROOT


def main():
    names = ['template-cost-probe.json', 'template-ruby-prefix-probe.json',
             'template-prefix-cost-profile-cpu-yjit-c1.json', 'template-prefix-shared-verify.json',
             'template-ruby-prefix-upstream-yjit-c1.json']
    names += [f'template-ruby-prefix-{action}-{jit}-c1.json'
              for action in ('verify', 'regression', 'benchmark') for jit in ('yjit', 'off')]
    names += ['template-ruby-prefix-verify-yjit-c4.json']
    reports = {name: json.loads((ROOT/'benchmarks/results'/name).read_text()) for name in names}
    images = {r['image'] for r in reports.values()}
    assert len(images) == 1
    hash_checks = 0
    for name, report in reports.items():
        assert report.get('complete', True)
        for field in ('source_sha256', 'prepared_sha256', 'artifact_sha256'):
            for path, expected in report.get(field, {}).items():
                assert digest(ROOT/path) == expected, (name, field, path)
                hash_checks += 1
        for sample in report.get('samples', []):
            assert sample['checks'] == 14 and sample['production'] and not sample['test_gems_loaded']
            diagnostic = 'profile' in name
            assert sample['diagnostic_only'] == diagnostic and sample['profiler_loaded'] == diagnostic
        samples = report.get('samples', [])
        if samples:
            assert len({tuple(sorted(s['content_hashes'].items())) for s in samples}) == 1
    shared = reports['template-prefix-shared-verify.json']
    for unit, files in shared['artifacts'].items():
        for file, expected in files.items():
            assert digest(ROOT/shared['build_root']/unit/file) == expected
            hash_checks += 1
    for label, root, bridges in [('template-cost', 'build/template-cost', 6),
                                  ('template-ruby-prefix', 'build/template-ruby-prefix', 0)]:
        probe = reports[label+'-probe.json']
        assert probe['diagnostic_only'] and probe['affinity'] == '4' and probe['active_frames'] == 0
        assert probe['stats']['probe_bridge_count'] == probe['iterations'] * bridges
        assert probe['stats']['probe_producer_count'] == probe['iterations']
        for file, expected in probe['generated_input_sha256'].items():
            assert digest(ROOT/root/'native'/file) == expected
            hash_checks += 1
        probe_root = 'build/template-cost-probe' if bridges else 'build/template-ruby-prefix-probe'
        assert digest(ROOT/probe_root/'native/runtime.c') == probe['instrumented_sha256']
        assert digest(ROOT/probe_root/'native/tumbler_class.so') == probe['binary_sha256']
        hash_checks += 2
    previous = json.loads((ROOT/'docs/results/template-sink-benchmark-yjit-c1.json').read_text())
    previous_binary = previous['artifact_sha256']['build/template-sink/native/tumbler_class.so']
    assert previous_binary == digest(ROOT/'build/template-cost/native/tumbler_class.so')
    modes = ['ruby', 'predecessor', 'control', 'native']
    timed_requests = 0
    for jit in ('yjit', 'off'):
        report = reports[f'template-ruby-prefix-benchmark-{jit}-c1.json']
        assert len(report['samples']) == 16
        for repeat in range(4):
            samples = report['samples'][repeat*4:(repeat+1)*4]
            assert [s['template_mode'] for s in samples] == modes[repeat:]+modes[:repeat]
            for sample in samples:
                assert sample['requests'] == 500 and sample['warmup_requests'] == 500
                assert sample['yjit'] == (jit == 'yjit') and sample['repeat'] == repeat+1
                timed_requests += sample['requests']
        assert report['artifact_sha256']['build/template-cost/native/tumbler_class.so'] == previous_binary
    checks = sum(reports[name].get('checks', reports[name].get('focused_checks', 0)) for name in names)
    assert checks == 8018
    summary = '12 runs, 48 assertions, 0 failures, 0 errors, 0 skips'
    assert shared['upstream'] == summary
    assert reports['template-ruby-prefix-upstream-yjit-c1.json']['upstream'] == summary
    for name in names:
        shutil.copyfile(ROOT/'benchmarks/results'/name, ROOT/'docs/results'/name)
    audit = dict(schema_version=1, date='2026-10-04', image=next(iter(images)), complete=True,
                 checked_input_hashes=hash_checks, focused_and_regression_checks=checks,
                 upstream_suites=[summary, summary], timed_http_requests=timed_requests,
                 predecessor_commit='88df2b1', predecessor_binary_matches_archived_measurement=previous_binary,
                 diagnostic_clocks_excluded_from_timing=True,
                 evidence_sha256={name: digest(ROOT/'docs/results'/name) for name in names})
    path = ROOT/'docs/results/template-prefix-audit.json'
    path.write_text(json.dumps(audit, indent=2)+'\n')
    print(path)


if __name__ == '__main__':
    main()
