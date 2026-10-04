#!/usr/bin/env python3
"""Verify the shared semantic pipeline and its class specialization boundary."""
import argparse
import hashlib
import json
import os
import platform
import re
import statistics
import subprocess
from pathlib import Path
from rails_milestone import ROOT, IMAGE, TAG_SOURCE, container, run

BASE = 'build/semantic'
SOURCES = ['compiler/semantic_pipeline.rb', 'compiler/tumbler.rb', 'compiler/class_methods.rb',
           'compiler/typed_calls.rb', 'compiler/integer_fast_path.rb', 'compiler/class_loader.rb',
           'runtime/native.c', 'runtime/method_lookup.c', 'runtime/class_methods.c',
           'tests/semantic_fixture.rb', 'tests/semantic_verify.rb', 'benchmarks/semantic.rb',
           'tools/semantic.py', 'experiments/rails/production.rb', 'experiments/rails/compiled_test_boot.rb']


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def command(image, arguments, env=None, writable=False, cpu=None):
    base = container(image, writable)
    options = [argument for key, value in (env or {}).items() for argument in ('--env', f'{key}={value}')]
    if cpu is not None:
        options += ['--cpuset-cpus', str(cpu)]
    return base[:-1]+options+[image]+arguments


def build(image, source, name, extra=None):
    env = {'TUMBLER_LEXICAL_CONSTANTS': '1', 'TUMBLER_FRAME_ROOTS': '1',
           'TUMBLER_DIRECT_SHADOW': '1', 'TUMBLER_ORDINARY_CALLS': '1', **(extra or {})}
    run(command(image, ['ruby', 'compiler/class_methods.rb', source, f'{BASE}/{name}'], env, True))


def parsed(image, args, env=None):
    return json.loads(run(command(image, args, env), True).stdout.strip().splitlines()[-1])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=('build', 'verify', 'benchmark'))
    parser.add_argument('--jit', choices=('off', 'yjit'), default='yjit')
    parser.add_argument('--cpu', type=int, default=min(os.sched_getaffinity(0)))
    args = parser.parse_args()
    image = subprocess.check_output(['docker', 'image', 'inspect', '--format', '{{.Id}}', IMAGE], text=True).strip()
    if args.action == 'build':
        for mode, env in [('native', {}), ('generic', {'TUMBLER_DISABLE_SEMANTIC_SPECIALIZATION': '1'}),
                          ('mismatch', {'TUMBLER_LOOKUP_BUILD_ID_FOR_TEST': '00'*20})]:
            build(image, 'tests/semantic_fixture.rb', mode, env)
        for name in ('class', 'dispatch', 'constants', 'roots'):
            source = 'tests/class_fixture.rb' if name == 'class' else f'tests/class_{name}_fixture.rb'
            build(image, source, name, {'TUMBLER_CLASS_OWNER': 'ConstantFixtureScope::Child'} if name == 'constants' else None)
        build(image, 'work/rails/store/app/controllers/products_controller.rb', 'rails/controller-combined')
        build(image, TAG_SOURCE, 'rails/tag-combined', {'TUMBLER_CLASS_OWNER': 'ActionView::Helpers::TagHelper::TagBuilder',
              'TUMBLER_CLASS_METHODS': 'content_tag_string', 'TUMBLER_SAFE_INTERPOLATION': '1'})
        return
    hashes = {name: digest(ROOT/name) for name in SOURCES}
    report = {'schema_version': 1, 'date': '2026-10-04', 'image': image}
    if args.action == 'verify':
        results = {}
        for mode in ('native', 'generic'):
            results[mode] = parsed(image, ['ruby', 'tests/semantic_verify.rb', f'{BASE}/{mode}', mode])
        probes = ('replace', 'remove', 'undef', 'private', 'protected', 'prepend', 'singleton', 'inherit',
                  'subclass', 'operator', 'operator_private', 'missing', 'hook')
        for mode in ('native', 'generic', 'mismatch'):
            for probe in probes:
                sample = parsed(image, ['ruby', 'tests/semantic_verify.rb', f'{BASE}/{mode}', mode, probe])
                if mode != 'native' or probe == 'hook':
                    assert sample['stats']['typed_regions'] == 0
                if mode == 'native' and probe == 'inherit':
                    assert sample['stats']['typed_regions'] > 0
                results[f'{mode}/{probe}'] = sample
        for name in ('class', 'dispatch', 'constants', 'roots'):
            script = 'tests/class_verify.rb' if name == 'class' else f'tests/class_{name}_verify.rb'
            results[name] = parsed(image, ['ruby', script, f'{BASE}/{name}'])
        results['tag'] = parsed(image, ['sh', '-c', 'cp -R /tumbler/work/rails-production /tmp/store && cd /tmp/store && exec ruby /tumbler/tests/rails_tag_verify.rb /tumbler/'+BASE+'/rails/tag-combined'])
        env = {'TUMBLER_BOUNDARY_UNITS': '/tumbler/'+BASE+'/rails'}
        for mode in ('ruby', 'boundary-combined'):
            results[f'http/{mode}'] = parsed(image, ['sh', '-c', 'cp -R /tumbler/work/rails-production /tmp/store && cd /tmp/store && exec ruby --yjit /tumbler/experiments/rails/production.rb verify '+mode+' yjit 1'], env)
        assert results['http/ruby']['content_hashes'] == results['http/boundary-combined']['content_hashes']
        output = run(command(image, ['sh', '-c', 'cp -R /tumbler/work/rails/store /tmp/store && cd /tmp/store && ruby bin/rails db:prepare && ruby -r /tumbler/experiments/rails/compiled_test_boot.rb bin/rails test'],
                             {**env, 'TUMBLER_BOUNDARY_TEST': '1', 'RAILS_ENV': 'test', 'BUNDLE_WITHOUT': 'development', 'CI': '1', 'PARALLEL_WORKERS': '1'}), True)
        summary = re.search(r'\d+ runs, \d+ assertions, \d+ failures, \d+ errors, \d+ skips', output.stdout).group()
        assert summary == '12 runs, 48 assertions, 0 failures, 0 errors, 0 skips'
        report.update(results=results, focused_checks=sum(value['checks'] for value in results.values()), upstream=summary)
    else:
        modes = ['ruby', 'generic', 'native']
        samples = []
        for repeat in range(3):
            for mode in modes[repeat:]+modes[:repeat]:
                flags = ['--yjit'] if args.jit == 'yjit' else ['--disable-yjit']
                sample = json.loads(run(command(image, ['ruby', *flags, 'benchmarks/semantic.rb', BASE, mode], cpu=args.cpu), True).stdout)
                assert sample['yjit'] == (args.jit == 'yjit')
                assert sample['affinity'] == str(args.cpu)
                sample.update(repeat=repeat+1)
                samples.append(sample)
                print(mode, repeat+1, round(sample['cpu_seconds'], 4), flush=True)
        report.update(samples=samples, jit=args.jit, cpu=args.cpu, exclusive_cpu=False, fresh_process_per_sample=True,
                      medians={mode: {metric: statistics.median(sample[metric] for sample in samples if sample['mode'] == mode)
                                      for metric in ('cpu_seconds', 'wall_seconds', 'allocated_objects', 'rss_kib', 'peak_rss_kib')}
                               for mode in modes})
    units = ['native', 'generic', 'mismatch', 'class', 'dispatch', 'constants', 'roots', 'rails/controller-combined', 'rails/tag-combined']
    report['artifacts'] = {name: {file: digest(ROOT/BASE/name/file) for file in ('manifest.json', 'semantic-ir.json', 'methods.ll', 'tumbler_class.so')}
                           for name in units}
    assert all(digest(ROOT/name) == value for name, value in hashes.items()), 'sources changed during run'
    report.update(source_sha256=hashes, host={'kernel': platform.release(), 'architecture': platform.machine()})
    suffix = '-'+args.jit if args.action == 'benchmark' else ''
    path = ROOT/f'benchmarks/results/semantic-{args.action}{suffix}.json'
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(report, indent=2)+'\n')
    print(path)


if __name__ == '__main__':
    main()
