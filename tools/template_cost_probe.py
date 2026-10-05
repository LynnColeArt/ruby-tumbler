#!/usr/bin/env python3
"""Instrument a COPY of a generated unit; diagnostic clocks never enter deployed units."""
import argparse
import json
import shutil
import subprocess
from semantic import command, digest
from rails_milestone import ROOT, IMAGE, run

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source', default='build/template-cost')
    parser.add_argument('--output', default='build/template-cost-probe')
    parser.add_argument('--report-prefix', default='template-cost')
    args = parser.parse_args()
    for value in (args.source, args.output, 'benchmarks/results/'+args.report_prefix):
        if not (ROOT/value).resolve().is_relative_to(ROOT):
            parser.error('paths must remain within the project')
    source = ROOT/args.source/'native'
    unit = args.output+'/native'
    target = ROOT/unit
    target.mkdir(parents=True, exist_ok=True)
    for name in ('runtime.c', 'methods.ll', 'manifest.json', 'expected.marshal'):
        shutil.copyfile(source/name, target/name)
    code = (target/'runtime.c').read_text()
    probes = [
        ('bridge', 'VALUE', 'class_bridge', 'VALUE self, int site, VALUE *slots, int count, const int *indices', 'self, site, slots, count, indices', ''),
        ('safe_guard', 'int', 'class_safe_valid', 'void', '', 'static '),
        ('sink_guard', 'int', 'class_tag_sink_valid', 'VALUE output', 'output', 'static '),
        ('tail', 'VALUE', 'class_try_tag_sink', 'VALUE output, VALUE *slots, int count, const int *indices, ID consumer', 'output, slots, count, indices, consumer', 'static '),
        ('helper_lookup', 'int', 'class_template_same', 'VALUE receiver, int index, ID name', 'receiver, index, name', 'static '),
        ('producer', 'VALUE', 'class_append_tag_with', 'int argc, VALUE *argv, VALUE mod, ID consumer', 'argc, argv, mod, consumer', 'static '),
    ]
    clock = '''#include <time.h>
static unsigned long long probe_now(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (unsigned long long)now.tv_sec * 1000000000ULL + now.tv_nsec;
}
'''
    for label, result, name, parameters, arguments, storage in probes:
        signature = f'{storage}{result} {name}({parameters}) {{'
        assert code.count(signature) == 1, signature
        renamed = name+'_probe_body'
        wrapper = f'''static unsigned long long probe_{label}_ns, probe_{label}_count;
{storage}{result} {renamed}({parameters});
{storage}{result} {name}({parameters}) {{
    unsigned long long start = probe_now();
    {result} value = {renamed}({arguments});
    probe_{label}_ns += probe_now() - start;
    probe_{label}_count++;
    return value;
}}
{storage}{result} {renamed}({parameters}) {{'''
        code = code.replace(signature, wrapper)
    stats = '\n'.join(f'rb_hash_aset(result, ID2SYM(rb_intern("probe_{label}_{metric}")), ULL2NUM(probe_{label}_{metric}));'
                      for label, *_ in probes for metric in ('ns', 'count'))
    marker = 'static VALUE class_stats(VALUE mod) {'
    assert code.count(marker) == 1
    start = code.index(marker)
    end = code.index('return result;', start)
    code = code[:end] + stats + '\n' + code[end:]
    (target/'runtime.c').write_text(code.replace('#include <ruby.h>', '#include <ruby.h>\n'+clock, 1))
    image = subprocess.check_output(['docker', 'image', 'inspect', '--format', '{{.Id}}', IMAGE], text=True).strip()
    compile_script = '''require 'rbconfig'
dir = ARGV.fetch(0)
headers = %w[rubyhdrdir rubyarchhdrdir].flat_map { |key| ['-I', RbConfig::CONFIG.fetch(key)] }
commands = [
 ['clang', '-O1', '-fPIC', '-fvisibility=hidden', '-emit-llvm', '-c', *headers, "#{dir}/runtime.c", '-o', "#{dir}/runtime.bc"],
 ['llvm-link', "#{dir}/runtime.bc", "#{dir}/methods.ll", '-o', "#{dir}/linked.bc"],
 ['opt', '-passes=default<O3>', '-S', "#{dir}/linked.bc", '-o', "#{dir}/optimized.ll"],
 ['clang', '-O3', '-fPIC', '-fuse-ld=lld', '-shared', "#{dir}/optimized.ll", '-o', "#{dir}/tumbler_class.so"]]
commands.each { |cmd| abort 'probe build failed' unless system(*cmd) }
'''
    run(command(image, ['ruby', '-e', compile_script, unit], writable=True))
    sample = json.loads(run(command(image, ['ruby', '--yjit', 'benchmarks/template_costs.rb', unit, args.source+'/plan'], cpu='4'), True).stdout)
    sample.update(image=image, diagnostic_only=True, clock='monotonic wall nanoseconds; successful calls only; nested inclusive durations',
                  generated_input_sha256={name: digest(source/name) for name in ('runtime.c', 'methods.ll', 'tumbler_class.so')},
                  instrumented_sha256=digest(target/'runtime.c'), binary_sha256=digest(target/'tumbler_class.so'),
                  source_sha256={name: digest(ROOT/name) for name in ('tools/template_cost_probe.py', 'benchmarks/template_costs.rb')})
    path = ROOT/f'benchmarks/results/{args.report_prefix}-probe.json'
    path.write_text(json.dumps(sample, indent=2)+'\n')
    print(path)


if __name__ == '__main__':
    main()
