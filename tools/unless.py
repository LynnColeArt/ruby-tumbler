#!/usr/bin/env python3
"""Check corpus-driven unless support against Ruby in both compiler backends."""
import json
import subprocess
from pathlib import Path
from owned_runtime import execute
from owned_objects import MODES
from owned_writer import SAN_ENV
from semantic import command, digest
from rails_milestone import ROOT, IMAGE, run

BASE = 'build/unless'
SOURCE = 'tests/unless_fixture.rb'


def main():
    image = subprocess.check_output(['docker', 'image', 'inspect', '--format', '{{.Id}}', IMAGE], text=True).strip()
    env = {'TUMBLER_OBJECT_FIXTURE': 'unless_fixture',
           'TUMBLER_OBJECT_CLASSES': 'UnlessBangTrap,UnlessHarness'}
    values = ['nil', 'false', 'true', 'n:0', 'n:-1', 'n:' + str(2**100), 's:', 's:78', 'v:0']
    lines = ['save 0 UnlessHarness#trap']
    for stress in (0, 1):
        lines.append('stress ' + str(stress))
        for value in values:
            for method in ('choose', 'modifier', 'empty', 'identity_unless', 'effect', 'cleanup', 'block'):
                lines.append(f'call UnlessHarness#{method} {value}')
            lines += [f'save 1 UnlessHarness#retain {value}', 'collect', 'call UnlessHarness#invoke v:1', 'drop 1']
        for left in values:
            for right in values:
                lines.append(f'call UnlessHarness#nested {left} {right}')
    lines += ['define UnlessHarness#checked UnlessHarness#checked_twice',
              'call UnlessHarness#effect false', 'call UnlessHarness#effect true',
              'visibility UnlessHarness#checked private', 'call UnlessHarness#effect nil',
              'define UnlessHarness#checked UnlessHarness#checked',
              'core + changed', 'call UnlessHarness#effect false', 'call UnlessHarness#cleanup true',
              'core + original', 'call UnlessHarness#choose', 'call UnlessHarness#choose nil true']
    script = '\n'.join(lines) + '\n'
    refs = [execute(image, ['ruby', *flags, 'tests/owned_objects_reference.rb'], script, 4, env)
            for flags in (['--disable-yjit'], ['--yjit'])]
    assert refs[0] == refs[1]
    results = {}
    for suffix, flags in [('', []), ('-sanitized', ['--sanitize'])]:
        run(command(image, ['ruby', 'compiler/owned_runtime.rb', SOURCE, BASE + suffix,
                            '--objects', '--live-bindings', *flags], writable=True, cpu=4), True)
        for mode in MODES:
            actual = execute(image, [BASE + suffix + '/tumbler_owned', mode], script, 4, SAN_ENV)
            assert len(actual) == len(refs[0])
            for index, (got, wanted) in enumerate(zip(actual, refs[0])):
                assert got == wanted, (suffix, mode, index, lines[index], got, wanted)
            results[(suffix or 'optimized') + '/' + mode] = len(actual)
    extensions = {}
    for mode, extra in [('specialized', {}), ('generic', {'TUMBLER_DISABLE_SEMANTIC_SPECIALIZATION': '1'})]:
        path = BASE + '/extension-' + mode
        build_env = {'TUMBLER_CLASS_OWNER': 'UnlessHarness',
                     'TUMBLER_CLASS_METHODS': 'choose,modifier,empty,identity_unless,checked,effect,nested',
                     'TUMBLER_LEXICAL_CONSTANTS': '1', 'TUMBLER_FRAME_ROOTS': '1',
                     'TUMBLER_DIRECT_SHADOW': '1', 'TUMBLER_ORDINARY_CALLS': '1', **extra}
        run(command(image, ['ruby', 'compiler/class_methods.rb', SOURCE, path], build_env, writable=True, cpu=4), True)
        for jit in ('off', 'yjit'):
            flags = ['--disable-yjit'] if jit == 'off' else ['--yjit']
            extensions[mode + '/' + jit] = execute(image, ['ruby', *flags, 'tests/unless_extension_verify.rb', path], cpu=4)[0]
    sources = ['compiler/tumbler.rb', SOURCE, 'tests/unless_extension_verify.rb', 'tools/unless.py']
    report = {'schema_version': 1, 'date': '2026-10-12', 'image': image, 'cpu': 4,
              'source_sha256': {p: digest(ROOT / p) for p in sources}, 'operations': len(lines),
              'owned_comparisons': sum(results.values()), 'owned_controls': results,
              'extensions': extensions, 'extension_checks': sum(v['checks'] for v in extensions.values()),
              'binary_sha256': {suffix or 'optimized': digest(ROOT / (BASE + suffix) / 'tumbler_owned') for suffix in ('', '-sanitized')},
              'scope': 'Ruby truthiness, lazy branches, single predicate evaluation, alias identity, nested branches, captured/retained blocks, GC stress, exception cleanup, live method replacement, and overridable !. No performance claim.'}
    dest = ROOT / 'benchmarks/results/unless-verify.json'
    dest.write_text(json.dumps(report, indent=2) + '\n')
    print(json.dumps(report, indent=2))


if __name__ == '__main__':
    main()
