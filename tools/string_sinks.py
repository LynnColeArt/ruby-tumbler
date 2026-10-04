#!/usr/bin/env python3
"""Verify and measure terminal virtual-String appends to an existing String."""
import argparse
import json
import platform
import re
import statistics
import subprocess
from semantic import SOURCES, build, command, digest, parsed
from rails_milestone import ROOT, IMAGE, run

BASE = 'build/string-sink'
MODES = {'native': {'TUMBLER_STRING_SINK': '1'}, 'nosink': {},
         'generic': {'TUMBLER_DISABLE_SEMANTIC_SPECIALIZATION': '1'},
         'registered': {'TUMBLER_STRING_SINK': '1', 'TUMBLER_FRAME_ROOTS': '0'},
         'uncached': {'TUMBLER_STRING_SINK': '1', 'TUMBLER_DISABLE_LITERAL_CACHE': '1'}}
INPUTS = SOURCES + ['compiler/deferred_strings.rb', 'compiler/scalar_strings.rb',
                   'tests/string_sink_fixture.rb', 'tests/string_sink_verify.rb',
                   'benchmarks/string_sink.rb', 'tools/string_sinks.py',
                   'tests/materialized_continuation_fixture.rb', 'tests/materialized_continuation_verify.rb',
                   'tests/materialized_kernel_verify.rb', 'tests/native/strings.rb',
                   'tests/native/deferred.rb', 'tests/native/deferred-fixtures.rb', 'experiments/materialization.rb']


def main():
    global BASE
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=('build', 'verify', 'benchmark', 'regression'))
    parser.add_argument('--jit', choices=('off', 'yjit'), default='yjit')
    parser.add_argument('--cpu', type=int, default=4)
    parser.add_argument('--output', default=BASE)
    parser.add_argument('--report-prefix', default='string-sink')
    args = parser.parse_args()
    output = (ROOT/args.output).resolve()
    if (not output.is_relative_to(ROOT) or not re.fullmatch(r'[a-zA-Z0-9_./-]+', args.output)
            or not re.fullmatch(r'[a-z0-9-]+', args.report_prefix)):
        parser.error('output must be within the project; report prefix must use lowercase letters, digits and hyphens')
    BASE = str(output.relative_to(ROOT))
    image = subprocess.check_output(['docker', 'image', 'inspect', '--format', '{{.Id}}', IMAGE], text=True).strip()
    if args.action == 'build':
        for mode, env in MODES.items():
            build(image, 'tests/string_sink_fixture.rb', mode, env, BASE)
        return
    hashes = {name: digest(ROOT/name) for name in INPUTS}
    flags = ['--yjit'] if args.jit == 'yjit' else ['--disable-yjit']
    report = dict(schema_version=1, image=image, build_root=BASE, jit=args.jit,
                  build_environment={mode: {'TUMBLER_LEXICAL_CONSTANTS': '1', 'TUMBLER_FRAME_ROOTS': '1',
                                          'TUMBLER_DIRECT_SHADOW': '1', 'TUMBLER_ORDINARY_CALLS': '1', **env}
                                     for mode, env in MODES.items()},
                  date='2026-10-04', host={'kernel': platform.release(), 'architecture': platform.machine()})
    if args.action == 'regression':
        results, artifacts = {}, {}
        regression_modes = {'native': {'TUMBLER_STRING_SINK': '1'},
                            'nomaterialize': {'TUMBLER_DISABLE_STRING_MATERIALIZATION': '1'},
                            'generic': {'TUMBLER_DISABLE_SEMANTIC_SPECIALIZATION': '1'}}
        for mode, env in regression_modes.items():
            base = f'{BASE}/materialized-regression'
            build(image, 'tests/materialized_continuation_fixture.rb', mode, env, base)
            for probe in ('normal', 'bytesize', 'bytesize_private', 'plus', 'plus_private', 'integer', 'material_plus', 'material_plus_private'):
                arguments = [] if probe == 'normal' else [probe]
                result = parsed(image, ['ruby', *flags, 'tests/materialized_continuation_verify.rb', f'{base}/{mode}', mode, *arguments])
                results[f'{mode}/{probe}'] = result
                print(mode, probe, result['checks'], flush=True)
            artifacts[mode] = {file: digest(ROOT/base/mode/file) for file in ('manifest.json', 'semantic-ir.json', 'methods.ll', 'tumbler_class.so')}
        output = f'{BASE}/kernel-regression'
        result = run(command(image, ['ruby', *flags, 'tests/materialized_kernel_verify.rb'],
                             {'TUMBLER_KERNEL_REGRESSION_OUTPUT': output}, writable=True), True)
        results['kernel'] = json.loads(result.stdout.strip().splitlines()[-1])
        report.update(results=results, checks=sum(value['checks'] for value in results.values()),
                      regression_artifacts=artifacts, regression_environment=regression_modes,
                      kernel_artifact={file: digest(ROOT/output/file) for file in ('manifest.json', 'tumbler_native.so')})
    elif args.action == 'verify':
        results = {}
        for mode in MODES:
            for probe in ('normal', 'append', 'private', 'plus', 'plus-private'):
                result = parsed(image, ['ruby', *flags, 'tests/string_sink_verify.rb', f'{BASE}/{mode}', mode, probe])
                assert result['yjit'] == (args.jit == 'yjit')
                results[f'{mode}/{probe}'] = result
                print(mode, probe, result['checks'], flush=True)
        report.update(results=results, checks=sum(value['checks'] for value in results.values()))
    else:
        samples = []
        modes = ['ruby', 'nosink', 'native', 'pieces']
        for scenario in ('small', 'large', 'snapshot', 'growing', 'fresh'):
            for repeat in range(len(modes)):
                for mode in modes[repeat:]+modes[:repeat]:
                    sample = json.loads(run(command(image, ['ruby', *flags, 'benchmarks/string_sink.rb', BASE, mode, scenario], cpu=args.cpu), True).stdout)
                    assert sample['yjit'] == (args.jit == 'yjit') and sample['affinity'] == str(args.cpu)
                    if mode == 'native':
                        assert sample['stats']['continuation_appended'] == sample['iterations'] + sample['warmup']
                        assert sample['stats']['continuation_fallbacks'] == 0
                    sample['repeat'] = repeat+1
                    samples.append(sample)
                    print(scenario, mode, repeat+1, round(sample['cpu_seconds'], 4), flush=True)
        report.update(samples=samples, cpu=args.cpu, exclusive_cpu=False, fresh_process_per_sample=True,
                      medians={f'{scenario}/{mode}': {metric: statistics.median(sample[metric] for sample in samples if sample['mode'] == mode and sample['scenario'] == scenario)
                                 for metric in ('cpu_seconds', 'wall_seconds', 'allocated_objects', 'rss_kib', 'peak_rss_kib')}
                               for scenario in ('small', 'large', 'snapshot', 'growing', 'fresh') for mode in modes})
    report['artifacts'] = {mode: {file: digest(ROOT/BASE/mode/file) for file in ('manifest.json', 'semantic-ir.json', 'methods.ll', 'tumbler_class.so')}
                           for mode in MODES}
    assert all(digest(ROOT/name) == value for name, value in hashes.items()), 'sources changed during run'
    report['source_sha256'] = hashes
    path = ROOT/f'benchmarks/results/{args.report_prefix}-{args.action}-{args.jit}.json'
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(report, indent=2)+'\n')
    print(path)


if __name__ == '__main__':
    main()
