#!/usr/bin/env python3
"""Automatic block borrowing through live compiler-owned object receivers."""
import argparse,json,os,random,statistics,subprocess
from owned_runtime import execute,SOURCES
from owned_writer import SAN_ENV
from rails_milestone import ROOT,IMAGE,run
from semantic import command,digest

BASE='build/owned-object-borrow'
SOURCE='tests/owned_object_borrow_fixture.rb'
OWNER='BorrowHarness'
REFERENCE={'TUMBLER_OBJECT_FIXTURE':'owned_object_borrow_fixture','TUMBLER_OBJECT_CLASSES':'BorrowWorker,BorrowDerived,BorrowKeeper,BorrowHarness'}
MODES=('generic-uncached','generic','uncached','native','object-fast','object-borrow-vm','object-borrow','object-borrow-fast')
BENCHMARK_MODES=('native','object-borrow','object-fast','object-borrow-fast','ruby-off','ruby-yjit')
PATHS=SOURCES+[SOURCE,'tests/owned_object_borrow_roots.c','tests/owned_objects_reference.rb','tools/owned_object_borrow.py','compiler/owned_checkpoints.rb']

def build(image,cpu):
    results={}
    for suffix,flags in [('',[]),('-sanitized',['--sanitize'])]:
        result=run(command(image,['ruby','compiler/owned_runtime.rb',SOURCE,BASE+suffix,'--objects','--live-bindings',*flags],writable=True,cpu=cpu),True)
        manifest=json.loads(result.stdout.splitlines()[-1])
        assert all(a['compiled'] and a['placement']['layout']=='registers' for a in manifest['native_activations'])
        sites=[(m['name'],m['escape']) for m in manifest['methods'] if m['escape']['elided']]
        assert sites and not next(m for m in manifest['methods'] if m['name']=='BorrowHarness#through_iterator')['escape']['elided']
        argv=['clang','-O1','-g','-Wall','-Wextra','-Werror','-Wno-override-module','-Iruntime',f'-DOBJECT_PROGRAM="../{BASE+suffix}/program.c"','tests/owned_object_borrow_roots.c','runtime/owned_runtime.c',BASE+suffix+'/methods.ll','-o',BASE+suffix+'/roots']
        argv+=['-fsanitize=address,undefined','-fno-omit-frame-pointer','-fno-sanitize-link-runtime','-lasan','-lubsan'] if flags else ['-static']
        run(command(image,argv,writable=True,cpu=cpu))
        results[suffix or 'optimized']={'methods':len(manifest['methods']),'closures':manifest['closure_bodies'],'borrow_sites':sites,'ivars':manifest['ivars'],'binary_bytes':(ROOT/(BASE+suffix)/'tumbler_owned').stat().st_size}
    return results

def corpus():
    rng=random.Random(71126)
    def call(name,*args):return 'call BorrowHarness#'+name+(' '+' '.join(args) if args else '')
    lines=[]
    for stress in (0,1):
        lines+=['stress '+str(stress)]
        for create in ('create','derived','keeper'):
            lines+=['save 0 BorrowHarness#'+create]
            for value in [0,-1,2**62-1,2**62,10**80,-10**80]+[rng.randrange(-1000,1000) for _ in range(15)]:
                for callback in (0,4,6):
                    lines += [call('consume','v:0','n:'+str(value),'c:'+str(callback)),call('cleanup','v:0','n:'+str(value),'c:'+str(callback))]
                lines += ['save 1 BorrowHarness#escape v:0 n:'+str(value),'save 2 BorrowHarness#second v:1','drop 1','collect',call('invoke','v:2','n:2'),call('drop','v:0'),'drop 2','collect']
            lines += ['save 1 BorrowHarness#shared v:0 n:5','save 2 BorrowHarness#first v:1','save 3 BorrowHarness#second v:1','drop 1','collect',call('invoke','v:2','n:3'),call('invoke','v:3','n:4'),call('drop','v:0'),'forget','drop 2','drop 3','collect']
    lines+=['stress 1','save 0 BorrowHarness#create']
    for _ in range(12):
        for body in ('with','twice','keeper','wrong_arity'):
            lines += ['define BorrowWorker#with BorrowWorker#'+body,call('consume','v:0','n:5','c:4'),call('escape','v:0','n:5')]
        lines += ['define BorrowWorker#with BorrowWorker#with','visibility BorrowWorker#with private',call('consume','v:0','n:5','c:4'),'visibility BorrowWorker#with public',call('consume','v:0','n:5','c:4')]
    lines += ['save 1 BorrowHarness#derived','remove BorrowDerived#with',call('consume','v:1','n:5','c:4'),'define BorrowDerived#with BorrowDerived#with',call('consume','v:1','n:5','c:4'),call('private_call','v:0','n:5'),call('consume','nil','n:5','c:4')]
    lines += ['save 1 BorrowHarness#through_iterator v:0 n:5','save 2 BorrowHarness#second v:1','drop 1','collect',call('invoke','v:2','n:2'),call('drop','v:0')]
    for source in ('s:61','s:'+('78'*65536)):
        lines += [call('write','s:',source),call('consume','v:0',source,'c:4')]
    for mode in ('changed','original private','original'):
        lines += ['core + '+mode,call('small','n:5'),call('consume','v:0','n:5','c:4')]
    lines += [call('failure','n:5'),call('ephemeral','n:5','c:4'),'forget','drop 0','drop 1','drop 2','collect']
    return lines

def verify(image,cpu):
    lines=corpus();script='\n'.join(lines)+'\n'
    refs=[execute(image,['ruby',*flags,'tests/owned_objects_reference.rb'],script,cpu,REFERENCE) for flags in ([],['--yjit'])]
    assert refs[0]==refs[1]
    count=0
    for suffix in ('','-sanitized'):
        for mode in MODES:
            actual=execute(image,[BASE+suffix+'/tumbler_owned',mode],script,cpu,SAN_ENV)
            assert len(actual)==len(refs[0])
            for i,(got,want) in enumerate(zip(actual,refs[0])):assert got==want,(suffix,mode,i,lines[i],got,want)
            count+=len(actual)
    probes={suffix or 'optimized':execute(image,[BASE+suffix+'/roots'],cpu=cpu,env=SAN_ENV) for suffix in ('','-sanitized')}
    contracts={}
    for mode in ('native','object-borrow','object-fast','object-borrow-fast'):
        rows=execute(image,[BASE+'/tumbler_owned',mode],'call BorrowHarness#small n:5\nstats\n',cpu)
        s=rows[-1];borrow='borrow' in mode
        assert s['object_borrow_calls']==int(borrow) and s['object_borrow_fallbacks']==int(not borrow)
        # Baseline construction allocates entry+worker; the call adds one cell and closure only in heap mode.
        assert s['allocations']==(2 if borrow else 4)
        assert not s['frame_depth'] and not s['root_frames']
        contracts[mode]=s
    # Exceed the shared closure-table budget in one transformed method, then
    # prove a later method still uses the rolled-back site/closure IDs correctly.
    source='work/owned-object-borrow-budget.rb';output='work/owned-object-borrow-budget'
    call='BorrowWorker.new.with(value) { |item| item }; '
    text='class BorrowWorker; def with(value); yield(value); end; end; class BudgetHost; def large(value); '+call*100+'end; def good(value); '+call+'end; def other(value); '+call*80+'end; end\n'
    (ROOT/source).write_text(text)
    run(command(image,['ruby','compiler/owned_runtime.rb',source,output,'--objects','--live-bindings'],writable=True,cpu=cpu),True)
    manifest=json.loads((ROOT/output/'manifest.json').read_text())
    plans={m['name']:m['escape'] for m in manifest['methods']}
    assert plans['BudgetHost#large'].get('fallback') and not plans['BudgetHost#large']['elided']
    assert plans['BudgetHost#good']['elided']
    budget={}
    for mode in ('native','object-borrow'):
        rows=execute(image,[output+'/tumbler_owned',mode],'call BudgetHost#good n:7\nstats\n',cpu)
        assert rows[0]['value']=='7' and rows[-1]['object_borrow_calls']==int(mode=='object-borrow')
        assert not rows[-1]['root_frames'] and not rows[-1]['frame_depth'];budget[mode]=rows
    return {'operations':len(lines),'modes':MODES,'comparisons':count,'root_probes':probes,'allocation_contracts':contracts,
            'resource_rollback':{'source_sha256':digest(ROOT/source),'plans':plans,'execution':budget}}

def benchmark(image,cpu,repeat,scale):
    cases=[('small','small',200000,['n:5']),('large-buffer','write',50000,['s:','s:'+('78'*8192)]),('failure','failure',200000,['n:5'])]
    samples=[]
    for scenario,method,count,args in cases:
        count*=scale
        for repetition in range(repeat):
            shift=repetition%len(BENCHMARK_MODES)
            for mode in BENCHMARK_MODES[shift:]+BENCHMARK_MODES[:shift]:
                argv=([BASE+'/tumbler_owned',mode] if not mode.startswith('ruby') else ['ruby',*(['--yjit'] if mode=='ruby-yjit' else []),'tests/owned_objects_reference.rb'])
                row=execute(image,argv+['benchmark',OWNER+'#'+method,str(count),*args],cpu=cpu,env=REFERENCE if mode.startswith('ruby') else None)[-1]
                if not mode.startswith('ruby'):
                    borrow='borrow' in mode
                    assert row['object_borrow_calls']==(count if borrow else 0)
                    assert row['object_borrow_fallbacks']==(0 if borrow else count)
                    assert row['allocated_objects']==(0 if borrow else count*2)
                row.update(scenario=scenario,variant=mode,repetition=repetition,iterations=count,argument_bytes=[len(a[2:])//2 if a.startswith('s:') else None for a in args])
                samples.append(row);print(json.dumps({k:row[k] for k in ('scenario','variant','repetition','cpu_seconds','allocated_objects')}),flush=True)
    summaries={}
    for scenario,_,_,_ in cases:
        selected=[s for s in samples if s['scenario']==scenario];assert len({s['checksum'] for s in selected})==1
        summaries[scenario]={}
        for mode in BENCHMARK_MODES:
            group=[s for s in selected if s['variant']==mode]
            keys=('cpu_seconds','allocated_objects','collections','rss_kib','peak_rss_kib','peak_heap_bytes','retained_heap_bytes','object_borrow_calls','object_borrow_fallbacks','object_borrow_promotions')
            row={k:statistics.median(s[k] for s in group) for k in keys if k in group[0]}
            row['cpu_range']=[min(s['cpu_seconds'] for s in group),max(s['cpu_seconds'] for s in group)]
            row['peak_rss_range']=[min(s['peak_rss_kib'] for s in group),max(s['peak_rss_kib'] for s in group)]
            summaries[scenario][mode]=row
    size=run(command(image,['llvm-size','--format=berkeley',BASE+'/tumbler_owned']),True).stdout.strip().splitlines()[-1]
    return {'samples':samples,'summaries':summaries,'warmup':2000,'repeat':repeat,'scale':scale,'footprint':dict(zip(('text_bytes','data_bytes','bss_bytes'),map(int,size.split()[:3])),file_bytes=(ROOT/BASE/'tumbler_owned').stat().st_size),
            'measurement':'Same static LLVM default<O3> executable; borrowing crossed with leaf/primitive specialization; rotating fresh processes on pinned CPU, no overlapping builds/tests.',
            'scope':'In-memory unchanged Ruby component; reused output buffer; Ruby outer driver differs. No HTTP/Rails performance claim.'}

def main():
    parser=argparse.ArgumentParser(description=__doc__);parser.add_argument('action',choices=('build','verify','benchmark'))
    parser.add_argument('--cpu',type=int,default=4);parser.add_argument('--repeat',type=int,default=6);parser.add_argument('--scale',type=int,default=1)
    args=parser.parse_args();assert args.cpu in os.sched_getaffinity(0) and args.repeat>0 and args.scale>0
    image=subprocess.check_output(['docker','image','inspect','--format','{{.Id}}',IMAGE],text=True).strip()
    result=globals()[args.action](image,args.cpu) if args.action!='benchmark' else benchmark(image,args.cpu,args.repeat,args.scale)
    report={'schema_version':1,'date':'2026-10-11','image':image,'cpu':args.cpu,'binary_sha256':digest(ROOT/BASE/'tumbler_owned'),'runtime_versions':run(command(image,['sh','-c','ruby --version && clang --version && ruby -rrack -e "puts Rack.release"']),True).stdout,'source_hashes':{p:digest(ROOT/p) for p in PATHS},'result':result}
    dest=ROOT/'benchmarks/results'/('owned-object-borrow-'+args.action+'.json');dest.write_text(json.dumps(report,indent=2)+'\n');print(json.dumps(result,indent=2))
if __name__=='__main__':main()
