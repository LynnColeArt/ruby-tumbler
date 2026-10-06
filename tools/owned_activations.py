#!/usr/bin/env python3
"""Specialize VM activations into native control flow; verify and measure it."""
import argparse,json,os,re,statistics,subprocess
from pathlib import Path
import owned_blocks as blocks
from owned_runtime import execute,string
from owned_writer import SAN_ENV
from rails_milestone import ROOT,IMAGE,run
from semantic import command,digest

BASE='build/owned-activations'
SOURCE='work/owned-activation-fixture.rb'
REF_ENV={'TUMBLER_OWNED_FIXTURE':'../'+SOURCE.removesuffix('.rb')}
PATHS=blocks.PATHS+['tests/owned_activation_cases.rb','tests/owned_activation_roots.c','tools/owned_activations.py']
CONTROLS=('block-vm','native-blocks','native')

def assemble():
    stream=(ROOT/'tests/owned_stream_fixture.rb').read_text()
    extra=(ROOT/'tests/owned_activation_cases.rb').read_text()
    assert stream.endswith('end\n')
    extra=extra.split('class OwnedRuntimeFixture\n',1)[1]
    (ROOT/SOURCE).write_text(stream[:-4]+extra)

def build(image):
    assemble()
    for suffix,flags in [('',[]),('-sanitized',['--sanitize'])]:
        run(command(image,['ruby','compiler/owned_runtime.rb',SOURCE,BASE+suffix]+flags,writable=True),True)
    include='-DTUMBLER_STREAM_PROGRAM="../'+BASE+'/program.c"'
    for suffix,flags in [('', ['-O3','-static']),('-sanitized',['-O1','-g','-fsanitize=address,undefined','-fno-omit-frame-pointer','-fno-sanitize-link-runtime','-lasan','-lubsan'])]:
        run(command(image,['clang','-Wall','-Wextra','-Werror','-Iruntime',include,'runtime/owned_runtime.c','tests/owned_stream_driver.c',*flags,'-o',BASE+suffix+'/stream_driver'],writable=True),True)

def corpus():
    lines=blocks.corpus()
    for value in ('nil','false','n:0',f'n:{2**128}',string(b''),string(b'abc'),string('λ🍩'.encode()),string(b'\0\xff'),string(b'a',True),string(b'x'*8192)):
        for hook in (0,4,6,8,9):
            for fail in ('false','true'):
                lines += ['define synchronous synchronous',f'call native_protected {value} c:{hook} {fail}']
        lines += [f'call native_cleanup {value} {inner} {outer}' for inner in ('false','true') for outer in ('false','true')]
        lines += ['define synchronous synchronous']
    return lines

def verify(image,cpu,roots_source='tests/owned_activation_roots.c'):
    assemble()
    original=blocks.corpus;activation_corpus=corpus()
    blocks.BASE=BASE;blocks.REF_ENV=REF_ENV;blocks.MODES+=('block-vm','native-blocks')
    blocks.ROOTS_SOURCE=roots_source;blocks.ROOTS_KEY='native_activation_roots_and_unwind'
    blocks.corpus=lambda:activation_corpus
    try:
        result=blocks.verify(image,cpu)
    finally:
        blocks.corpus=original
    contracts={}
    script='save 0 identity s:61\nsave 1 identity s:\nstats\ncall reuse v:0 v:1 n:-1\nstats\n'
    for mode in CONTROLS:
        rows=execute(image,[BASE+'-sanitized/tumbler_owned',mode],script,cpu,SAN_ENV)
        contracts[mode]={k:rows[4][k]-rows[2][k] for k in ('allocations','instructions','generic_calls','native_activations')}
    assert [contracts[m]['allocations'] for m in CONTROLS]==[2,2,2],contracts
    assert [contracts[m]['instructions'] for m in CONTROLS]==[258,258,258],contracts
    assert [contracts[m]['generic_calls'] for m in CONTROLS]==[8,8,8],contracts
    assert [contracts[m]['native_activations'] for m in CONTROLS]==[0,3,8],contracts
    result['native_activation_contracts']=contracts
    manifest=json.loads((ROOT/BASE/'manifest.json').read_text())
    result['native_activation_definitions']=manifest['native_activations']
    assert all(p['compiled'] for p in manifest['native_activations'])
    for suffix in ('','-sanitized'):
        for mode in ('block-vm','native-blocks'):
            result['rack']+=execute(image,['ruby','tests/owned_stream_rack.rb',BASE+suffix+'/stream_driver',mode],cpu=cpu,env=SAN_ENV)
    result['native_roots']=result['roots']
    result['assembled_fixture_sha256']=digest(ROOT/SOURCE)
    return result

def profile(image,cpu):
    assemble();base='work/owned-activation-profile'
    run(command(image,['ruby','compiler/owned_runtime.rb',SOURCE,base,'--profile'],writable=True),True)
    header=(ROOT/'runtime/owned_runtime.h').read_text()
    opnames=re.search(r'enum \{ RT_INT,(.*?)RT_OP_COUNT \};',header,re.S).group(0)
    names=re.findall(r'RT_[A-Z_]+',opnames)[:-1]
    result={}
    script='save 0 identity s:61\nsave 1 identity s:\nstats\ncall reuse v:0 v:1 n:-1\nstats\n'
    for mode in CONTROLS:
        rows=execute(image,[base+'/tumbler_owned',mode],script,cpu)
        counts=[b-a for a,b in zip(rows[2]['opcode_counts'],rows[4]['opcode_counts'])]
        assert len(names)==len(counts) and sum(counts)==258
        result[mode]={'opcodes':dict(zip(names,counts)),'activation_calls':rows[4]['native_activations']-rows[2]['native_activations']}
    assert result['block-vm']['opcodes']==result['native']['opcodes']==result['native-blocks']['opcodes']
    return {'instruction_work':result,'scope':'Separate instrumented executable; counts logical operations, not CPU samples. Timed binaries omit histogram instrumentation.','hardware_sampling_used':False,'perf_event_paranoid':int(Path('/proc/sys/kernel/perf_event_paranoid').read_text())}

def benchmark(image,cpu,repeat):
    modes=list(CONTROLS)+['ruby-off','ruby-yjit'];samples=[]
    for name,count,word,fail in [('small',400000,b'x'*64,-1),('large',60000,b'x'*8192,-1),('producer-failure',400000,b'x'*64,1)]:
        for repetition in range(repeat):
            shift=repetition%len(modes)
            for mode in modes[shift:]+modes[:shift]:
                ruby=mode.startswith('ruby')
                argv=['ruby','--yjit' if mode=='ruby-yjit' else '--disable-yjit','tests/owned_runtime_reference.rb'] if ruby else [BASE+'/tumbler_owned',mode]
                row=execute(image,argv+['output-benchmark','reuse',str(count),string(word),'s:',f'n:{fail}'],cpu=cpu,env=REF_ENV if ruby else None)[-1]
                row.update(scenario=name,repetition=repetition,variant=mode);samples.append(row)
                print(json.dumps({k:row[k] for k in ('scenario','variant','repetition','cpu_seconds','allocated_objects')}),flush=True)
    summaries={}
    for name in ('small','large','producer-failure'):
        group=[s for s in samples if s['scenario']==name]
        assert len({(s['checksum'],s['output_hash'],s['output_bytes']) for s in group})==1,name
        summaries[name]={}
        for mode in modes:
            selected=[s for s in group if s['variant']==mode];keys=['cpu_seconds','allocated_objects','rss_kib','peak_rss_kib']
            if not mode.startswith('ruby'):keys+=['peak_heap_bytes','retained_heap_bytes','collections']
            summaries[name][mode]={k:statistics.median(s[k] for s in selected) for k in keys}
            summaries[name][mode]['cpu_range']=[min(s['cpu_seconds'] for s in selected),max(s['cpu_seconds'] for s in selected)]
    return {'samples':samples,'summaries':summaries,'repeat':repeat,'binary_bytes':(ROOT/BASE/'tumbler_owned').stat().st_size,
            'measurement':f'CPU {cpu} shared host; rotated fresh processes; 2000 warmup calls; same executable, driver, heap, guards and logical instruction budget for VM/native activation controls',
            'scope':'In-memory compiled component; Ruby uses a different outer driver. No HTTP or Rails performance claim.'}

def main():
    parser=argparse.ArgumentParser(description=__doc__);parser.add_argument('action',choices=('build','verify','profile','benchmark'));parser.add_argument('--cpu',type=int,default=4);parser.add_argument('--repeat',type=int,default=4);a=parser.parse_args()
    assert a.cpu in os.sched_getaffinity(0) and a.repeat>0
    image=subprocess.check_output(['docker','image','inspect','--format','{{.Id}}',IMAGE],text=True).strip()
    if a.action=='build':build(image);return
    report={'schema_version':1,'date':'2026-10-05','image':image,'cpu':a.cpu,'source_hashes':{path:digest(ROOT/path) for path in PATHS}}
    report['runtime_versions']=run(command(image,['sh','-c','ruby --version && clang --version && ruby -rrack -e "puts Rack.release"']),True).stdout
    report['results']=verify(image,a.cpu) if a.action=='verify' else profile(image,a.cpu) if a.action=='profile' else benchmark(image,a.cpu,a.repeat)
    target=ROOT/'benchmarks/results'/f'owned-activations-{a.action}.json';target.write_text(json.dumps(report,indent=2)+'\n');print(target)
if __name__=='__main__':main()
