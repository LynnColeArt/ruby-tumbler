#!/usr/bin/env python3
"""Verify and measure a reviewed Rails tag producer / output-buffer consumer."""
import argparse
import json
import platform
import statistics
import subprocess
from semantic import SOURCES, build, command, digest, parsed
from rails_milestone import ROOT, IMAGE, TAG_SOURCE, run

BASE = 'build/tag-sink'
MODES = {'native': {'TUMBLER_TAG_SINK': '1'}, 'control': {'TUMBLER_TAG_SINK_CONTROL': '1'},
         'mismatch': {'TUMBLER_TAG_SINK': '1', 'TUMBLER_LOOKUP_BUILD_ID_FOR_TEST': '00'*20}}
FLAGS = {'TUMBLER_CLASS_OWNER': 'ActionView::Helpers::TagHelper::TagBuilder',
         'TUMBLER_CLASS_METHODS': 'content_tag_string', 'TUMBLER_SAFE_INTERPOLATION': '1'}
INPUTS = SOURCES + ['compiler/tag_sink.rb', 'compiler/deferred_strings.rb', 'compiler/scalar_strings.rb',
                   'tests/tag_sink_verify.rb', 'benchmarks/tag_sink.rb', 'tools/tag_sinks.py']


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=('build', 'verify', 'benchmark'))
    parser.add_argument('--jit', choices=('off', 'yjit'), default='yjit')
    parser.add_argument('--cpu', type=int, default=4)
    args = parser.parse_args()
    image = subprocess.check_output(['docker', 'image', 'inspect', '--format', '{{.Id}}', IMAGE], text=True).strip()
    if args.action == 'build':
        for mode, env in MODES.items():
            build(image, TAG_SOURCE, mode, {**FLAGS, **env}, BASE)
        return
    hashes = {name: digest(ROOT/name) for name in INPUTS}
    flags = ['--yjit'] if args.jit == 'yjit' else ['--disable-yjit']
    report = dict(schema_version=1, date='2026-10-04', image=image, build_root=BASE,
                  jit=args.jit, host={'kernel': platform.release(), 'architecture': platform.machine()},
                  scope='explicit native tag-consumer composition; no ERB or link_to rewriting',
                  build_environment={mode: {**FLAGS, 'TUMBLER_LEXICAL_CONSTANTS': '1', 'TUMBLER_FRAME_ROOTS': '1',
                                             'TUMBLER_DIRECT_SHADOW': '1', 'TUMBLER_ORDINARY_CALLS': '1', **env}
                                     for mode, env in MODES.items()})
    if args.action == 'verify':
        results = {}
        for mode in MODES:
            for initial in ('normal', 'output', 'safety'):
                arguments = [] if initial == 'normal' else [initial]
                result = parsed(image, ['ruby', *flags, 'tests/tag_sink_verify.rb', f'{BASE}/{mode}', mode, *arguments])
                assert result['yjit'] == (args.jit == 'yjit')
                results[f'{mode}/{initial}'] = result
                print(mode, initial, result['checks'], flush=True)
        report.update(results=results, checks=sum(value['checks'] for value in results.values()))
    else:
        samples = []
        modes = ['ruby', 'control', 'native']
        scenarios = ('small', 'large', 'growing', 'fresh', 'attributes', 'escaped')
        for scenario in scenarios:
            for repeat in range(len(modes)):
                for mode in modes[repeat:]+modes[:repeat]:
                    sample = json.loads(run(command(image, ['ruby', *flags, 'benchmarks/tag_sink.rb', BASE, mode, scenario], cpu=args.cpu), True).stdout)
                    assert sample['yjit'] == (args.jit == 'yjit') and sample['affinity'] == str(args.cpu)
                    if mode == 'native':
                        assert sample['stats']['tag_sink_commits'] == sample['iterations'] + sample['warmup']
                        assert sample['stats']['tag_sink_fallbacks'] == sample['stats']['tag_entry_fallbacks'] == 0
                    sample['repeat'] = repeat+1
                    samples.append(sample)
                    print(scenario, mode, repeat+1, round(sample['cpu_seconds'], 4), flush=True)
        for scenario in scenarios:
            assert len({s['result_sha256'] for s in samples if s['scenario'] == scenario}) == 1
        report.update(samples=samples, cpu=args.cpu, exclusive_cpu=False, fresh_process_per_sample=True,
                      medians={f'{scenario}/{mode}': {metric: statistics.median(s[metric] for s in samples if s['mode'] == mode and s['scenario'] == scenario)
                               for metric in ('cpu_seconds', 'wall_seconds', 'allocated_objects', 'rss_kib', 'peak_rss_kib', 'minor_gc', 'major_gc')}
                               for scenario in scenarios for mode in modes})
    report['artifacts'] = {mode: {file: digest(ROOT/BASE/mode/file) for file in ('manifest.json', 'semantic-ir.json', 'methods.ll', 'tumbler_class.so', 'expected.marshal')}
                           for mode in MODES}
    assert all(digest(ROOT/name) == value for name, value in hashes.items()), 'sources changed during run'
    report['source_sha256'] = hashes
    path = ROOT/f'benchmarks/results/tag-sink-{args.action}-{args.jit}.json'
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(report, indent=2)+'\n')
    print(path)


if __name__ == '__main__':
    main()
