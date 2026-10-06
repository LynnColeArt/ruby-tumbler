#!/usr/bin/env python3
"""Compare repeated register snapshots with proven immediate omission and colored root reuse."""
import argparse,json,os,statistics,subprocess
import importlib
import owned_activations as activations
import owned_blocks as blocks
from owned_runtime import execute,string
from owned_writer import SAN_ENV
from rails_milestone import ROOT,IMAGE,run
from semantic import command,digest

BASE='build/owned-checkpoints'
SOURCE='work/owned-checkpoint-fixture.rb'
REF_ENV={'TUMBLER_OWNED_FIXTURE':'../'+SOURCE.removesuffix('.rb')}
PATHS=activations.PATHS+['compiler/owned_registers.rb','tests/owned_register_cases.rb','tests/owned_register_roots.c','tools/owned_registers.py','compiler/owned_checkpoints.rb','tests/owned_checkpoint_cases.rb','tests/owned_checkpoint_roots.c','tools/owned_checkpoints.py']
original_assemble=activations.assemble
original_corpus=activations.corpus

def assemble():
    original_assemble()
    stream=(ROOT/activations.SOURCE).read_text()
    extra=(ROOT/'tests/owned_register_cases.rb').read_text().split('class OwnedRuntimeFixture\n',1)[1]
    combined=stream[:-4]+extra
    addition=(ROOT/'tests/owned_checkpoint_cases.rb').read_text().split('class OwnedRuntimeFixture\n',1)[1]
    (ROOT/SOURCE).write_text(combined[:-4]+addition)

def corpus():
    lines=original_corpus()
    for value in ('nil','false','n:0',f'n:{2**128}',string(b''),string(b'abc'),string('λ🍪'.encode()),string(b'\0\xff'),string(b'a',True),string(b'x'*8192)):
        for hook in (0,4,6,8,9):
            lines += ['define synchronous synchronous',f'call checkpoint_dead {value} c:{hook}',
                      f'call checkpoint_rescue {value} c:{hook} false',f'call checkpoint_rescue {value} c:{hook} true',
                      f'call checkpoint_binding {value} c:{hook}',f'call checkpoint_loop {value} n:4 c:{hook}']
        lines += ['define synchronous keeper',f'save 0 checkpoint_binding {value} c:4','collect',
                  'define synchronous synchronous','drop 0','forget','collect']
    for value in (string(b'abc'),string(b'x'*8192),'nil','n:0',f'n:{2**128}'):
        for hook in (0,4,6,8,9):
            for choose in ('false','true'):
                lines += [f'call checkpoint_transition {value} c:{hook} {choose}', f'call checkpoint_cache_join {value} c:{hook} {choose}', f'call checkpoint_exception_transition {value} c:{hook} {choose}']
            lines += [f'call checkpoint_recolor {value} c:{hook} n:{count}' for count in (0,1,4)]
    return lines

def build(image):
    assemble()
    for layout,extra in [('compact',['--compact-checkpoints']),('registers',['--register-activations'])]:
        for suffix,flags in [('',[]),('-sanitized',['--sanitize'])]:
            base=BASE+('-registers' if layout=='registers' else '')+suffix
            run(command(image,['ruby','compiler/owned_runtime.rb',SOURCE,base]+extra+flags,writable=True),True)
            include='-DTUMBLER_STREAM_PROGRAM="../'+base+'/program.c"'
            link=['-O1','-g','-fsanitize=address,undefined','-fno-omit-frame-pointer','-fno-sanitize-link-runtime','-lasan','-lubsan'] if suffix else ['-O3','-static']
            run(command(image,['clang','-Wall','-Wextra','-Werror','-Iruntime',include,'runtime/owned_runtime.c','tests/owned_stream_driver.c',*link,'-o',base+'/stream_driver'],writable=True),True)

def verify(image,cpu):
    assemble();lines=corpus();results={}
    old=(activations.BASE,activations.SOURCE,activations.REF_ENV,activations.assemble,activations.corpus,blocks.MODES)
    old_command=blocks.command
    try:
        activations.SOURCE=SOURCE;activations.REF_ENV=REF_ENV;activations.assemble=lambda:None;activations.corpus=lambda:lines
        for layout in ('compact','registers'):
            base=BASE+('-registers' if layout=='registers' else '')
            activations.BASE=base;blocks.MODES=old[-1]
            flag='--compact-checkpoints' if layout=='compact' else '--register-activations'
            def checkpoint_command(image,argv,*args,**kwargs):
                if argv[:2]==['ruby','compiler/owned_runtime.rb']:argv=argv+[flag]
                return command(image,argv,*args,**kwargs)
            blocks.command=checkpoint_command
            wrapper='work/checkpoint-root-'+layout+'.c'
            (ROOT/wrapper).write_text('#define TUMBLER_STREAM_PROGRAM "../'+base+'/program.c"\n#define REGISTER_LAYOUT 1\n#include "../tests/owned_checkpoint_roots.c"\n')
            results[layout]=activations.verify(image,cpu,roots_source=wrapper)
            assert all(p['placement']['layout']=='registers' and (p['placement'].get('checkpoint_strategy')=='colored-must-facts')==(layout=='compact') for p in results[layout]['native_activation_definitions'])
    finally:
        activations.BASE,activations.SOURCE,activations.REF_ENV,activations.assemble,activations.corpus,blocks.MODES=old
        blocks.command=old_command
    return results

def benchmark(image,cpu,repeat,scale=1):
    samples=[];modes=['native-registers','native-compact','block-vm','ruby-yjit']
    for name,count,word,fail in [('small',400000,b'x'*64,-1),('large',60000,b'x'*8192,-1),('producer-failure',400000,b'x'*64,1)]:
        count*=scale
        for repetition in range(repeat):
            shift=repetition%len(modes)
            for mode in modes[shift:]+modes[:shift]:
                base=BASE+'-registers' if mode=='native-registers' else BASE
                argv=['ruby','--yjit','tests/owned_runtime_reference.rb'] if mode=='ruby-yjit' else [base+'/tumbler_owned','block-vm' if mode=='block-vm' else 'native']
                row=execute(image,argv+['output-benchmark','reuse',str(count),string(word),'s:',f'n:{fail}'],cpu=cpu,env=REF_ENV if mode=='ruby-yjit' else None)[-1]
                row.update(scenario=name,repetition=repetition,variant=mode);samples.append(row)
                print(json.dumps({k:row[k] for k in ('scenario','variant','repetition','cpu_seconds','allocated_objects')}),flush=True)
    summaries={}
    for name in ('small','large','producer-failure'):
        group=[s for s in samples if s['scenario']==name]
        assert len({(s['checksum'],s['output_hash'],s['output_bytes']) for s in group})==1,name
        summaries[name]={}
        for mode in modes:
            selected=[s for s in group if s['variant']==mode]
            keys=['cpu_seconds','allocated_objects','rss_kib','peak_rss_kib']
            if mode!='ruby-yjit':keys+=['peak_heap_bytes','retained_heap_bytes','collections']
            summaries[name][mode]={k:statistics.median(s[k] for s in selected) for k in keys}
            summaries[name][mode]['cpu_range']=[min(s['cpu_seconds'] for s in selected),max(s['cpu_seconds'] for s in selected)]
    binaries=[BASE+'-registers/tumbler_owned',BASE+'/tumbler_owned']
    sizes=run(command(image,['llvm-size','--format=berkeley',*binaries]),True).stdout.strip().splitlines()[1:]
    footprint={mode:dict(zip(('text_bytes','data_bytes','bss_bytes'),map(int,line.split()[:3])),file_bytes=(ROOT/path).stat().st_size,binary_sha256=digest(ROOT/path)) for mode,path,line in zip(modes[:2],binaries,sizes)}
    return {'samples':samples,'summaries':summaries,'repeat':repeat,'iteration_scale':scale,'footprint':footprint,
            'measurement':f'CPU {cpu} shared host; rotated fresh processes; 2000 warmup calls; matched source/flags/driver/runtime; separate repeated/compact checkpoint executables',
            'scope':'In-memory compiled component; Ruby has a different outer driver. No HTTP or Rails performance claim.'}

def regressions(image,cpu,suite):
    # Rebuild earlier corpora with the new layout, including their compiled
    # safety/budget fixtures. Their existing root probes include these paths.
    names={'base':['owned_runtime','owned_graphs','owned_consumption'],
           'writer':['owned_writer','owned_consumption_shapes'],
           'closures':['owned_closures'],'escape':['owned_escape']}[suite]
    modules=[importlib.import_module(name) for name in names]
    originals={m:m.command for m in modules}
    def with_checkpoints(image,argv,*args,**kwargs):
        if argv[:2]==['ruby','compiler/owned_runtime.rb']:
            argv=argv+['--compact-checkpoints']
        return command(image,argv,*args,**kwargs)
    results={}
    try:
        for m in modules:m.command=with_checkpoints
        for m in modules:
            name=m.__name__
            if name=='owned_consumption_shapes':
                m.main();results[name]=json.loads((ROOT/'benchmarks/results/owned-consumption-shapes-verify.json').read_text())['results']
                continue
            if name=='owned_runtime':
                for suffix,flags in [('',[]),('-sanitized',['--sanitize'])]:
                    run(with_checkpoints(image,['ruby','compiler/owned_runtime.rb','tests/owned_runtime_fixture.rb',m.BASE+suffix]+flags,writable=True),True)
            elif hasattr(m,'build'):m.build(image)
            results[name]=m.verify(image,cpu)
    finally:
        for m,original in originals.items():m.command=original
    return {'activation_layout':'compact-checkpoints','suites':results}

def roots(image,cpu):
    results={}
    for layout in ('compact','registers'):
        base=BASE+('-registers' if layout=='registers' else '')
        wrapper='work/checkpoint-root-'+layout+'.c';output='work/checkpoint-root-'+layout
        (ROOT/wrapper).write_text('#define TUMBLER_STREAM_PROGRAM "../'+base+'/program.c"\n#define REGISTER_LAYOUT 1\n#include "../tests/owned_checkpoint_roots.c"\n')
        run(command(image,['clang','-O1','-g','-Wall','-Wextra','-Werror','-Iruntime','-fsanitize=address,undefined','-fno-omit-frame-pointer','runtime/owned_runtime.c',wrapper,'-fno-sanitize-link-runtime','-lasan','-lubsan','-o',output],writable=True),True)
        results[layout]=execute(image,[output],cpu=cpu,env=SAN_ENV)
    return results

def main():
    parser=argparse.ArgumentParser(description=__doc__);parser.add_argument('action',choices=('build','verify','benchmark','regressions','roots'));parser.add_argument('--suite',choices=('base','writer','closures','escape'),default='base');parser.add_argument('--cpu',type=int,default=4);parser.add_argument('--repeat',type=int,default=4);parser.add_argument('--scale',type=int,default=1);a=parser.parse_args()
    assert a.cpu in os.sched_getaffinity(0) and a.repeat>0 and a.scale>0
    image=subprocess.check_output(['docker','image','inspect','--format','{{.Id}}',IMAGE],text=True).strip()
    if a.action=='build':build(image);return
    paths=PATHS
    if a.action=='regressions':paths=paths+[str(p.relative_to(ROOT)) for folder in ('tests','tools') for p in (ROOT/folder).iterdir() if p.suffix in ('.rb','.c','.py')]
    report={'schema_version':1,'date':'2026-10-06','image':image,'cpu':a.cpu,'source_hashes':{p:digest(ROOT/p) for p in dict.fromkeys(paths)},'fixture_sha256':digest(ROOT/SOURCE),
            'runtime_versions':run(command(image,['sh','-c','ruby --version && clang --version && ruby -rrack -e "puts Rack.release"']),True).stdout}
    report['results']=verify(image,a.cpu) if a.action=='verify' else roots(image,a.cpu) if a.action=='roots' else regressions(image,a.cpu,a.suite) if a.action=='regressions' else benchmark(image,a.cpu,a.repeat,a.scale)
    suffix='-'+a.suite if a.action=='regressions' else '-scale'+str(a.scale) if a.action=='benchmark' and a.scale!=1 else ''
    target=ROOT/'benchmarks/results'/f'owned-checkpoints-{a.action}{suffix}.json';target.write_text(json.dumps(report,indent=2)+'\n');print(target)
if __name__=='__main__':main()
