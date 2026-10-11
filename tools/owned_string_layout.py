#!/usr/bin/env python3
"""Bounded packed String storage: semantic, HTTP and retained-graph controls."""
import argparse,hashlib,json,os,subprocess
import owned_http,owned_object_forward as forward,owned_writer as writer
from owned_runtime import execute
from semantic import command,digest
from rails_milestone import ROOT,IMAGE,run
PATHS=list(dict.fromkeys(owned_http.PATHS+forward.PATHS+writer.PATHS+['tests/owned_string_layout.c','tests/owned_string_retained.c','tools/owned_string_layout.py']))
BINARY='build/owned-string-layout'
LINK_COMMANDS=[]
def link(image,cpu,args):
    LINK_COMMANDS.append(args);run(command(image,args,writable=True,cpu=cpu))
def build(image,cpu):
    http=owned_http.build(image,cpu,reuse=True)
    # This older fixture predates object-dispatch ABI fields: regenerate its
    # native fragments rather than link LLVM produced against that old layout.
    for suffix,flags in [('',[]),('-sanitized',['--sanitize'])]:
        run(command(image,['ruby','compiler/owned_runtime.rb','tests/owned_writer_fixture.rb',writer.BASE+suffix,*flags],writable=True,cpu=cpu),True)
    for suffix,sanitized in [('',False),('-sanitized',True)]:
        flags=['-O1' if sanitized else '-O3','-g','-Wall','-Wextra','-Werror','-Wno-override-module','-Iruntime']
        end=['-fsanitize=address,undefined','-fno-omit-frame-pointer','-fno-sanitize-link-runtime','-lasan','-lubsan'] if sanitized else ['-static']
        for module,source in [(writer,'tests/owned_writer_fixture.rb'),(forward,forward.SOURCE)]:
            path=module.BASE+suffix;manifest=json.loads((ROOT/path/'manifest.json').read_text())
            assert manifest['source_sha256']==digest(ROOT/source)
            link(image,cpu,['clang',*flags,path+'/program.c','runtime/owned_runtime.c',path+'/methods.ll','-o',path+'/tumbler_owned',*end])
            if module is forward:
                link(image,cpu,['clang',*flags,f'-DOBJECT_PROGRAM="../{path}/program.c"','tests/owned_object_forward_roots.c','runtime/owned_runtime.c',path+'/methods.ll','-o',path+'/roots',*end])
        link(image,cpu,['clang',*flags,'tests/owned_string_layout.c','-o',BINARY+suffix,*end])
        link(image,cpu,['clang',*flags,'tests/owned_string_retained.c','runtime/owned_runtime.c','-o',BINARY+'-retained'+suffix,*end])
    return {'http':http,'link_commands':LINK_COMMANDS,'note':'Unchanged HTTP/forwarding generated programs relinked with current runtime; the older writer fixture is regenerated against the current ABI. Object header and RTState prefix offsets are preserved.'}
def verify(image,cpu):
    rows=[]
    for suffix in ('','-sanitized'):
        rows+=execute(image,[BINARY+suffix],cpu=cpu,env=writer.SAN_ENV)
        for packed in ('0','1'):
            for workload in ('fixed','spill'):
                rows+=execute(image,[BINARY+'-retained'+suffix,workload],cpu=cpu,env={**writer.SAN_ENV,'TUMBLER_INLINE_STRINGS':packed})
    http=json.loads(run(command(image,['ruby','tests/owned_http_check.rb','verify'],cpu=cpu),True).stdout)
    return {'storage_probes':rows,'http':http}
def regressions(image,cpu):
    results={}
    for name,module,reference,modes,env in [
        ('writer',writer,['ruby','tests/owned_runtime_reference.rb'],writer.MODES,writer.REF_ENV),
        ('forward',forward,['ruby','tests/owned_objects_reference.rb'],forward.borrow.MODES,forward.REFERENCE)]:
        lines=module.corpus();script='\n'.join(lines)+'\n'
        refs=[execute(image,[reference[0],*flags,*reference[1:]],script,cpu,env) for flags in ([],['--yjit'])]
        assert refs[0]==refs[1];comparisons=0;roots=[]
        for suffix in ('','-sanitized'):
            for packed in ('0','1'):
                options={**writer.SAN_ENV,'TUMBLER_INLINE_STRINGS':packed}
                for mode in modes:
                    actual=execute(image,[module.BASE+suffix+'/tumbler_owned',mode],script,cpu,options)
                    assert len(actual)==len(refs[0])
                    for i,(got,want) in enumerate(zip(actual,refs[0])):assert got==want,(name,suffix,packed,mode,i,lines[i],got,want)
                    comparisons+=len(actual)
                if name=='forward':roots+=execute(image,[module.BASE+suffix+'/roots'],cpu=cpu,env=options)
        results[name]={'operations':len(lines),'comparisons':comparisons,'modes':modes,'corpus_sha256':hashlib.sha256(script.encode()).hexdigest(),'root_probes':roots}
    return results
def benchmark(image,cpu,repeat,requests):
    http=json.loads(run(command(image,['ruby','tests/owned_http_check.rb','benchmark','--repeat',str(repeat),'--requests',str(requests)],cpu=cpu),True).stdout)
    retained=[]
    for workload in ('fixed','spill'):
        for repetition in range(repeat):
            for packed in (('0','1') if repetition%2==0 else ('1','0')):
                row=execute(image,[BINARY+'-retained',workload],cpu=cpu,env={'TUMBLER_INLINE_STRINGS':packed})[0]
                assert row['managed_allocations']==row['strings'] and row['reclaimed']
                row['repetition']=repetition;retained.append(row)
    return {'http':http,'retained_graph_samples':retained}
def main():
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('action',choices=('build','verify','regressions','benchmark'));p.add_argument('--cpu',type=int,default=4);p.add_argument('--repeat',type=int,default=6);p.add_argument('--requests',type=int,default=12000);a=p.parse_args()
    assert a.cpu in os.sched_getaffinity(0) and a.repeat>0 and a.requests>0
    image=subprocess.check_output(['docker','image','inspect','--format','{{.Id}}',IMAGE],text=True).strip()
    result=benchmark(image,a.cpu,a.repeat,a.requests) if a.action=='benchmark' else globals()[a.action](image,a.cpu)
    binaries=[owned_http.BASE+s+'/'+name for s in ('','-sanitized') for name in ('server','io-probe')]+[module.BASE+s+'/'+name for module in (writer,forward) for s in ('','-sanitized') for name in (('tumbler_owned','roots') if module is forward else ('tumbler_owned',))]+[BINARY+s for s in ('','-sanitized','-retained','-retained-sanitized')]
    generated=[module.BASE+s+'/'+name for module in (writer,forward,owned_http) for s in ('','-sanitized') for name in ('program.c','methods.ll','manifest.json')]
    report={'schema_version':1,'date':'2026-10-11','image':image,'cpu':a.cpu,'runtime_versions':run(command(image,['sh','-c','ruby --version && clang --version && ruby -rrack -e "puts Rack.release"']),True).stdout,'source_hashes':{path:digest(ROOT/path) for path in PATHS},'binary_hashes':{path:digest(ROOT/path) for path in binaries},'generated_hashes':{path:digest(ROOT/path) for path in generated},'result':result}
    dest=ROOT/'benchmarks/results'/('owned-string-layout-'+a.action+'.json');dest.parent.mkdir(parents=True,exist_ok=True);dest.write_text(json.dumps(report,indent=2)+'\n');print(json.dumps(result,indent=2))
if __name__=='__main__':main()
