#!/usr/bin/env python3
"""Lower an unchanged Rails template's consumed link region and measure HTTP."""
import argparse
import json
import os
import platform
import re
import statistics
import subprocess
from semantic import SOURCES, build, command, digest, parsed
from rails_milestone import ROOT, IMAGE, TAG_SOURCE, run
from rails_steady import topology

BASE = 'build/template-sink'
TEMPLATE = 'work/rails/store/app/views/products/index.html.erb'
FLAGS = {'TUMBLER_CLASS_OWNER': 'ActionView::Helpers::TagHelper::TagBuilder',
         'TUMBLER_CLASS_METHODS': 'content_tag_string', 'TUMBLER_SAFE_INTERPOLATION': '1'}
ENVS = {'native': {'TUMBLER_TAG_SINK': '1'}, 'control': {'TUMBLER_TAG_SINK_CONTROL': '1'},
        'mismatch': {'TUMBLER_TAG_SINK': '1', 'TUMBLER_LOOKUP_BUILD_ID_FOR_TEST': '00'*20}}
INPUTS = SOURCES + ['compiler/template_sinks.rb', 'tests/template_sink_verify.rb', 'tools/template_sinks.py',
                   'experiments/rails/template_sink_test_boot.rb', 'experiments/rails/steady_support.rb', TEMPLATE]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=('build', 'verify', 'benchmark', 'upstream', 'regression'))
    parser.add_argument('--jit', choices=('off', 'yjit'), default='yjit')
    parser.add_argument('--concurrency', type=int, choices=(1, 4), default=1)
    parser.add_argument('--requests', type=int, default=500)
    parser.add_argument('--warmup', type=int, default=500)
    parser.add_argument('--rate', type=int, default=50)
    args = parser.parse_args()
    if min(args.requests, args.warmup, args.rate) < 1:
        parser.error('positive load parameters required')
    image = subprocess.check_output(['docker', 'image', 'inspect', '--format', '{{.Id}}', IMAGE], text=True).strip()
    if args.action == 'build':
        run(command(image, ['ruby', 'compiler/template_sinks.rb', TEMPLATE, f'{BASE}/plan'], writable=True))
        for mode, env in ENVS.items():
            build(image, TAG_SOURCE, mode, {**FLAGS, **env}, BASE)
        return
    sources = {p: digest(ROOT/p) for p in INPUTS}
    prepared = {str(p.relative_to(ROOT)): digest(p) for p in (ROOT/'work/rails-production').rglob('*') if p.is_file()}
    artifacts = {f'{BASE}/{mode}/{file}': digest(ROOT/BASE/mode/file) for mode in ENVS
                 for file in ('manifest.json', 'semantic-ir.json', 'methods.ll', 'tumbler_class.so', 'expected.marshal')}
    artifacts.update({f'{BASE}/plan/{file}': digest(ROOT/BASE/'plan'/file) for file in ('template.json', 'prefix.rb')})
    report = dict(schema_version=1, date='2026-10-04', image=image, build_root=BASE, jit=args.jit,
                  source_sha256=sources, prepared_sha256=prepared, artifact_sha256=artifacts,
                  app=json.loads((ROOT/'experiments/rails/app.json').read_text()), templates_modified=False,
                  plan=json.loads((ROOT/BASE/'plan/template.json').read_text()),
                  build_environment={m: {'TUMBLER_LEXICAL_CONSTANTS': '1', 'TUMBLER_FRAME_ROOTS': '1',
                     'TUMBLER_DIRECT_SHADOW': '1', 'TUMBLER_ORDINARY_CALLS': '1', **FLAGS, **env} for m, env in ENVS.items()},
                  host={'architecture': platform.machine(), 'kernel': platform.release(), 'exclusive_cores': False})
    flags = '--yjit' if args.jit == 'yjit' else '--disable-yjit'
    if args.action in ('verify', 'regression'):
        results = {}
        for mode in ENVS:
            if args.action == 'verify':
                for initial in ('normal', 'link', 'content', 'alias', 'link-missing', 'content-missing', 'alias-missing'):
                    arguments = ['ruby', flags, 'tests/template_sink_verify.rb', f'{BASE}/{mode}', f'{BASE}/plan', mode]
                    if initial != 'normal':
                        arguments += [initial]
                    result = parsed(image, arguments)
                    assert result['yjit'] == (args.jit == 'yjit')
                    results[f'{mode}/{initial}'] = result
                    print('focused', mode, initial, result['checks'], flush=True)
            else:
                for initial in ('normal', 'output', 'safety'):
                    arguments = ['ruby', flags, 'tests/tag_sink_verify.rb', f'{BASE}/{mode}', mode]
                    if initial != 'normal':
                        arguments += [initial]
                    results[f'{mode}/{initial}'] = parsed(image, arguments)
                    print('tag regression', mode, initial, results[f'{mode}/{initial}']['checks'], flush=True)
        report.update(results=results, checks=sum(r['checks'] for r in results.values()))
    if args.action == 'upstream':
        script = 'cp -R /tumbler/work/rails/store /tmp/store && cd /tmp/store && ruby bin/rails db:prepare && ruby -r /tumbler/experiments/rails/template_sink_test_boot.rb bin/rails test'
        result = run(command(image, ['sh', '-c', script], {'RAILS_ENV': 'test', 'BUNDLE_WITHOUT': 'development',
                     'CI': '1', 'PARALLEL_WORKERS': '1', 'TUMBLER_TEMPLATE_UNIT': '/tumbler/'+BASE+'/native',
                     'TUMBLER_TEMPLATE_PLAN': '/tumbler/'+BASE+'/plan'}), True)
        summary = re.search(r'\d+ runs, \d+ assertions, \d+ failures, \d+ errors, \d+ skips', result.stdout).group()
        assert summary == '12 runs, 48 assertions, 0 failures, 0 errors, 0 skips'
        report['upstream'] = summary
    elif args.action != 'regression':
        assert {4, 5} <= os.sched_getaffinity(0)
        report['host']['placement'] = [topology(cpu) for cpu in (4, 5)]
        assert len({(p['package_id'], p['core_id']) for p in report['host']['placement']}) == 2
        modes = ['ruby', 'control', 'native'] if args.action == 'benchmark' else ['ruby', *ENVS]
        repeats = 3 if args.action == 'benchmark' else 1
        requests, warmup = (20, 20) if args.action == 'verify' else (args.requests, args.warmup)
        report['measurement'] = {'requests': requests, 'warmup': warmup, 'rate': args.rate, 'route': 'index', 'products': 100, 'concurrency': args.concurrency}
        samples = []
        prefix = 'cp -R /tumbler/work/rails-production /tmp/store && cd /tmp/store && exec ruby '+flags+' '
        for repeat in range(repeats):
            shift = repeat % len(modes)
            for mode in modes[shift:]+modes[:shift]:
                env = {'TUMBLER_STEADY': '1', 'TUMBLER_SERVER_CPU': '4', 'TUMBLER_CLIENT_CPU': '5',
                       'TUMBLER_REQUESTS': str(requests), 'TUMBLER_WARMUP': str(warmup), 'TUMBLER_ROUTE': 'index', 'TUMBLER_RATE': str(args.rate)}
                if mode != 'ruby':
                    env.update(TUMBLER_TEMPLATE_UNIT='/tumbler/'+BASE+'/'+mode, TUMBLER_TEMPLATE_PLAN='/tumbler/'+BASE+'/plan')
                result = json.loads(run(command(image, ['sh', '-c', prefix+'/tumbler/experiments/rails/production.rb benchmark ruby '+args.jit+' '+str(args.concurrency)], env, cpu='4,5'), True).stdout)
                assert result['yjit'] == (args.jit == 'yjit') and result['checks'] == 14
                assert result['production'] and not result['test_gems_loaded'] and not result['diagnostic_only'] and not result['profiler_loaded']
                if mode != 'ruby':
                    before, after = result['native_before'], result['native_after']
                    if mode != 'mismatch':
                        assert after['template_links']-before['template_links'] == requests*100
                        assert after['template_contents']-before['template_contents'] == requests*100
                    if mode == 'native':
                        assert after['tag_sink_commits']-before['tag_sink_commits'] == requests*100
                        assert after['tag_sink_fallbacks'] == before['tag_sink_fallbacks'] and after['active_frames'] == 0
                    else:
                        assert after['tag_sink_commits'] == 0
                result.update(template_mode=mode, repeat=repeat+1)
                samples.append(result)
                print('HTTP', mode, repeat+1, round(result['cpu_seconds'], 4), result['allocated_objects'], flush=True)
        assert len({tuple(sorted(s['content_hashes'].items())) for s in samples}) == 1
        report.update(samples=samples, response_hashes_equal=True,
                      medians={m: {metric: statistics.median(s[metric] if metric not in ('rss_kib', 'peak_rss_kib') else s['after_gc' if metric == 'rss_kib' else 'after_burst'][metric] for s in samples if s['template_mode']==m)
                                   for metric in ('cpu_seconds', 'allocated_objects', 'rss_kib', 'peak_rss_kib')}
                               for m in modes})
    assert all(digest(ROOT/p) == h for p, h in {**sources, **prepared, **artifacts}.items()), 'measurement inputs changed'
    report['complete'] = True
    path = ROOT/f'benchmarks/results/template-sink-{args.action}-{args.jit}-c{args.concurrency}.json'
    path.write_text(json.dumps(report, indent=2)+'\n')
    print(path)


if __name__ == '__main__':
    main()
