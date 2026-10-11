#!/usr/bin/env python3
"""Build, verify and measure the bounded native HTTP/Rack transport."""
import argparse,json,os,subprocess
from rails_milestone import ROOT,IMAGE,run
from semantic import command,digest
from owned_runtime import SOURCES
BASE='build/owned-http'
PATHS=list(dict.fromkeys(SOURCES+['compiler/owned_checkpoints.rb']))+['runtime/owned_http.c','runtime/owned_http.h','tests/owned_http_driver.c','tests/owned_http_io.c','tests/owned_http_optimizations.inc','tests/owned_http_fixture.rb','tests/owned_http_reference.rb','tests/owned_http_lint.rb','tests/owned_http_check.rb','tools/owned_http.py']
def build(image,cpu,reuse=False):
    result={}
    for suffix,flags in [('',[]),('-sanitized',['--sanitize'])]:
        path=BASE+suffix
        manifest=json.loads((ROOT/path/'manifest.json').read_text()) if reuse else json.loads(run(command(image,['ruby','compiler/owned_runtime.rb','tests/owned_http_fixture.rb',path,'--objects','--live-bindings',*flags],writable=True,cpu=cpu),True).stdout.splitlines()[-1])
        assert manifest['source_sha256']==digest(ROOT/'tests/owned_http_fixture.rb')
        args=['clang','-O1' if flags else '-O3','-g','-Wall','-Wextra','-Werror','-Wno-override-module','-Iruntime',f'-DHTTP_PROGRAM="../{path}/program.c"','tests/owned_http_driver.c','runtime/owned_runtime.c','runtime/owned_http.c',path+'/methods.ll','-o',path+'/server']
        args+=['-fsanitize=address,undefined','-fno-omit-frame-pointer','-fno-sanitize-link-runtime','-lasan','-lubsan'] if flags else ['-static']
        run(command(image,args,writable=True,cpu=cpu))
        probe=[x for x in args if x!='runtime/owned_http.c']
        probe=[x.replace('tests/owned_http_driver.c','tests/owned_http_io.c').replace(path+'/server',path+'/io-probe') for x in probe]
        run(command(image,probe,writable=True,cpu=cpu))
        result[suffix or 'optimized']={'methods':len(manifest['methods']),'sites':[(m['name'],m['escape']) for m in manifest['methods'] if m['escape']['elided']]}
    return result

def main():
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('action',choices=('build','verify','benchmark'));p.add_argument('--reuse-generated',action='store_true');p.add_argument('--cpu',type=int,default=4);p.add_argument('--repeat',type=int,default=6);p.add_argument('--requests',type=int,default=12000);a=p.parse_args()
    image=subprocess.check_output(['docker','image','inspect','--format','{{.Id}}',IMAGE],text=True).strip()
    result=build(image,a.cpu,a.reuse_generated) if a.action=='build' else json.loads(run(command(image,['ruby','tests/owned_http_check.rb',a.action,'--repeat',str(a.repeat),'--requests',str(a.requests)],cpu=a.cpu),True).stdout)
    report={'schema_version':2,'date':'2026-10-11','image':image,'cpu':a.cpu,'binary_sha256':digest(ROOT/BASE/'server'),'binary_hashes':{BASE+suffix+'/'+name:digest(ROOT/(BASE+suffix)/name) for suffix in ('','-sanitized') for name in ('server','io-probe')},'runtime_versions':run(command(image,['sh','-c','ruby --version && clang --version && ruby -rrack -e "puts Rack.release"']),True).stdout,'source_hashes':{p:digest(ROOT/p) for p in PATHS},'result':result}
    dest=ROOT/'benchmarks/results'/('owned-http-'+a.action+'.json');dest.parent.mkdir(parents=True,exist_ok=True);dest.write_text(json.dumps(report,indent=2)+'\n');print(json.dumps(result,indent=2))
if __name__=='__main__':main()
