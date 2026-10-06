#!/usr/bin/env python3
"""Isolate container buffer allocator calls, CPU, and retained spill storage."""
import argparse,json,os,statistics,subprocess
import owned_bindings as bindings
import owned_checkpoints as checkpoints
import owned_activations as activations
import owned_blocks as blocks
from owned_runtime import execute,string
from owned_writer import SAN_ENV
from rails_milestone import ROOT,IMAGE,run
from semantic import command,digest

BASE='build/owned-allocations'
SOURCE='work/owned-allocation-fixture.rb'
REF_ENV={'TUMBLER_OWNED_FIXTURE':'../'+SOURCE.removesuffix('.rb')}
PATHS=bindings.PATHS+['tests/owned_allocation_cases.rb','tests/owned_allocation_roots.c','tools/owned_allocations.py']
POLICIES=('native','inline','inline-small')

def assemble():
    checkpoints.assemble()
    source=(ROOT/checkpoints.SOURCE).read_text()
    extra=(ROOT/'tests/owned_allocation_cases.rb').read_text().split('class OwnedRuntimeFixture\n',1)[1]
    (ROOT/SOURCE).write_text(source[:-4]+extra)

def corpus():
    lines=checkpoints.corpus()
    for value in ('nil','false','n:0',f'n:{2**128}',string(b''),string(b'abc'),string('λ🍪'.encode()),string(b'\0\xff'),string(b'a',True),string(b'x'*8192)):
        lines += ['stress 1']
        lines += [f'call {method} {value}' for method in ('container_exact','container_nested','container_large','container_large_grow','container_hash_grow')]
        for count in (0,1,2,4,32,64):
            lines += [f'call {method} {value} n:{count}' for method in ('container_grow','container_empty_grow')]
        lines += [f'call container_alias {value} c:{hook}' for hook in (0,4,6)]
        lines += ['forget','collect','stress 0']
    return lines

def build(image):
    assemble()
    for suffix,flags in (('',[]),('-sanitized',['--sanitize'])):
        run(command(image,['ruby','compiler/owned_runtime.rb',SOURCE,BASE+suffix,'--live-bindings',*flags],writable=True),True)
        include='-DTUMBLER_STREAM_PROGRAM="../'+BASE+suffix+'/program.c"'
        link=['-O1','-g','-fsanitize=address,undefined','-fno-omit-frame-pointer','-fno-sanitize-link-runtime','-lasan','-lubsan'] if suffix else ['-O3','-static']
        run(command(image,['clang','-Wall','-Wextra','-Werror','-Iruntime',include,'runtime/owned_runtime.c','tests/owned_stream_driver.c',*link,'-o',BASE+suffix+'/stream_driver'],writable=True),True)

def roots(image,cpu):
    output='work/owned-allocation-roots'
    run(command(image,['clang','-O1','-g','-Wall','-Wextra','-Werror','-Iruntime','-fsanitize=address,undefined','-fno-omit-frame-pointer','runtime/owned_runtime.c','tests/owned_allocation_roots.c','-fno-sanitize-link-runtime','-lasan','-lubsan','-o',output],writable=True),True)
    return execute(image,[output],cpu=cpu,env=SAN_ENV)

def verify(image,cpu):
    assemble();lines=corpus()
    old=(activations.BASE,activations.SOURCE,activations.REF_ENV,activations.assemble,activations.corpus,blocks.MODES,blocks.command)
    def allocation_command(image,argv,*args,**kwargs):
        if argv[:2]==['ruby','compiler/owned_runtime.rb']:argv=argv+['--live-bindings']
        return command(image,argv,*args,**kwargs)
    try:
        activations.BASE=BASE;activations.SOURCE=SOURCE;activations.REF_ENV=REF_ENV
        activations.assemble=lambda:None;activations.corpus=lambda:lines
        blocks.MODES=old[-2]+('inline','inline-small');blocks.command=allocation_command
        wrapper='work/allocation-binding-roots.c'
        (ROOT/wrapper).write_text('#define TUMBLER_STREAM_PROGRAM "../'+BASE+'/program.c"\n#define REGISTER_LAYOUT 1\n#include "../tests/owned_checkpoint_roots.c"\n')
        result=activations.verify(image,cpu,roots_source=wrapper)
        for suffix in ('','-sanitized'):
            for mode in ('inline','inline-small'):
                result['rack']+=execute(image,['ruby','tests/owned_stream_rack.rb',BASE+suffix+'/stream_driver',mode],cpu=cpu,env=SAN_ENV)
        result['container_root_probes']=roots(image,cpu)
        contracts={}
        for method,expected in [('container_exact',[1,0,0]),('container_large',[1,0,1]),('container_large_grow',[2,1,2])]:
            contracts[method]={}
            for mode,buffers in zip(POLICIES,expected):
                rows=execute(image,[BASE+'/tumbler_owned',mode],'save 0 identity s:61\nstats\ncall '+method+' v:0\nstats\n',cpu)
                delta={k:rows[3][k]-rows[1][k] for k in ('allocations','cell_allocations','container_allocations')}
                assert delta=={'allocations':1,'cell_allocations':buffers,'container_allocations':1},(method,mode,delta)
                contracts[method][mode]=delta
        result['container_allocator_contracts']=contracts
        return result
    finally:
        activations.BASE,activations.SOURCE,activations.REF_ENV,activations.assemble,activations.corpus,blocks.MODES,blocks.command=old

def regressions(image,cpu):
    result=bindings.regressions(image,cpu,'base')
    # Exercise the new bounded policy on the complete existing graph corpus.
    import owned_graphs as graphs
    script='\n'.join(graphs.corpus())+'\n'
    reference=execute(image,['ruby','--yjit','tests/owned_runtime_reference.rb'],script,cpu)
    count=0
    for suffix in ('','-sanitized'):
        actual=execute(image,[graphs.BASE+suffix+'/tumbler_owned','inline-small'],script,cpu,SAN_ENV)
        assert actual==reference
        count+=len(actual)
    result['bounded_policy_graph_comparisons']=count
    return result

def benchmark(image,cpu,repeat,scale):
    samples=[]
    cases=[('stream-small','reuse',400000,['s:'+('78'*64),'s:','n:-1'],True),
           ('stream-large','reuse',60000,['s:'+('78'*8192),'s:','n:-1'],True),
           ('stream-failure','reuse',400000,['s:'+('78'*64),'s:','n:1'],True),
           ('fixed-small','container_exact',1000000,['s:78'],False),
           ('nested-small','container_nested',500000,['s:78'],False),
           ('grow-small','container_grow',200000,['s:78','n:8'],False),
           ('fixed-large','container_large',500000,['s:78'],False),
           ('grow-large','container_large_grow',500000,['s:78'],False),
           ('grow-empty','container_empty_grow',200000,['s:78','n:8'],False),
           ('grow-hash','container_hash_grow',400000,['s:78'],False)]
    for name,method,count,args,output in cases:
        for repetition in range(repeat):
            shift=repetition%3
            for mode in POLICIES[shift:]+POLICIES[:shift]:
                row=execute(image,[BASE+'/tumbler_owned',mode,'output-benchmark' if output else 'benchmark',method,str(count*scale),*args],cpu=cpu)[-1]
                row.update(scenario=name,repetition=repetition,variant=mode);samples.append(row)
                print(json.dumps({k:row[k] for k in ('scenario','variant','repetition','cpu_seconds','allocated_objects','cell_allocations')}),flush=True)
    summaries={}
    for name,_,_,_,output in cases:
        group=[s for s in samples if s['scenario']==name]
        assert len({(s['checksum'],s.get('output_hash'),s.get('output_bytes')) for s in group})==1,name
        summaries[name]={}
        for mode in POLICIES:
            selected=[s for s in group if s['variant']==mode]
            keys=('cpu_seconds','allocated_objects','cell_allocations','container_allocations','collections','peak_heap_bytes','retained_heap_bytes','rss_kib','peak_rss_kib')
            summaries[name][mode]={k:statistics.median(s[k] for s in selected) for k in keys}
            summaries[name][mode]['cpu_range']=[min(s['cpu_seconds'] for s in selected),max(s['cpu_seconds'] for s in selected)]
    return {'samples':samples,'summaries':summaries,'repeat':repeat,'iteration_scale':scale,
            'binary_sha256':digest(ROOT/BASE/'tumbler_owned'),'binary_bytes':(ROOT/BASE/'tumbler_owned').stat().st_size,
            'measurement':f'CPU {cpu}, shared host, fresh processes, rotated policies, 2000 warmup calls; one binary, same compiler/native execution and root strategy',
            'scope':'Container buffer allocation and in-memory streaming; no HTTP/Rails performance claim. Managed-object counts and buffer allocator calls are separate.'}

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action',choices=('build','roots','verify','regressions','benchmark'))
    parser.add_argument('--cpu',type=int,default=4);parser.add_argument('--repeat',type=int,default=4);parser.add_argument('--scale',type=int,default=1)
    a=parser.parse_args();assert a.cpu in os.sched_getaffinity(0) and a.repeat>0 and a.scale>0
    image=subprocess.check_output(['docker','image','inspect','--format','{{.Id}}',IMAGE],text=True).strip()
    if a.action=='build':build(image);return
    paths=PATHS
    if a.action=='regressions':paths=paths+[str(p.relative_to(ROOT)) for folder in ('tests','tools') for p in (ROOT/folder).iterdir() if p.suffix in ('.rb','.c','.py')]
    report={'schema_version':1,'date':'2026-10-06','image':image,'cpu':a.cpu,'source_hashes':{p:digest(ROOT/p) for p in dict.fromkeys(paths)},'fixture_sha256':digest(ROOT/SOURCE),
            'runtime_versions':run(command(image,['sh','-c','ruby --version && clang --version && ruby -rrack -e "puts Rack.release"']),True).stdout}
    report['results']=verify(image,a.cpu) if a.action=='verify' else roots(image,a.cpu) if a.action=='roots' else regressions(image,a.cpu) if a.action=='regressions' else benchmark(image,a.cpu,a.repeat,a.scale)
    suffix='-scale'+str(a.scale) if a.action=='benchmark' and a.scale!=1 else ''
    target=ROOT/'benchmarks/results'/f'owned-allocations-{a.action}{suffix}.json'
    target.write_text(json.dumps(report,indent=2)+'\n');print(target)

if __name__=='__main__':main()
