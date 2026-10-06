#!/usr/bin/env python3
"""Verify guarded synchronous method blocks and measure allocation/CPU costs."""
import argparse,hashlib,json,os,statistics,subprocess
from owned_runtime import SOURCES,execute,string
from owned_writer import MODES,SAN_ENV
from rails_milestone import ROOT,IMAGE,run
from semantic import command,digest
BASE='build/owned-stream'
REF_ENV={'TUMBLER_OWNED_FIXTURE':'owned_stream_fixture'}
PATHS=SOURCES+['tests/owned_stream_fixture.rb','tests/owned_stream_driver.c','tests/owned_blocks_roots.c','tests/owned_stream_rack.rb','tools/owned_stream.py','tools/owned_blocks.py']
MODES=MODES+('heap-closures','heap-calls')

def build(image):
    for suffix,flags in [('',[]),('-sanitized',['--sanitize'])]:
        run(command(image,['ruby','compiler/owned_runtime.rb','tests/owned_stream_fixture.rb',BASE+suffix]+flags,writable=True),True)
    for suffix,flags in [('', ['-O3','-static']),('-sanitized',['-O1','-g','-fsanitize=address,undefined','-fno-omit-frame-pointer','-fno-sanitize-link-runtime','-lasan','-lubsan'])]:
        run(command(image,['clang','-Wall','-Wextra','-Werror','-Iruntime','runtime/owned_runtime.c','tests/owned_stream_driver.c',*flags,'-o',BASE+suffix+'/stream_driver'],writable=True),True)

def stream_corpus():
    lines=['stress 1']
    for value in ('nil','false','n:0',f'n:{2**128}',string(b''),string(b'abc'),string('λ🍩'.encode()),string(b'\0\xff'),string(b'a',True),string(b'x'*8192)):
        for dest in ('s:','f:'):
            for producer in (-1,0,1,2,3):
                for consumer in (-1,0,1,2,3):
                    for close in ('false','true'):
                        for hook in (0,4,5,6):
                            lines += [f'call observe {value} {dest} n:{producer} n:{consumer} {close} c:{hook}']
        lines += [f'call lenient {value}', f'call forwarded {value}',f'call bad_forward {value}',f'call strict {value}',
                  f'save 0 stored {value}','collect',f'call invoke v:0 {value}',f'call retained {value}',f'call close_twice {value}',f'call local_reset {value}',f'call nested {value}']
        lines += [f'call mutations {value} n:{mode}' for mode in (0,1,2,3)]
    lines += ['call zero','call many s:61','call capture','call given_use','call lexical_use',
              'core array-each builtin private','call mutations s:61 n:1','core array-each builtin',
              'core array[] builtin private','core array-length builtin private','call mutations s:61 n:1',
              'call local_reset s:61',
              'core array[] builtin','core array-length builtin','stress 0','drop 0','forget','collect']
    lines += ['define close keep','call observe s:61 s: n:-1 n:-1 false c:4','define close close',
              'define each alternate_each','call observe s:61 s: n:-1 n:-1 false c:4','define each each',
              'forget','collect']
    return lines

def corpus():
    lines=stream_corpus()
    for value in ('nil','false','n:0',f'n:{2**128}',string(b''),string(b'abc'),string('λ🍩'.encode()),string(b'\0\xff'),string(b'a',True),string(b'x'*8192)):
        lines += [f'call shared {value}',f'save 0 aliased {value}','collect',f'call invoke v:0 {value}',f'call lexical_borrow_use {value}',
                  f'call lexical_borrow {value}', f'call recursive_borrow n:8 c:4',
                  'define synchronous keeper',f'save 0 shared {value}','save 1 at v:0 n:0','drop 0','collect',f'call invoke v:1 {value}',
                  f'save 0 fallback_then_borrow {value} c:9','collect',f'call invoke v:0 {value}',
                  f'save 0 argument_guard {value} c:8','collect',f'call invoke v:0 {value}','define synchronous synchronous',
                  'define each retaining_each',f'save 0 observe {value} s: n:-1 n:-1 false c:4',
                  'save 1 at v:0 n:1','save 2 at v:1 n:0','drop 1','collect',f'call invoke v:2 {value}',
                  'define each each',f'call observe {value} s: n:-1 n:-1 false c:7',
                  f'save 0 observe {value} s: n:-1 n:-1 false c:4',
                  'save 1 at v:0 n:1','save 2 at v:1 n:0','drop 1','collect',f'call invoke v:2 {value}','define each each',
                  'drop 0','drop 1','drop 2','forget','collect']
    lines += ['visibility synchronous private','call shared s:61','visibility synchronous public',
              'define synchronous zero','call shared s:61','define synchronous synchronous','forget','collect']
    return lines

def verify(image,cpu):
    lines=corpus();script='\n'.join(lines)+'\n'
    refs={jit:execute(image,['ruby','--yjit' if jit=='yjit' else '--disable-yjit','tests/owned_runtime_reference.rb'],script,cpu,REF_ENV) for jit in ('off','yjit')}
    assert refs['off']==refs['yjit'];counts={}
    for suffix in ('','-sanitized'):
        for mode in MODES:
            actual=execute(image,[BASE+suffix+'/tumbler_owned',mode],script,cpu,SAN_ENV)
            assert len(actual)==len(refs['off'])==len(lines)
            for i,(x,y) in enumerate(zip(refs['off'],actual)):
                assert x==y,(suffix,mode,i,lines[i],x,y)
            counts[suffix+'/'+mode]=len(actual)
    proofs={m['name']:m['escape'] for m in json.loads((ROOT/BASE/'manifest.json').read_text())['methods']}
    for name in ('each','mutations','local_reset'):assert any(p.get('kind')=='array_each_block' for p in proofs[name]['elided']),proofs[name]
    assert not proofs['nested']['elided']
    contracts={}
    for mode in ('heap-closures','heap-calls','native'):
        r=execute(image,[BASE+'-sanitized/tumbler_owned',mode],'save 0 identity s:61\nsave 1 identity s:\nstats\ncall reuse v:0 v:1 n:-1\nstats\n',cpu,SAN_ENV)
        contracts[mode]={k:r[4][k]-r[2][k] for k in ('allocations','instructions','collections')}
        assert r[3]['value']=='6161' and r[-1]['root_frames']==r[-1]['frame_depth']==0
    assert [contracts[m]['allocations'] for m in ('heap-closures','heap-calls','native')]==[11,6,2],contracts
    for name in ('serve','shared','argument_guard','lexical_borrow','recursive_borrow','bridge'):
        assert any(p.get('kind')=='guarded_method_block' for p in proofs[name]['elided']),proofs[name]
    for name in ('stored','forwarded'):
        assert not any(p.get('kind')=='guarded_method_block' for p in proofs[name]['elided']),proofs[name]
    rack=[]
    for suffix in ('','-sanitized'):
        for mode in ('heap-closures','heap-calls','native'):
            rack+=execute(image,['ruby','tests/owned_stream_rack.rb',BASE+suffix+'/stream_driver',mode],cpu=cpu,env=SAN_ENV)
    probe='work/owned-blocks-roots'
    run(command(image,['clang','-O1','-g','-Iruntime','-fsanitize=address,undefined','-fno-omit-frame-pointer','runtime/owned_runtime.c',globals().get('ROOTS_SOURCE','tests/owned_blocks_roots.c'),'-fno-sanitize-link-runtime','-lasan','-lubsan','-o',probe],writable=True),True)
    roots=execute(image,[probe],cpu=cpu,env=SAN_ENV)
    assert roots[0][globals().get('ROOTS_KEY','borrowed_cancel_and_replacement')]=='passed'
    # Unsupported nonlocal/autosplat syntax must reject before executing Ruby.
    rejected=[]
    for body in ('[1].each { break }','[1].each { next }','[1].each { return 1 }','[1].each { |a,b| a }','[1].each { |a,| a }'):
        source='work/owned-stream-reject.rb';(ROOT/source).write_text('class Bad; def test; '+body+'; end; end\n')
        p=subprocess.run(command(image,['ruby','compiler/owned_runtime.rb',source,'work/owned-stream-reject'],writable=True),cwd=ROOT,capture_output=True,text=True)
        assert p.returncode!=0,(body,p.stdout)
        rejected.append(body)
    # A rejected expansion must roll back its partially emitted block site.
    # The following method then uses site zero successfully.
    source='work/owned-blocks-budget.rb';output='work/owned-blocks-budget'
    expression='value'+' + 1'*24
    (ROOT/source).write_text('class Budget; def synchronous(value); yield value; end; def test(value); synchronous(value) { |item| item }; callback = ->(item) { '+expression+' }; '+'; '.join(['callback.call(value)']*12)+'; end; def good(value); synchronous(value) { |item| item }; end; end\n')
    run(command(image,['ruby','compiler/owned_runtime.rb',source,output],writable=True),True)
    budget={m['name']:m['escape'] for m in json.loads((ROOT/output/'manifest.json').read_text())['methods']}
    assert budget['test'].get('fallback') and not budget['test']['elided'],budget
    assert any(p.get('kind')=='guarded_method_block' for p in budget['good']['elided']),budget
    budget_script='call test n:1\ncall good n:1\n'
    heap=execute(image,[output+'/tumbler_owned','heap-closures'],budget_script,cpu)
    native=execute(image,[output+'/tumbler_owned','native'],budget_script,cpu)
    assert native==heap and [r['value'] for r in native]==['25','1'],(native,heap)
    return {'differential_comparisons':sum(counts.values()),'differential_per_mode':counts,'corpus_sha256':hashlib.sha256(script.encode()).hexdigest(),
            'expansion_budget_fallback':budget,'reference_jits':['off','yjit'],'proofs':proofs,'allocation_contracts':contracts,'rack':rack,'roots':roots,'unsupported_syntax_rejections':rejected,'sanitizers':['address','undefined','leak']}

def benchmark(image,cpu,repeat):
    modes=['heap-closures','heap-calls','native','ruby-off','ruby-yjit'];samples=[]
    cases=[('small',400000,b'x'*64,-1),('large',60000,b'x'*8192,-1),('producer-failure',400000,b'x'*64,1)]
    for name,count,word,fail in cases:
        for repetition in range(repeat):
            shift=repetition%len(modes)
            for mode in modes[shift:]+modes[:shift]:
                ruby=mode.startswith('ruby')
                argv=['ruby','--yjit' if mode=='ruby-yjit' else '--disable-yjit','tests/owned_runtime_reference.rb'] if ruby else [BASE+'/tumbler_owned',mode]
                row=execute(image,argv+['output-benchmark','reuse',str(count),string(word),'s:',f'n:{fail}'],cpu=cpu,env=REF_ENV if ruby else None)[-1]
                row.update(scenario=name,repetition=repetition,variant=mode);samples.append(row)
                print(json.dumps({k:row[k] for k in ('scenario','variant','repetition','cpu_seconds','allocated_objects')}),flush=True)
    summaries={}
    for name,_,_,_ in cases:
        group=[s for s in samples if s['scenario']==name];assert len({(s['checksum'],s['output_hash'],s['output_bytes']) for s in group})==1,name
        summaries[name]={}
        for mode in modes:
            selected=[s for s in group if s['variant']==mode];keys=['cpu_seconds','allocated_objects','rss_kib','peak_rss_kib']
            if not mode.startswith('ruby'):keys+=['peak_heap_bytes','retained_heap_bytes','collections']
            summaries[name][mode]={k:statistics.median(s[k] for s in selected) for k in keys}
            summaries[name][mode]['cpu_range']=[min(s['cpu_seconds'] for s in selected),max(s['cpu_seconds'] for s in selected)]
    return {'samples':samples,'summaries':summaries,'repeat':repeat,'measurement':f'CPU {cpu} shared host; rotating fresh processes; 2000 warmup calls; same C driver for heap/native blocks',
            'scope':'Compiled body iteration, byte appends, close and resource release; no network server or Rails performance claim. Rack lint uses a synchronous Ruby host adapter separately.'}

def main():
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('action',choices=('build','verify','benchmark'));p.add_argument('--cpu',type=int,default=4);p.add_argument('--repeat',type=int,default=4);a=p.parse_args()
    assert a.cpu in os.sched_getaffinity(0) and a.repeat>0
    image=subprocess.check_output(['docker','image','inspect','--format','{{.Id}}',IMAGE],text=True).strip()
    if a.action=='build':build(image);return
    report={'schema_version':1,'date':'2026-10-05','image':image,'cpu':a.cpu,'source_hashes':{path:digest(ROOT/path) for path in PATHS},
            'runtime_versions':run(command(image,['sh','-c','ruby --version && clang --version && ruby -rrack -e "puts Rack.release"']),True).stdout}
    report['results']=verify(image,a.cpu) if a.action=='verify' else benchmark(image,a.cpu,a.repeat)
    target=ROOT/'benchmarks/results'/f'owned-blocks-{a.action}.json';target.write_text(json.dumps(report,indent=2)+'\n');print(target)
if __name__=='__main__':main()
