#!/usr/bin/env python3
"""Build, verify, and measure one pure suffix after committed Ruby effects."""
import argparse
import json
import platform
import re
import statistics
import subprocess
from semantic import SOURCES, build, command, digest, parsed
from rails_milestone import ROOT, IMAGE, run

BASE = 'build/continuation'
MODES = {'native': {}, 'nopost': {'TUMBLER_DISABLE_CONTINUATIONS': '1'},
         'generic': {'TUMBLER_DISABLE_SEMANTIC_SPECIALIZATION': '1'},
         'mismatch': {'TUMBLER_LOOKUP_BUILD_ID_FOR_TEST': '00'*20},
         'registered': {'TUMBLER_FRAME_ROOTS': '0'}}
INPUTS = SOURCES + ['tests/continuation_fixture.rb', 'tests/continuation_verify.rb',
                   'tests/continuation_bounds.rb', 'benchmarks/continuation.rb', 'tools/continuations.py']


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=('build', 'verify', 'benchmark'))
    parser.add_argument('--jit', choices=('off', 'yjit'), default='yjit')
    parser.add_argument('--cpu', type=int, default=4)
    parser.add_argument('--output', default=BASE)
    parser.add_argument('--report-prefix', default='continuation')
    args = parser.parse_args()
    output = (ROOT/args.output).resolve()
    if (not output.is_relative_to(ROOT) or not re.fullmatch(r'[a-zA-Z0-9_./-]+', args.output)
            or not re.fullmatch(r'[a-z0-9-]+', args.report_prefix)):
        parser.error('output must be a plain path inside the project and report prefix must use lowercase letters, digits, and hyphens')
    base = str(output.relative_to(ROOT))
    image = subprocess.check_output(['docker', 'image', 'inspect', '--format', '{{.Id}}', IMAGE], text=True).strip()
    if args.action == 'build':
        for mode, env in MODES.items():
            build(image, 'tests/continuation_fixture.rb', mode, env, base)
        return
    hashes = {name: digest(ROOT/name) for name in INPUTS}
    report = {'schema_version': 1, 'date': '2026-10-04', 'image': image, 'build_root': base}
    if args.action == 'verify':
        results = {}
        for mode in MODES:
            results[mode] = parsed(image, ['ruby', 'tests/continuation_verify.rb', f'{base}/{mode}', mode])
            print('verified', mode, results[mode]['checks'], flush=True)
        probes = ('replace', 'raise', 'singleton', 'prepend', 'remove', 'undef', 'private', 'protected',
                  'operator', 'operator_private', 'inherit', 'subclass', 'hook')
        for mode in MODES:
            for probe in probes:
                results[f'{mode}/{probe}'] = parsed(image, ['ruby', 'tests/continuation_verify.rb', f'{base}/{mode}', mode, probe])
        output = run(command(image, ['ruby', 'tests/continuation_bounds.rb', base], writable=True), True)
        results['bounds'] = json.loads(output.stdout.strip().splitlines()[-1])
        report.update(results=results, checks=sum(result['checks'] for result in results.values()))
    else:
        modes = ['ruby', 'nopost', 'native']
        samples = []
        for scenario in ('short', 'long'):
            for repeat in range(3):
                for mode in modes[repeat:]+modes[:repeat]:
                    flags = ['--yjit'] if args.jit == 'yjit' else ['--disable-yjit']
                    sample = json.loads(run(command(image, ['ruby', *flags, 'benchmarks/continuation.rb', base, mode, scenario], cpu=args.cpu), True).stdout)
                    assert sample['yjit'] == (args.jit == 'yjit') and sample['affinity'] == str(args.cpu)
                    if mode != 'ruby':
                        assert sample['stats']['continuation_attempts'] == (sample['iterations']+sample['warmup'] if mode == 'native' else 0)
                        assert sample['stats']['continuation_fallbacks'] == 0
                    sample['repeat'] = repeat+1
                    samples.append(sample)
                    print(scenario, mode, repeat+1, round(sample['cpu_seconds'], 4), flush=True)
        report.update(samples=samples, jit=args.jit, cpu=args.cpu, exclusive_cpu=False, fresh_process_per_sample=True,
                      medians={f'{scenario}/{mode}': {metric: statistics.median(sample[metric] for sample in samples if sample['mode'] == mode and sample['scenario'] == scenario)
                                      for metric in ('cpu_seconds', 'wall_seconds', 'allocated_objects', 'rss_kib', 'peak_rss_kib')}
                               for scenario in ('short', 'long') for mode in modes})
    report['artifacts'] = {mode: {file: digest(ROOT/base/mode/file) for file in ('manifest.json', 'semantic-ir.json', 'methods.ll', 'tumbler_class.so')}
                           for mode in MODES}
    assert all(digest(ROOT/name) == value for name, value in hashes.items()), 'sources changed during run'
    report.update(source_sha256=hashes, host={'kernel': platform.release(), 'architecture': platform.machine()})
    suffix = '-'+args.jit if args.action == 'benchmark' else ''
    path = ROOT/f'benchmarks/results/{args.report_prefix}-{args.action}{suffix}.json'
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(report, indent=2)+'\n')
    print(path)


if __name__ == '__main__':
    main()
