#!/usr/bin/env python3
"""Receiver-based objects: Ruby differential behavior, roots, and dispatch cost."""
import argparse,json,os,random,statistics,subprocess
from owned_runtime import execute,SOURCES
from owned_writer import SAN_ENV
from rails_milestone import ROOT,IMAGE,run
from semantic import command,digest

BASE='build/owned-objects'
SOURCE='tests/owned_objects_fixture.rb'
PATHS=SOURCES+['compiler/owned_objects.rb','compiler/owned_checkpoints.rb','runtime/owned_objects.inc',SOURCE,'tests/owned_objects_reference.rb','tests/owned_objects_roots.c','tests/owned_objects_specialization.c','tests/owned_objects_rejections.rb','tools/owned_objects.py']
MODES=('generic-uncached','generic','uncached','native','object-leaves','object-primitives','object-fast','object-borrow-vm','object-borrow','object-borrow-fast')
BENCHMARK_MODES=('native','object-leaves','object-primitives','object-fast')

def build(image,cpu):
    results={}
    for suffix,flags in [('',[]),('-sanitized',['--sanitize'])]:
        result=run(command(image,['ruby','compiler/owned_runtime.rb',SOURCE,BASE+suffix,'--objects','--live-bindings',*flags],writable=True,cpu=cpu),True)
        manifest=json.loads(result.stdout.splitlines()[-1])
        assert all(a['compiled'] and a['placement']['layout']=='registers' for a in manifest['native_activations'])
        args=['clang','-O1','-g','-Wall','-Wextra','-Werror','-Wno-override-module','-DTUMBLER_PROFILE=1','-Iruntime',f'-DOBJECT_PROGRAM="../{BASE+suffix}/program.c"','tests/owned_objects_roots.c','runtime/owned_runtime.c',BASE+suffix+'/methods.ll','-o',BASE+suffix+'/roots']
        if flags:args+=['-fsanitize=address,undefined','-fno-omit-frame-pointer','-fno-sanitize-link-runtime','-lasan','-lubsan']
        else:args+=['-static']
        run(command(image,args,writable=True,cpu=cpu))
        results[suffix or 'optimized']={'methods':len(manifest['methods']),'closures':manifest['closure_bodies'],'classes':manifest['classes'],'ivars':manifest['ivars'],'binary_bytes':(ROOT/(BASE+suffix)/'tumbler_owned').stat().st_size}
    return results

def corpus():
    rng=random.Random(90217)
    lines=['call ObjectHarness#marker','save 4 ObjectHarness#default_constructor','call ObjectHarness#read v:4','call ObjectHarness#empty_constructor']
    def call(method,*args):return 'call ObjectHarness#'+method+(' '+' '.join(args) if args else '')
    lines+=['save 5 ObjectHarness#class_value','call ObjectHarness#frozen_object v:5','call ObjectHarness#same_class v:5','call ObjectHarness#class_name v:5']
    for stress in (0,1):
        lines+=['stress '+str(stress)]
        for value in [0,-1,2**62-1,2**62,2**128,-10**80]+[rng.randrange(-10000,10000) for _ in range(35)]:
            lines += [call('fresh_self','n:'+str(value))]
            lines+=['save 0 ObjectHarness#create n:'+str(value),'save 1 ObjectHarness#derived n:'+str(value)]
            lines += [call('read','v:0'),call('read','v:1'),call('construct','n:'+str(value)),call('bump','v:0','n:3'),call('bump','v:1','n:-2'),call('private_call','v:0'),call('self_private_call','v:1'),call('explicit_private_call','v:0','v:1'),call('missing','v:0')]
            lines+=['save 3 ObjectHarness#build_yield n:5',call('read','v:3'),call('invalid_constructor','v:0','v:1'),call('read','v:0'),call('read','v:1'),'save 2 ObjectHarness#callback v:0',call('invoke','v:2','n:1'),call('nested','v:0','v:1'),call('unwind','v:0','v:1'),call('read','v:0'),call('read','v:1'),call('same','v:0','v:0'),call('same','v:0','v:1'),call('link','v:0','v:1'),call('link','v:1','v:0'),'collect',call('other','v:0'),call('other','v:1'),call('freeze_object','v:0'),call('bump','v:0','n:1'),call('invoke','v:2','n:1'),'drop 0','collect',call('invoke','v:2','n:0'),'drop 1','drop 2','forget','collect']
    lines += ['save 6 ObjectHarness#empty_constructor',call('identity','v:6'),call('freeze_object','v:6'),call('frozen_object','v:6'),call('identity','v:6')]
    for value in ('s:61','f:6263','s:'+('78'*65536)):
        lines += ['stress 1','save 0 ObjectHarness#create '+value,call('between','v:0','c:4'),call('between','v:0','c:6'),call('read','v:0'),'forget','collect']
    # Warm positive/negative and inherited cache entries before every mutation.
    lines+=['stress 1','save 0 ObjectHarness#create n:5','save 1 ObjectHarness#derived n:6']
    for _ in range(30):
        lines += [call('read','v:0'),call('read','v:1'),'define Counter#value Counter#alternate',call('read','v:0'),call('read','v:1'),'remove DoubleCounter#value',call('read','v:1'),'visibility Counter#value private',call('read','v:0'),call('read','v:1'),'define Counter#value Counter#value',call('read','v:0'),call('read','v:1'),'define DoubleCounter#value DoubleCounter#value',call('read','v:1'),'visibility DoubleCounter#value private',call('read','v:1'),'visibility DoubleCounter#value public',call('read','v:1')]
    lines += ['define Counter#value DoubleCounter#value',call('read','v:0'),call('reinitialize','v:0','n:8'),'visibility Counter#initialize public',call('reinitialize','v:0','n:8'),'visibility Counter#initialize private',call('create'),call('derived'),call('create','n:1','n:2'),call('read','nil'),call('bump','v:0','s:61'),call('identity','s:61'),call('identity','n:'+str(10**80))]
    # Pure expression candidates must fall back before any intermediate overflow,
    # and retain current bodies, public arity, and nonnumeric operator overrides.
    for value in (2,-7,2**62-1,-2**62,2**62,10**80):
        for amount in (1,-1,3,2**62-1):
            lines += [call('formula','n:'+str(value),'n:'+str(amount),'n:2'),call('compare','n:'+str(value),'n:'+str(amount))]
    lines += ['save 0 ObjectHarness#create n:5','save 1 ObjectHarness#create v:0','define Counter#value Counter#alternate',call('read','v:1')]
    for mode in ('changed','original private','original'):
        lines += ['core + '+mode,call('read','v:0'),call('read','v:1'),call('formula','n:2','n:3','n:1'),call('compare','n:2','n:3')]
    lines += ['define Counter#value Counter#closure',call('read','v:0'),'define Counter#value Counter#add',call('read','v:0'),'define Counter#value Counter#value',call('read','v:0')]
    return lines

def verify(image,cpu):
    lines=corpus();script='\n'.join(lines)+'\n'
    refs=[execute(image,['ruby',*flags,'tests/owned_objects_reference.rb'],script,cpu) for flags in ([],['--yjit'])]
    assert refs[0]==refs[1]
    count=0
    for suffix in ('','-sanitized'):
        for mode in MODES:
            actual=execute(image,[BASE+suffix+'/tumbler_owned',mode],script,cpu,SAN_ENV)
            assert len(actual)==len(refs[0])
            for i,(got,want) in enumerate(zip(actual,refs[0])):
                assert got==want,(suffix,mode,i,lines[i],got,want)
            count+=len(actual)
    probes={suffix or 'optimized':execute(image,[BASE+suffix+'/roots'],cpu=cpu,env=SAN_ENV) for suffix in ('','-sanitized')}
    rejected=execute(image,['ruby','tests/owned_objects_rejections.rb'],cpu=cpu)
    return {'operations':len(lines),'modes':MODES,'comparisons':count,'root_probes':probes,'rejections':rejected}

def benchmark(image,cpu,repeat,scale):
    variants=(*BENCHMARK_MODES,'ruby-off','ruby-yjit')
    cases=[('monomorphic','benchmark_mono',5000,['n:7','n:512']),
           ('polymorphic','benchmark_poly',5000,['n:7','n:256']),
           ('construction','construct',250000,['n:7'])]
    samples=[]
    for scenario,method,count,args in cases:
        count *= scale
        target='ObjectHarness#'+method
        for repetition in range(repeat):
            shift=repetition%len(variants)
            for mode in variants[shift:]+variants[:shift]:
                argv=([BASE+'/tumbler_owned',mode,'benchmark',target,str(count),*args] if mode in MODES else
                      ['ruby',*(['--yjit'] if mode=='ruby-yjit' else []),'tests/owned_objects_reference.rb','benchmark',target,str(count),*args])
                row=execute(image,argv,cpu=cpu)[-1]
                if mode in BENCHMARK_MODES:
                    assert (row['object_leaf_calls']>0)==(mode in ('object-leaves','object-fast'))
                    assert (row['object_primitive_calls']>0)==(mode in ('object-primitives','object-fast'))
                    assert row['object_leaf_fallbacks']==0
                row.update(scenario=scenario,variant=mode,repetition=repetition,iterations=count,arguments=args)
                samples.append(row)
                print(json.dumps({k:row[k] for k in ('scenario','variant','repetition','cpu_seconds','allocated_objects')}),flush=True)
    summaries={}
    for scenario,_,_,_ in cases:
        selected=[s for s in samples if s['scenario']==scenario]
        assert len({s['checksum'] for s in selected})==1,scenario
        summaries[scenario]={}
        for mode in variants:
            group=[s for s in selected if s['variant']==mode]
            keys=('cpu_seconds','allocated_objects','collections','rss_kib','peak_rss_kib','peak_heap_bytes','retained_heap_bytes','lookup_scans','lookup_hits','lookup_cache_bytes','object_leaf_calls','object_leaf_fallbacks','object_primitive_calls')
            summary={k:statistics.median(s[k] for s in group) for k in keys if k in group[0]}
            summary['cpu_range']=[min(s['cpu_seconds'] for s in group),max(s['cpu_seconds'] for s in group)]
            summaries[scenario][mode]=summary
    size=run(command(image,['llvm-size','--format=berkeley',BASE+'/tumbler_owned']),True).stdout.strip().splitlines()[-1]
    footprint=dict(zip(('text_bytes','data_bytes','bss_bytes'),map(int,size.split()[:3])),file_bytes=(ROOT/BASE/'tumbler_owned').stat().st_size)
    manifest=json.loads((ROOT/BASE/'manifest.json').read_text())
    candidates={m['name']:m['object_leaf'] for m in manifest['methods'] if m['object_leaf']['eligible']}
    return {'samples':samples,'summaries':summaries,'warmup':2000,'repeat':repeat,'scale':scale,'footprint':footprint,'candidates':candidates,
            'measurement':'Same static LLVM default<O3> executable for four cached native controls; independent leaf/primitive switches; rotating fresh processes, pinned CPU, no overlapping builds/tests.',
            'scope':'In-memory object methods with matching checksums and rotating fresh processes. Different Ruby outer driver; no HTTP/Rails claim.'}

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action',choices=('build','verify','benchmark'))
    parser.add_argument('--cpu',type=int,default=4)
    parser.add_argument('--repeat',type=int,default=6)
    parser.add_argument('--scale',type=int,default=1)
    args=parser.parse_args()
    assert args.cpu in os.sched_getaffinity(0)
    assert args.repeat>0 and args.scale>0
    image=subprocess.check_output(['docker','image','inspect','--format','{{.Id}}',IMAGE],text=True).strip()
    result=globals()[args.action](image,args.cpu) if args.action!='benchmark' else benchmark(image,args.cpu,args.repeat,args.scale)
    report={'schema_version':1,'date':'2026-10-11','image':image,'cpu':args.cpu,'binary_sha256':digest(ROOT/BASE/'tumbler_owned'),'runtime_versions':run(command(image,['sh','-c','ruby --version && clang --version && ruby -rrack -e "puts Rack.release"']),True).stdout,'source_hashes':{p:digest(ROOT/p) for p in PATHS},'result':result}
    dest=ROOT/'benchmarks/results'/('owned-objects-'+args.action+'.json');dest.parent.mkdir(parents=True,exist_ok=True);dest.write_text(json.dumps(report,indent=2)+'\n')
    print(json.dumps(result,indent=2))
if __name__=='__main__':main()
