#!/usr/bin/env python3
"""Compile an existing Rails output-buffer append without changing templates."""
import argparse
import json
import os
import platform
import re
import statistics
import subprocess
from semantic import SOURCES, build, command, digest, parsed
from rails_milestone import ROOT, IMAGE, run
from rails_steady import topology

BASE = 'build/output-buffer'
SOURCE = '/usr/local/bundle/gems/actionview-8.1.2/lib/action_view/buffers.rb'
MODES = ['ruby', 'generic', 'native']
INPUTS = SOURCES + ['compiler/string_append.rb', 'compiler/deferred_strings.rb',
                   'compiler/scalar_strings.rb', 'tests/output_buffer_verify.rb',
                   'benchmarks/output_buffer.rb', 'tools/output_buffer.py',
                   'experiments/rails/output_buffer_test_boot.rb',
                   'experiments/rails/steady_support.rb']


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=('build', 'verify', 'component', 'benchmark', 'upstream'))
    parser.add_argument('--jit', choices=('off', 'yjit'), default='yjit')
    parser.add_argument('--concurrency', type=int, choices=(1, 4), default=1)
    parser.add_argument('--requests', type=int, default=500)
    parser.add_argument('--warmup', type=int, default=500)
    parser.add_argument('--rate', type=int, default=50)
    parser.add_argument('--iterations', type=int, default=200000)
    args = parser.parse_args()
    if min(args.requests, args.warmup, args.rate, args.iterations) < 1:
        parser.error('positive workload parameters required')
    image = subprocess.check_output(['docker', 'image', 'inspect', '--format', '{{.Id}}', IMAGE], text=True).strip()
    if args.action == 'build':
        for mode in ('generic', 'native'):
            build(image, SOURCE, mode, {'TUMBLER_CLASS_OWNER': 'ActionView::OutputBuffer',
                  'TUMBLER_CLASS_METHODS': 'safe_concat', 'TUMBLER_CLASS_ALIASES': 'safe_append=:safe_concat',
                  'TUMBLER_STRING_APPEND': '1' if mode == 'native' else '0',
                  'TUMBLER_STRING_APPEND_CONTROL': '1'}, BASE)
        return
    sources = {name: digest(ROOT/name) for name in INPUTS}
    prepared = {str(p.relative_to(ROOT)): digest(p) for p in (ROOT/'work/rails-production').rglob('*') if p.is_file()}
    artifacts = {f'{BASE}/{mode}/{file}': digest(ROOT/BASE/mode/file)
                 for mode in ('native', 'generic') for file in ('manifest.json', 'semantic-ir.json', 'methods.ll', 'tumbler_class.so', 'expected.marshal')}
    report = {'schema_version': 1, 'image': image, 'date': '2026-10-04', 'build_root': BASE,
              'source_sha256': sources, 'prepared_sha256': prepared, 'artifact_sha256': artifacts,
              'app': json.loads((ROOT/'experiments/rails/app.json').read_text()),
              'lock_sha256': digest(ROOT/'experiments/rails/Gemfile.lock'), 'jit': args.jit,
              'compiled_source': SOURCE,
              'compiled_source_sha256': json.loads((ROOT/BASE/'native/manifest.json').read_text())['source_sha256'],
              'templates_modified': False,
              'host': {'kernel': platform.release(), 'architecture': platform.machine(), 'exclusive_cores': False},
              'samples': []}
    flags = '--yjit' if args.jit == 'yjit' else '--disable-yjit'
    prefix = 'cp -R /tumbler/work/rails-production /tmp/store && cd /tmp/store && exec ruby '+flags+' '
    if args.action == 'verify':
        focused = {}
        for mode in ('native', 'generic'):
            for probe in ('normal', 'override', 'private', 'stale-alias', 'alias-private'):
                arguments = '/tumbler/tests/output_buffer_verify.rb /tumbler/'+BASE+'/'+mode+' '+mode
                if probe != 'normal':
                    arguments += ' '+probe
                focused[f'{mode}/{probe}'] = parsed(image, ['sh', '-c', prefix+arguments], {'TUMBLER_VERIFY_JIT': args.jit})
                assert focused[f'{mode}/{probe}']['yjit'] == (args.jit == 'yjit')
                print('focused', mode, probe, focused[f'{mode}/{probe}']['checks'], flush=True)
        report['focused'] = focused
        report['focused_checks'] = sum(value['checks'] for value in focused.values())
    if args.action == 'upstream':
        script = 'cp -R /tumbler/work/rails/store /tmp/store && cd /tmp/store && ruby bin/rails db:prepare && ruby -r /tumbler/experiments/rails/output_buffer_test_boot.rb bin/rails test'
        result = run(command(image, ['sh', '-c', script], {'RAILS_ENV': 'test', 'BUNDLE_WITHOUT': 'development',
                     'CI': '1', 'PARALLEL_WORKERS': '1', 'TUMBLER_OUTPUT_BUFFER_UNIT': '/tumbler/'+BASE+'/native'}), True)
        summary = re.search(r'\d+ runs, \d+ assertions, \d+ failures, \d+ errors, \d+ skips', result.stdout).group()
        assert summary == '12 runs, 48 assertions, 0 failures, 0 errors, 0 skips'
        report['upstream'] = summary
    else:
        assert {4, 5} <= os.sched_getaffinity(0)
        report['host']['placement'] = [topology(cpu) for cpu in (4, 5)]
        assert len({(p['package_id'], p['core_id']) for p in report['host']['placement']}) == 2
        repeats = 1 if args.action == 'verify' else 3
        requests, warmup = (20, 20) if args.action == 'verify' else (args.requests, args.warmup)
        report['measurement'] = {'requests': requests, 'warmup': warmup, 'offered_rps': args.rate,
                                 'route': 'index', 'products': 100, 'concurrency': args.concurrency,
                                 'iterations': args.iterations if args.action == 'component' else None}
        for repeat in range(repeats):
            shift = repeat % len(MODES)
            for position, mode in enumerate(MODES[shift:]+MODES[:shift]):
                if args.action == 'component':
                    sample = json.loads(run(command(image, ['sh', '-c', prefix+'/tumbler/benchmarks/output_buffer.rb /tumbler/'+BASE+'/'+mode+' '+mode+' '+args.jit],
                                        {'TUMBLER_ITERATIONS': str(args.iterations)}, cpu='4'), True).stdout)
                    assert sample['affinity'] == '4'
                else:
                    env = {'TUMBLER_STEADY': '1', 'TUMBLER_SERVER_CPU': '4', 'TUMBLER_CLIENT_CPU': '5',
                           'TUMBLER_REQUESTS': str(requests), 'TUMBLER_WARMUP': str(warmup),
                           'TUMBLER_ROUTE': 'index', 'TUMBLER_RATE': str(args.rate)}
                    if mode != 'ruby':
                        env['TUMBLER_OUTPUT_BUFFER_UNIT'] = '/tumbler/'+BASE+'/'+mode
                    sample = json.loads(run(command(image, ['sh', '-c', prefix+'/tumbler/experiments/rails/production.rb benchmark ruby '+args.jit+' '+str(args.concurrency)], env, cpu='4,5'), True).stdout)
                    assert sample['checks'] == 14 and sample['production'] and not sample['test_gems_loaded']
                    assert not sample['diagnostic_only'] and not sample['profiler_loaded']
                    assert sample['requests'] == requests
                assert sample['yjit'] == (args.jit == 'yjit')
                if mode == 'native':
                    before, after = sample['native_before'], sample['native_after']
                    assert after['string_appends'] > before['string_appends']
                    if args.action == 'component':
                        assert after['string_appends'] - before['string_appends'] == args.iterations * 2
                        assert after['string_append_fallbacks'] == before['string_append_fallbacks']
                if mode == 'generic':
                    before, after = sample['native_before'], sample['native_after']
                    assert after['string_appends'] == before['string_appends'] == 0
                    assert after['original_append_bodies'] > before['original_append_bodies']
                sample.update(buffer_mode=mode, repeat=repeat+1, order_position=position+1)
                report['samples'].append(sample)
                print(mode, repeat+1, round(sample['cpu_seconds'], 4), sample['allocated_objects'], flush=True)
        if args.action != 'component':
            assert len({tuple(sorted(s['content_hashes'].items())) for s in report['samples']}) == 1, 'HTTP bytes differ'
            report['response_hashes_equal'] = True
        report['medians'] = {mode: {metric: statistics.median(s[metric] if metric not in ('rss_kib', 'peak_rss_kib') or args.action == 'component' else
              s['after_gc' if metric == 'rss_kib' else 'after_burst'][metric]
              for s in report['samples'] if s['buffer_mode'] == mode)
              for metric in ('cpu_seconds', 'allocated_objects', 'rss_kib', 'peak_rss_kib')} for mode in MODES}
    assert all(digest(ROOT/name) == value for name, value in {**sources, **prepared, **artifacts}.items()), 'inputs changed'
    report['complete'] = True
    path = ROOT/f'benchmarks/results/output-buffer-{args.action}-{args.jit}-c{args.concurrency}.json'
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(report, indent=2)+'\n')
    print(path)


if __name__ == '__main__':
    main()
