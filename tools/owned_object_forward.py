#!/usr/bin/env python3
"""Guarded forwarding of one borrowed environment across live method entries."""
import argparse,json,os,random,subprocess
import owned_object_borrow as borrow
from owned_runtime import execute,SOURCES
from owned_writer import SAN_ENV
from rails_milestone import ROOT,IMAGE,run
from semantic import command,digest

BASE='build/owned-object-forward'
SOURCE='tests/owned_object_forward_fixture.rb'
REFERENCE={'TUMBLER_OBJECT_FIXTURE':'owned_object_forward_fixture','TUMBLER_OBJECT_CLASSES':'ForwardWorker,ForwardDerived,ForwardKeeper,ForwardHarness'}
PATHS=SOURCES+[SOURCE,'tests/owned_object_forward_roots.c','tests/owned_objects_reference.rb','tools/owned_object_forward.py','tools/owned_object_borrow.py','compiler/owned_checkpoints.rb']

def build(image,cpu):
    results={}
    for suffix,flags in [('',[]),('-sanitized',['--sanitize'])]:
        result=run(command(image,['ruby','compiler/owned_runtime.rb',SOURCE,BASE+suffix,'--objects','--live-bindings',*flags],writable=True,cpu=cpu),True)
        manifest=json.loads(result.stdout.splitlines()[-1])
        assert all(a['compiled'] and a['placement']['layout']=='registers' for a in manifest['native_activations'])
        code=(ROOT/(BASE+suffix)/'program.c').read_text()
        # Extract the exact reviewed mask emitted for invocation-boundary checks.
        mask=int(code.split('static const RTProgram program = ')[1].split('UINT64_C(')[1].split(')')[0])
        reviewed=[m['name'] for i,m in enumerate(manifest['methods']) if mask & (1<<i)]
        assert all('ForwardWorker#'+name in reviewed for name in ('middle','outer','repeat','recursive','argument_effect','failing'))
        assert not any('ForwardWorker#'+name in reviewed for name in ('retaining','observing','exposing','aliasing','assigning','calling','capturing','forced','conditional','discarded'))
        argv=['clang','-O1','-g','-Wall','-Wextra','-Werror','-Wno-override-module','-Iruntime',f'-DOBJECT_PROGRAM="../{BASE+suffix}/program.c"','tests/owned_object_forward_roots.c','runtime/owned_runtime.c',BASE+suffix+'/methods.ll','-o',BASE+suffix+'/roots']
        argv+=['-fsanitize=address,undefined','-fno-omit-frame-pointer','-fno-sanitize-link-runtime','-lasan','-lubsan'] if flags else ['-static']
        run(command(image,argv,writable=True,cpu=cpu))
        results[suffix or 'optimized']={'methods':len(manifest['methods']),'closures':manifest['closure_bodies'],'reviewed':reviewed,'sites':[(m['name'],m['escape']) for m in manifest['methods'] if m['escape']['elided']]}
    return results

def corpus():
    rng=random.Random(71127);lines=[]
    def call(name,*args):return 'call ForwardHarness#'+name+(' '+' '.join(args) if args else '')
    for stress in (0,1):
        lines+=['stress '+str(stress)]
        for create in ('create','derived','keeper'):
            lines+=['save 0 ForwardHarness#'+create]
            for value in [0,-1,2**62-1,2**62,10**80,-10**80]+[rng.randrange(-100,100) for _ in range(12)]:
                for callback in (0,4,6):
                    lines += [call('chain','v:0','n:'+str(value),'c:'+str(callback)),call('repeated','v:0','n:'+str(value),'c:'+str(callback)),call('argument','v:0','n:'+str(value),'c:'+str(callback))]
                lines += ['save 1 ForwardHarness#chain v:0 n:'+str(value)+' c:4','save 2 ForwardHarness#second v:1','drop 1','collect',call('invoke','v:2','n:2'),call('drop','v:0'),'drop 2','collect']
            for depth in (0,1,3,16):lines += [call('recursive','v:0','n:'+str(depth))]
            lines += ['save 1 ForwardHarness#shared v:0 n:5 c:4','save 2 ForwardHarness#first v:1','save 3 ForwardHarness#second v:1','drop 1','collect',call('invoke','v:2','n:3'),call('invoke','v:3','n:4'),call('drop','v:0'),'forget','drop 2','drop 3','collect']
    lines+=['stress 1','save 0 ForwardHarness#create']
    for _ in range(8):
        for body in ('leaf','retaining','observing','exposing','assigning','calling','capturing','wrong_arity'):
            lines += ['define ForwardWorker#leaf ForwardWorker#'+body,call('chain','v:0','n:5','c:4'),call('repeated','v:0','n:5','c:4')]
        lines+=['define ForwardWorker#leaf ForwardWorker#leaf','visibility ForwardWorker#leaf private',call('chain','v:0','n:5','c:4'),'visibility ForwardWorker#leaf public']
        for body in ('aliasing','forced','conditional','discarded'):
            lines+=['define ForwardWorker#leaf ForwardWorker#observing','define ForwardWorker#middle ForwardWorker#'+body,call('chain','v:0','n:5','c:4'),call('chain','v:0','n:-1','c:4'),call('repeated','v:0','n:5','c:4'),call('explicit','v:0','n:5','c:4')]
        lines+=['define ForwardWorker#middle ForwardWorker#middle','define ForwardWorker#leaf ForwardWorker#leaf']
    lines += ['save 1 ForwardHarness#derived','remove ForwardDerived#leaf',call('chain','v:1','n:5','c:4'),'define ForwardDerived#leaf ForwardDerived#leaf',call('chain','v:1','n:5','c:4'),call('chain','nil','n:5','c:4'),call('inspect_block','v:0','n:5')]
    lines += ['define ForwardWorker#leaf ForwardWorker#capturing','save 1 ForwardHarness#chain v:0 n:5 c:4','save 2 ForwardHarness#second v:1','drop 1','collect',call('invoke','v:2','n:2'),call('invoke','v:2','n:3'),call('drop','v:0'),'drop 2','collect','define ForwardWorker#leaf ForwardWorker#leaf']
    for mode in ('changed','original private','original'):
        lines += ['core + '+mode,call('small','n:5'),call('chain','v:0','n:5','c:4')]
    lines += [call('write','s:','s:'+('78'*65536)),call('failure','n:5'),'forget','drop 0','drop 1','collect']
    return lines

def verify(image,cpu):
    lines=corpus();script='\n'.join(lines)+'\n'
    refs=[execute(image,['ruby',*flags,'tests/owned_objects_reference.rb'],script,cpu,REFERENCE) for flags in ([],['--yjit'])]
    assert refs[0]==refs[1];count=0
    for suffix in ('','-sanitized'):
        for mode in borrow.MODES:
            actual=execute(image,[BASE+suffix+'/tumbler_owned',mode],script,cpu,SAN_ENV)
            assert len(actual)==len(refs[0])
            for i,(got,want) in enumerate(zip(actual,refs[0])):assert got==want,(suffix,mode,i,lines[i],got,want)
            count+=len(actual)
    probes={suffix or 'optimized':execute(image,[BASE+suffix+'/roots'],cpu=cpu,env=SAN_ENV) for suffix in ('','-sanitized')}
    return {'operations':len(lines),'modes':borrow.MODES,'comparisons':count,'root_probes':probes}

def main():
    parser=argparse.ArgumentParser(description=__doc__);parser.add_argument('action',choices=('build','verify','benchmark'))
    parser.add_argument('--cpu',type=int,default=4);parser.add_argument('--repeat',type=int,default=6);parser.add_argument('--scale',type=int,default=1)
    args=parser.parse_args();assert args.cpu in os.sched_getaffinity(0) and args.repeat>0 and args.scale>0
    image=subprocess.check_output(['docker','image','inspect','--format','{{.Id}}',IMAGE],text=True).strip()
    borrow.BASE=BASE;borrow.SOURCE=SOURCE;borrow.REFERENCE=REFERENCE;borrow.OWNER='ForwardHarness'
    result=globals()[args.action](image,args.cpu) if args.action!='benchmark' else borrow.benchmark(image,args.cpu,args.repeat,args.scale)
    report={'schema_version':1,'date':'2026-10-11','image':image,'cpu':args.cpu,'binary_sha256':digest(ROOT/BASE/'tumbler_owned'),'runtime_versions':run(command(image,['sh','-c','ruby --version && clang --version && ruby -rrack -e "puts Rack.release"']),True).stdout,'source_hashes':{p:digest(ROOT/p) for p in PATHS},'result':result}
    dest=ROOT/'benchmarks/results'/('owned-object-forward-'+args.action+'.json');dest.write_text(json.dumps(report,indent=2)+'\n');print(json.dumps(result,indent=2))
if __name__=='__main__':main()
