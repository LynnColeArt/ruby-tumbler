#!/usr/bin/env python3
"""Prove and measure local-lambda elimination with native writer controls."""
import argparse
import hashlib
import json
import os
import statistics
import subprocess
from owned_runtime import SOURCES, execute, string
from owned_closures import corpus as closure_corpus
from owned_writer import MODES, SAN_ENV
from semantic import command, digest
from rails_milestone import ROOT, IMAGE, run

BASE='build/owned-escape'
REF_ENV={'TUMBLER_OWNED_FIXTURE':'owned_escape_fixture'}
PATHS=SOURCES+['tests/owned_escape_fixture.rb','tests/owned_escape_roots.c','tools/owned_escape.py','tools/owned_closures.py','tests/owned_closure_fixture.rb']
MODES=MODES+('heap-closures',)


def build(image):
    for suffix,flags in [('',[]),('-sanitized',['--sanitize'])]:
        run(command(image,['ruby','compiler/owned_runtime.rb','tests/owned_escape_fixture.rb',BASE+suffix]+flags,writable=True),True)


def corpus():
    lines=closure_corpus()
    lines += ['stress 1']
    for value in ('nil','false','n:0','n:1',f'n:{2**128}','s:61','f:61',string('λ🍩'.encode())):
        lines += [f'call nested_calls {value}']
        for hook in (0,4,5,6):
            lines += [f'call local_bindings {value} c:{hook}',f'call repeat_local {value} n:3',
                      f'call arity_order s: c:{hook}',f'call local_protected {value} s: c:{hook}',
                      f'save 0 mixed_bindings {value} c:{hook}','collect','call call_zero v:0',
                      f'call escaping_alias {value}',f'call inspect_local {value}',f'call reassigned {value}',
                      f'call preceding_read {value}',f'call captured_callable {value}']
    for text in (b'',b'hello',b'x'*8192):
        for limit in (-1,0,1,4):
            lines += [f'call reset_binding {string(text)} s: n:{limit}']
    lines += [f'call zero_arguments s: c:{hook}' for hook in (0,4,5,6)]
    lines += ['save 1 nested_parameter','save 2 invoke v:1 s:61','save 3 at v:2 n:0','save 4 at v:2 n:1',
              'drop 1','drop 2','forget','collect','call call_zero v:3','call invoke v:4 s:6263','collect','call call_zero v:3']
    for creator in ('empty_array','hash n:1 nil'):
        for frozen in (False, True):
            lines += [f'save 5 {creator}']
            if frozen:lines += ['call freeze_of v:5']
            lines += ['call invoke c:5 v:5','call identity v:5']
    lines += ['stress 0','call bounded_calls s: n:0','call bounded_calls s: n:1','call bounded_calls s: n:32']
    lines += [f'drop {i}' for i in range(32)]+['forget','collect']
    return lines


def verify(image,cpu):
    lines=corpus();script='\n'.join(lines)+'\n'
    refs={jit:execute(image,['ruby','--yjit' if jit=='yjit' else '--disable-yjit','tests/owned_runtime_reference.rb'],script,cpu,REF_ENV) for jit in ('off','yjit')}
    assert refs['off']==refs['yjit'];counts={}
    for suffix in ('','-sanitized'):
        for mode in MODES:
            actual=execute(image,[BASE+suffix+'/tumbler_owned',mode],script,cpu,SAN_ENV)
            assert len(actual)==len(refs['off'])==len(lines)
            for i,(expected,observed) in enumerate(zip(refs['off'],actual)):
                assert expected==observed,(suffix,mode,i,lines[i],expected,observed)
            counts[suffix+'/'+mode]=len(actual)
    manifest=json.loads((ROOT/BASE/'manifest.json').read_text());proofs={m['name']:m['escape'] for m in manifest['methods']}
    for name in ('local_run','rescued_run','exercise','local_bindings','repeat_local','nested_calls','arity_order','local_protected','bounded_calls','reset_binding'):
        assert proofs[name]['elided'],(name,proofs[name])
    assert len(proofs['local_bindings']['elided'])==2
    assert proofs['nested_calls']['elided'][0]['calls']==2
    for name in ('bindings','cycle','escaping_alias','inspect_local','reassigned','preceding_read'):
        assert not proofs[name]['elided'],(name,proofs[name])
    assert len(proofs['mixed_bindings']['elided'])==1
    contracts={}
    for mode in ('heap-closures','native','materialized'):
        script='save 0 identity s:61\nsave 1 identity s:\nstats\ncall local_run v:0 v:1 n:4\nstats\ncall rescued_run v:0 v:1 n:4\nstats\n'
        r=execute(image,[BASE+'-sanitized/tumbler_owned',mode],script,cpu,SAN_ENV)
        contracts[mode]=[{k:r[b][k]-r[a][k] for k in ('allocations','instructions','writer_fusion_calls','bytes_written')} for a,b in ((2,4),(4,6))]
        assert all(v['allocations']=={'heap-closures':3,'native':0,'materialized':5}[mode] for v in contracts[mode])
        assert r[-1]['root_frames']==r[-1]['frame_depth']==0
    depth={}
    script='save 0 identity s:\ncall bounded_calls v:0 n:128\ncall identity v:0\ncollect\nstats\n'
    for mode in ('heap-closures','native'):
        r=execute(image,[BASE+'-sanitized/tumbler_owned',mode],script,cpu,SAN_ENV)
        assert r[1]['error']=='SystemStackError'
        assert r[-1]['root_frames']==r[-1]['frame_depth']==0
        depth[mode]=r
    assert depth['heap-closures'][:4]==depth['native'][:4]
    flags=['-O1','-g','-Iruntime','-fsanitize=address,undefined','-fno-omit-frame-pointer']
    probe='work/owned-escape-roots'
    run(command(image,['clang',*flags,'runtime/owned_runtime.c','tests/owned_escape_roots.c','-fno-sanitize-link-runtime','-lasan','-lubsan','-o',probe],writable=True),True)
    roots=execute(image,[probe],cpu=cpu,env=SAN_ENV)
    assert roots[0]['local_roots_and_unwind']=='passed'
    # Expansion must retain a viable heap path when it would exceed frame slots.
    source='work/owned-escape-budget.rb';output='work/owned-escape-budget'
    expression='value' + ' + 1'*24
    (ROOT/source).write_text('class Budget; def test(value); callback = ->(item) { '+expression+' }; '+ '; '.join(['callback.call(value)']*12)+'; end; end\n')
    run(command(image,['ruby','compiler/owned_runtime.rb',source,output],writable=True),True)
    budget=json.loads((ROOT/output/'manifest.json').read_text())['methods'][0]['escape']
    assert budget.get('fallback') and not budget['elided'],budget
    heap=execute(image,[output+'/tumbler_owned','heap-closures'],'call test n:1\n',cpu)
    local=execute(image,[output+'/tumbler_owned','native'],'call test n:1\n',cpu)
    assert heap==local and heap[0]['value']=='25'
    return {'expansion_budget_fallback':budget,'differential_comparisons':sum(counts.values()),'differential_per_mode':counts,'corpus_sha256':hashlib.sha256(('\n'.join(lines)+'\n').encode()).hexdigest(),
            'reference_jits':['off','yjit'],'proofs':proofs,'allocation_contracts':contracts,'logical_call_depth':depth,
            'local_gc_and_cancellation':roots,'sanitizers':['address','undefined','leak']}


def benchmark(image,cpu,repeat):
    scenarios=[('success-small','local_run',400000,[string(b'x'*64),'s:','n:4']),
               ('success-large','local_run',60000,[string(b'x'*8192),'s:','n:4']),
               ('rescued-small','rescued_run',400000,[string(b'x'*64),'s:','n:4']),
               ('rescued-large','rescued_run',60000,[string(b'x'*8192),'s:','n:4']),
               ('binding-change','reset_binding',400000,[string(b'x'*64),'s:','n:4'])]
    modes=['heap-closures','native','materialized','ruby-off','ruby-yjit'];samples=[]
    for name,method,count,tokens in scenarios:
        for repetition in range(repeat):
            shift=repetition%len(modes)
            for mode in modes[shift:]+modes[:shift]:
                ruby=mode.startswith('ruby')
                argv=['ruby','--yjit' if mode=='ruby-yjit' else '--disable-yjit','tests/owned_runtime_reference.rb'] if ruby else [BASE+'/tumbler_owned',mode]
                sample=execute(image,argv+['output-benchmark',method,str(count)]+tokens,cpu=cpu,env=REF_ENV if ruby else None)[-1]
                sample.update(scenario=name,repetition=repetition,variant=mode,cpu_affinity=cpu);samples.append(sample)
                print(json.dumps({k:sample[k] for k in ('scenario','variant','repetition','cpu_seconds','allocated_objects')}),flush=True)
    summaries={}
    for name,_,_,_ in scenarios:
        subset=[s for s in samples if s['scenario']==name]
        assert len({(s['checksum'],s['output_hash'],s['output_bytes']) for s in subset})==1,name
        summaries[name]={}
        for mode in modes:
            group=[s for s in subset if s['variant']==mode]
            keys=['cpu_seconds','wall_seconds','allocated_objects','rss_kib','peak_rss_kib']
            if not mode.startswith('ruby'):keys+=['peak_heap_bytes','retained_heap_bytes','collections']
            summaries[name][mode]={k:statistics.median(s[k] for s in group) for k in keys}
            summaries[name][mode]['cpu_range']=[min(s['cpu_seconds'] for s in group),max(s['cpu_seconds'] for s in group)]
    return {'repeat':repeat,'samples':samples,'summaries':summaries,
            'measurement':'CPU 4 shared host; rotating fresh processes; 2000 warmup calls; same C driver and fused writer for heap-closures/native',
            'verification':'timed length/end-byte checksum; complete final output FNV-1a outside timing; differential bytes separately',
            'controls':'heap-closures preserves closure/cell allocations; native uses proven local inlining; materialized inlines lambda but retains producer objects; CRuby off/YJIT has a different driver',
            'scope':'bounded lambda proof and retained in-memory output; no network/Rack executor/Rails performance claim',
            'memory':'warmup included in peak RSS; buffers retain capacity after clear; full frame slots remain conservatively rooted'}


def main():
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('action',choices=('build','verify','benchmark'));p.add_argument('--cpu',type=int,default=4);p.add_argument('--repeat',type=int,default=4);a=p.parse_args()
    assert a.repeat>0 and a.cpu in os.sched_getaffinity(0)
    image=subprocess.check_output(['docker','image','inspect','--format','{{.Id}}',IMAGE],text=True).strip()
    if a.action=='build':build(image);return
    report={'schema_version':1,'date':'2026-10-05','image':image,'cpu':a.cpu,'source_hashes':{path:digest(ROOT/path) for path in PATHS},
            'runtime_versions':run(command(image,['sh','-c','ruby --version && clang --version && opt --version']),True).stdout}
    report['results']=verify(image,a.cpu) if a.action=='verify' else benchmark(image,a.cpu,a.repeat)
    target=ROOT/'benchmarks/results'/f'owned-escape-{a.action}.json';target.write_text(json.dumps(report,indent=2)+'\n');print(target)


if __name__=='__main__':main()
