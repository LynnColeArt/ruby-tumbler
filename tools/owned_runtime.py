#!/usr/bin/env python3
"""Build, differentially verify, and measure a bounded compiler-owned runtime."""
import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
import random
import select
import signal
import statistics
import subprocess
import time
from pathlib import Path
from semantic import command, digest
from rails_milestone import ROOT, IMAGE, run

BASE = 'build/owned-runtime'
SOURCES = ['runtime/owned_io.inc', 'compiler/owned_object_borrow.rb','compiler/owned_object_leaves.rb','compiler/owned_objects.rb','runtime/owned_objects.inc','compiler/owned_activations.rb','compiler/owned_registers.rb', 'runtime/owned_activation.h', 'compiler/owned_runtime.rb', 'compiler/owned_escape.rb', 'compiler/owned_consumers.rb', 'compiler/owned_writers.rb', 'runtime/owned_runtime.c', 'runtime/owned_runtime.h', 'runtime/owned_strings.inc', 'runtime/owned_graphs.inc', 'runtime/owned_graph_print.inc',
           'tests/owned_runtime_fixture.rb', 'tests/owned_runtime_reference.rb', 'tools/owned_runtime.py',
           'compiler/class_methods.rb', 'compiler/tumbler.rb', 'compiler/semantic_pipeline.rb',
           'compiler/integer_fast_path.rb', 'compiler/typed_calls.rb']


def execute(image, arguments, lines=None, cpu=4, env=None):
    cmd = command(image, arguments, env, cpu=cpu)
    if lines is not None:
        cmd.insert(2, '-i')
    result = subprocess.run(cmd, cwd=ROOT, input=lines, capture_output=True, text=True)
    if result.returncode:
        raise RuntimeError(f'{arguments}: exit {result.returncode}\n{result.stdout[-4000:]}\n{result.stderr[-4000:]}')
    return [json.loads(line) for line in result.stdout.splitlines() if line.strip()]


def string(value, frozen=False):
    return ('f:' if frozen else 's:') + value.hex()


def corpus():
    rng = random.Random(73191)
    values = [0, 1, -1, 2**62-1, -(2**62), 2**62, -(2**62)-1, 2**63-1, -(2**63), 2**128, -(2**128), 10**300, -(10**300)]
    values += [rng.randint(-(1 << bits), (1 << bits)) for bits in [8, 32, 62, 63, 64, 128, 512, 1024]*8]
    lines = []
    for value in values:
        for method in ('chain', 'branch', 'immediate', 'identity', 'captured'):
            lines.append(f'call {method} n:{value}')
        other = rng.choice(values)
        for method in ('sum', 'difference', 'product', 'less', 'equal'):
            lines.append(f'call {method} n:{value} n:{other}')
    for count in (-2, 0, 1, 32, 512, 2049):
        lines += [f'call fold n:7 n:{count}', f'call fold n:{2**62-1} n:{count}']
    lines += ['call fold', 'call fold n:10', 'call chain', 'call chain n:1 n:2', 'call recursive n:64']
    for truth in ('nil', 'false', 'true', 'n:0', 's:'):
        lines += [f'call choose {truth} n:7', f'call short_circuit c:0 {truth}', f'call short_or c:0 {truth}']
    texts = [b'', b'hello', 'λ🍩'.encode(), b'\x00\xff\xc0\x80', b'x'*8192]
    texts += [rng.randbytes(rng.randrange(64)) for _ in range(24)]
    for value in texts:
        for frozen in (False, True):
            for method in ('render', 'render_size', 'identity', 'captured'):
                lines.append(f'call {method} {string(value, frozen)}')
    lines += ['call literal', 'save 0 identity s:6265666f7265', 'call snapshot c:5 v:0', 'call identity v:0',
              'call sum n:1 s:61', 'call sum s:61 n:1', 'save 3 literal', 'call identity v:3',
              'call identity c:0', 'call first c:0 nil', 'save 4 identity c:5', 'call snapshot v:4 s:61',
              'call sum nil n:1', 'call sum false n:1', 'call sum n:1 nil', 'call less n:1 s:61',
              'call snapshot c:5 f:6265666f7265', 'call snapshot c:4 s:6265666f7265',
              'call after c:6 s:61', 'call arithmetic_after c:6 n:1']
    # Change, restore, remove and change visibility after proofs have warmed.
    lines += ['call chain n:4', 'define step alternate_step', 'call chain n:4', 'define step step',
              'call chain n:4', 'visibility step private', 'call chain n:4', 'call step n:4',
              'visibility step public', 'remove step', 'call chain n:4', 'define step step',
              'call arithmetic_after c:1 n:4', 'call chain n:4', 'define step step',
              'call render s:61', 'call after c:2 s:61', 'call render_size s:61', 'define decorate decorate',
              'visibility render private', 'call render s:61', 'call render_size s:61', 'visibility render public',
              'remove decorate', 'call render s:61', 'define decorate decorate',
              'define render decorate', 'call render_size s:61', 'define render render',
              'core + changed', 'call chain n:4', 'call fold n:7 n:-1', 'core + builtin',
              'call arithmetic_after c:3 n:4', 'core + builtin',
              'core + builtin private', 'call chain n:4', 'core + builtin',
              'core string+ changed', 'call render s:61', 'call render_size s:61', 'core string+ builtin',
              'core bytesize changed', 'call render_size s:61', 'core bytesize builtin',
              'core string+ builtin private', 'call render s:61', 'core string+ builtin',
              'core bytesize builtin private', 'call render_size s:61', 'core bytesize builtin']
    # Every owned allocation triggers collection; retained aliases and active
    # generic/native frame roots must survive. Ruby remains the value oracle.
    lines += ['stress 1', 'save 1 identity n:'+str(10**300), 'save 2 identity s:6265666f7265']
    for i in range(24):
        lines += ['call product v:1 v:1', 'call render v:2', 'call render_size v:2', 'call snapshot c:4 v:2',
                  'call identity v:1', 'call identity v:2', 'call after c:4 v:2', 'collect']
    lines += ['call snapshot c:5 v:2', 'call identity v:2', 'stress 0', 'collect']
    return lines


def safety_probes(image, cpu):
    directory = ROOT/'work/owned-runtime-probes'
    directory.mkdir(parents=True, exist_ok=True)
    fault_sources = {
        'address': '#include <stdlib.h>\nint main(void) {volatile int *p=malloc(16); p[0]=7; free((void *)p); return p[0];}\n',
        'undefined': '#include <limits.h>\nint main(int argc,char **argv) {(void)argv; volatile int x=INT_MAX; return x+argc;}\n',
        'leak': '#include <stdlib.h>\n__attribute__((noinline)) void leak(void) {volatile char *p=malloc(137); p[0]=1;}\nint main(void) {leak();return 0;}\n'}
    capabilities = {}
    for name,source in fault_sources.items():
        stem = f'work/owned-runtime-probes/{name}'
        (ROOT/(stem+'.c')).write_text(source)
        script = f'clang -O1 -g -fsanitize=address,undefined -emit-llvm -c {stem}.c -o {stem}.bc && opt "-passes=default<O3>" -S {stem}.bc -o {stem}.ll && clang -O3 -fsanitize=address,undefined -fno-sanitize-link-runtime {stem}.ll -lasan -lubsan -o {stem}'
        run(command(image,['sh','-c',script],writable=True),True)
        result = subprocess.run(command(image,[stem],{'ASAN_OPTIONS':'detect_leaks=1:halt_on_error=1','UBSAN_OPTIONS':'halt_on_error=1'}),capture_output=True,text=True)
        marker = {'address':'heap-use-after-free','undefined':'signed integer overflow','leak':'detected memory leaks'}[name]
        assert result.returncode != 0 and marker in result.stderr, (name,result.returncode,result.stderr)
        capabilities[name] = {'exit':result.returncode,'diagnostic':marker}
    # Build failures must be explicit; silently retaining only supported method
    # bodies would produce an executable with different Ruby behavior.
    rejected = {
        'inheritance':'class Probe < Object; def value; 1; end; end',
        'class_effect':'class Probe; include Enumerable; def value; 1; end; end',
        'alias':'class Probe; def value; 1; end; alias copy value; end',
        'float':'class Probe; def value; 1.5; end; end',
        'eval':'class Probe; def value; eval("1"); end; end',
        'constant':'class Probe; def value; Object; end; end',
        'keywords':'class Probe; def value(x: 1); x; end; end',
        'block':'class Probe; def value; 1.times { 1 }; end; end',
        'singleton':'class Probe; def self.value; 1; end; end',
        'mixed_unit':'class Probe; def good; 1; end; def bad; 1.5; end; end',
        'syntax':'class Probe; def broken(; end; end'}
    failures = {}
    for name,source in rejected.items():
        path = directory/(name+'.rb')
        path.write_text('# frozen_string_literal: true\n'+source+'\n')
        relative = str(path.relative_to(ROOT))
        result = subprocess.run(command(image,['ruby','compiler/owned_runtime.rb',relative,'work/owned-runtime-probes/rejected'],writable=True),capture_output=True,text=True)
        assert result.returncode != 0 and result.stderr.strip(), (name,result.stdout,result.stderr)
        failures[name] = result.stderr.strip()
    interrupts = {}
    for mode in ('generic','native'):
        process = subprocess.Popen([str(ROOT/BASE/'tumbler_owned'),mode],stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True,
                                   preexec_fn=lambda: os.sched_setaffinity(0,{cpu}))
        # Confirm initialization and dispatch separately: a wall-clock delay
        # does not prove a contended worker has begun the request.
        process.stdin.write('stats\n')
        process.stdin.flush()
        if not select.select([process.stdout], [], [], 5)[0]:
            process.kill(); process.communicate()
            raise RuntimeError(f'{mode}: interrupt probe did not initialize')
        ready = json.loads(process.stdout.readline())
        assert ready['root_frames'] == ready['frame_depth'] == 0
        process.stdin.write('signal-call fold n:7 n:1000000000000\n')
        process.stdin.flush()
        if not select.select([process.stdout], [], [], 5)[0]:
            process.kill(); process.communicate()
            raise RuntimeError(f'{mode}: interrupt request did not enter')
        assert json.loads(process.stdout.readline()) == {'signal_ready': True}
        process.send_signal(signal.SIGINT)
        process.stdin.close()
        process.stdin = None
        try:
            stdout,stderr = process.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            process.kill(); process.communicate()
            raise
        assert process.returncode == 0 and not stderr and json.loads(stdout)['error']=='Interrupt', (mode,stdout,stderr)
        interrupts[mode] = json.loads(stdout)
    return {'intentional_fault_detection':capabilities,'whole_unit_rejections':failures,'interrupts':interrupts}


def verify(image, cpu):
    lines = corpus()
    text = '\n'.join(lines)+'\n'
    references = {}
    for jit in ('off', 'yjit'):
        refs = execute(image, ['ruby', '--yjit' if jit == 'yjit' else '--disable-yjit', 'tests/owned_runtime_reference.rb'], text, cpu)
        assert len(refs) == len(lines)
        references[jit] = refs
    assert references['off'] == references['yjit']
    results = {}
    for base in (BASE, BASE+'-sanitized'):
        for mode in ('generic', 'leaf', 'uncached', 'native', 'inline'):
            actual = execute(image, [base+'/tumbler_owned', mode], text, cpu,
                             {'ASAN_OPTIONS': 'detect_leaks=1:halt_on_error=1', 'UBSAN_OPTIONS': 'halt_on_error=1:print_stacktrace=1'})
            assert len(actual) == len(lines), (base, mode, len(actual), len(lines))
            for index, (expected, observed) in enumerate(zip(references['off'], actual)):
                assert expected == observed, (base, mode, index, lines[index], expected, observed)
            results[f'{base}/{mode}'] = len(lines)
    # Allocation and invalidation contracts are tested independently of timing.
    probe = ['save 0 identity s:61', 'call render v:0', 'call render_size v:0', 'collect', 'stats',
             'call render v:0', 'stats', 'call render_size v:0', 'stats',
             'define step alternate_step', 'call render_size v:0', 'stats',
             'define decorate alternate_decorate', 'call render_size v:0', 'stats']
    records = execute(image, [BASE+'/tumbler_owned', 'native'], '\n'.join(probe)+'\n', cpu)
    a,b,c,d,e = [records[i] for i in (4,6,8,11,14)]
    assert b['allocations']-a['allocations'] == 1
    assert c['allocations']-b['allocations'] == 0
    assert c['guard_scans'] == a['guard_scans']
    assert d['guard_scans'] == c['guard_scans']+1 # unrelated mutation recertifies
    assert e['generic_calls'] > d['generic_calls'] # relevant mutation invalidates
    cache = {}
    for mode in ('native','uncached','generic'):
        records = execute(image, [BASE+'/tumbler_owned', mode], 'call chain n:4\n'*64+'stats\n', cpu)
        stats = records[-1]
        assert stats['root_frames'] == stats['frame_depth'] == 0
        if mode == 'native': assert stats['guard_scans'] == 1 and stats['cache_hits'] == 63
        if mode == 'uncached': assert stats['guard_scans'] == 64 and stats['cache_hits'] == 0
        if mode == 'generic': assert stats['native_calls'] == stats['guard_scans'] == 0
        cache[mode] = stats
    tagged = execute(image,[BASE+'/tumbler_owned','native'],
                     'call identity s:61\ncall identity n:'+str(10**300)+'\ncall identity c:0\nstats\n',cpu)[-1]
    assert tagged['native_calls'] == 3 and tagged['generic_calls'] == 0
    failure_roots = execute(image,[BASE+'-sanitized/tumbler_owned','native'],
                            'call snapshot c:6 s:61\ncollect\nstats\ncall render s:61\ncollect\nstats\n',cpu)[-1]
    assert failure_roots['root_frames'] == failure_roots['frame_depth'] == 0
    bounded = execute(image,[BASE+'-sanitized/tumbler_owned','native'],
                      'call identity '+' '.join(['n:1']*25)+'\ncall identity s:0g\ncall identity c:7\ncall product s:61 n:3\n',cpu)
    assert [record['error'] for record in bounded] == ['ArgumentError']*3+['TumblerUnsupportedOperand']
    binary = ROOT/BASE/'tumbler_owned'
    dependencies = run(command(image, ['readelf', '-d', BASE+'/tumbler_owned']), True).stdout
    assert 'There is no dynamic section' in dependencies
    safety = safety_probes(image,cpu)
    return {'differential_per_mode': results, 'differential_comparisons': sum(results.values()),
            'corpus_sha256': hashlib.sha256(text.encode()).hexdigest(), 'reference_jits': list(references),
            'sanitizers': ['address', 'undefined', 'leak'], 'allocation_contracts': {'render': 1, 'render_size': 0},
            'dispatch_contracts': cache, 'elf_dynamic_dependencies': dependencies, 'binary_bytes': binary.stat().st_size,
            'safety_probes':safety, 'tagged_return_contract':tagged, 'error_root_cleanup':failure_roots,
            'bounded_protocol_and_operand_rejections':bounded}


def benchmark(image, cpu, repeat):
    scenarios = [('identity-integer', 5_000_000, ['n:7']), ('identity-string', 1_000_000, [string(b'x'*64)]),
                 ('chain', 5_000_000, ['n:7']), ('fold', 100_000, ['n:7', 'n:512']),
                 ('render-small', 500_000, [string(b'x'*64)]), ('render-size-small', 1_000_000, [string(b'x'*64)]),
                 ('render-large', 100_000, [string(b'x'*8192)]), ('render-size-large', 1_000_000, [string(b'x'*8192)])]
    modes = ['ruby','generic','uncached','native']
    samples = []
    for name,count,tokens in scenarios:
        method = 'identity' if name.startswith('identity-') else 'render_size' if name.startswith('render-size') else 'render' if name.startswith('render-') else name
        for repetition in range(repeat):
            for mode in modes[repetition%4:]+modes[:repetition%4]:
                # The standalone executable has no JIT. Match the one reference
                # run to these samples, and measure both Ruby modes separately.
                jits = ('off','yjit') if mode == 'ruby' else ('none',)
                for jit in jits:
                    argv = ['ruby', '--yjit' if jit == 'yjit' else '--disable-yjit', 'tests/owned_runtime_reference.rb'] if mode == 'ruby' else [BASE+'/tumbler_owned',mode]
                    sample = execute(image, argv+['benchmark', method, str(count)]+tokens, cpu=cpu)[-1]
                    sample.update(scenario=name, repetition=repetition, jit=jit, cpu_affinity=str(cpu))
                    samples.append(sample)
                    print(json.dumps({key:sample[key] for key in ('scenario','mode','jit','repetition','cpu_seconds','allocated_objects')}), flush=True)
    summaries = {}
    for name,_,_ in scenarios:
        subset = [s for s in samples if s['scenario']==name]
        assert len({s['checksum'] for s in subset}) == 1, name
        summary = {}
        for mode,jit in [('ruby','off'),('ruby','yjit'),('generic','none'),('uncached','none'),('native','none')]:
            group = [s for s in subset if s['mode']==mode and s['jit']==jit]
            summary[mode+'/'+jit] = {key:statistics.median(s[key] for s in group) for key in ('cpu_seconds','wall_seconds','allocated_objects','rss_kib','peak_rss_kib')}
            summary[mode+'/'+jit]['cpu_range'] = [min(s['cpu_seconds'] for s in group), max(s['cpu_seconds'] for s in group)]
        summaries[name] = summary
    return {'repeat':repeat,'samples':samples,'summaries':summaries,'scope':'single-thread bounded fixture operations, not Rails or network throughput',
            'checksum_scope':'matched value checksum; semantic and identity verification performed separately',
            'measurement':'complete method entry, validation, execution, result and checksum; warmup excluded; shared host CPU affinity',
            'allocation_scope':'owned managed objects vs Ruby GC.stat objects; bookkeeping and object layouts differ',
            'driver_scope':'C outer loop for owned runtime; Ruby outer loop for reference. Both include equivalent checksum work, with different execution costs. Identity controls expose this floor; do not subtract them or call these compiler-only speedups.'}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action',choices=('build','verify','benchmark'))
    parser.add_argument('--cpu',type=int,default=4)
    parser.add_argument('--repeat',type=int,default=4)
    args=parser.parse_args()
    if args.repeat < 1 or args.cpu not in os.sched_getaffinity(0):
        parser.error('repeat must be positive and cpu must be in this process affinity')
    image=subprocess.check_output(['docker','image','inspect','--format','{{.Id}}',IMAGE],text=True).strip()
    if args.action=='build':
        for base,extra in [(BASE,[]),(BASE+'-sanitized',['--sanitize'])]:
            run(command(image,['ruby','compiler/owned_runtime.rb','tests/owned_runtime_fixture.rb',base]+extra,writable=True),True)
        print('Built optimized and ASan/UBSan executables.')
        return
    versions=run(command(image,['sh','-c', 'ruby --version && ruby -e \'gem "prism", "1.8.1"; require "prism"; puts "Prism #{Prism::VERSION}"\' && clang --version && gcc --version && opt --version && uname -a']),True).stdout
    report={'schema_version':1,'date':datetime.now(timezone.utc).date().isoformat(),'image':image,'cpu':args.cpu,'runtime_versions':versions,
            'source_hashes':{name:digest(ROOT/name) for name in SOURCES}}
    report['results']=verify(image,args.cpu) if args.action=='verify' else benchmark(image,args.cpu,args.repeat)
    target=ROOT/'benchmarks/results'/f'owned-runtime-{args.action}.json'
    target.parent.mkdir(parents=True,exist_ok=True)
    target.write_text(json.dumps(report,indent=2)+'\n')
    print(target)
    if args.action=='verify': print(json.dumps(report['results'],indent=2))


if __name__=='__main__':
    main()
