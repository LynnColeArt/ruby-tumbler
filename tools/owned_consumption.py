#!/usr/bin/env python3
"""Consume retained bodies and compare real-object versus derived-view execution."""
import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
import random
import statistics
import subprocess
from owned_runtime import BASE, SOURCES, execute, string
from semantic import command, digest
from rails_milestone import ROOT, IMAGE, run

MODES=('generic','leaf','uncached','native','inline','consume-vm','materialized')


def corpus():
    lines=[]
    rng=random.Random(21791)
    texts=[b'',b'hello','λ🍩'.encode(),b'\x00\xff\xc0\x80',b'x'*8192]+[rng.randbytes(rng.randrange(64)) for _ in range(12)]
    limits=(-3,0,1,2,3,4,16,2048,10**300,-10**300)
    for value in texts:
        token=string(value)
        lines += [f'call serve {token}',f'call serve_parts {token}',f'save 0 parts {token}']
        for limit in limits:
            lines += [f'call serve {token} n:{limit}',f'call serve_parts {token} n:{limit}',f'call consume v:0 n:{limit}']
    # Wrong types/arity and unvisited chunks test exception order, not just sums.
    for value in ('nil','true','n:1'):
        lines += [f'call serve {value} n:0',f'call serve {value} n:1',f'call serve_parts {value} n:0']
    lines += ['call consume','call serve','call serve s:61 n:1 n:2',
              'call consume nil n:0','call consume true n:0',
              'save 0 parts s:61626364','save 1 retain_chunk v:0 n:0','save 2 retain_chunk v:0 n:1',
              'save 3 at v:0 n:2','call put v:3 n:1 nil','call consume v:0 n:1','call consume v:0 n:2',
              'call consume v:0 n:0','call consume v:0 n:-1','call consume v:0 nil','call consume v:0 false','call consume v:0 s:61',
              'call snapshot c:5 v:1','call consume v:0 n:1','call identity v:1',
              'drop 0','forget','collect','call identity v:3','call identity v:1',
              'save 4 array_of nil','hold 4 push v:4 v:3','call consume v:4 n:1',
              'call put v:3 n:1 v:2','call consume v:4 n:4','call freeze_of v:1','call consume v:4 n:4',
              'save 5 hash_of n:2 v:3','call consume v:5 n:2', # Array guard must allow generic Hash lookup.
              'save 6 empty_array','call consume v:6 n:0','hold 6 push v:6 nil','hold 6 push v:6 nil',
              'hold 6 push v:6 nil','call consume v:6 n:0','call put v:6 n:2 v:6','call consume v:6 n:1']
    # All relevant mutations occur after successful proofs; restore original
    # bodies and verify that guards can be certified again. Header conversion
    # must not silently disappear when a scalar consumer ignores headers.
    lines += ['call serve s:61','define consume identity','call serve s:61','define consume consume',
              'call serve s:61','define response alternate_response','call serve s:61','define response response',
              'define parts response','call serve_parts s:61 n:4','define parts parts',
              'remove consume','call serve s:61','define consume consume',
              'remove render','call serve s:61 n:0','define render render',
              'visibility consume private','call serve s:61','call consume v:4 n:1','visibility consume public',
              'visibility serve private','call serve s:61','call serve_after c:0 s:61 n:1','visibility serve public']
    for core in ('array[]','array-size','bytesize','integer-to_s','<','+'):
        lines += [f'core {core} builtin private','call serve s:61 n:0','call serve s:61 n:1',
                  'call serve_parts s:61 n:0','call serve_parts s:61 n:4',f'core {core} builtin']
    for core in ('string+','bytesize','+'):
        lines += [f'core {core} changed','call serve s:61 n:0','call serve s:61 n:1',
                  'call serve_parts s:61 n:4',f'core {core} builtin']
    lines += ['core hash[]= builtin private','call serve s:61','core hash[]= builtin',
              'call serve_after c:2 s:61 n:1','define decorate decorate',
              'call serve_after c:3 s:61 n:1','core + builtin',
              'call serve_after c:4 s:61 n:1','call serve_after c:5 s:6265666f7265 n:1',
              'call serve_after c:5 f:6265666f7265 n:1','call serve_after c:6 s:61 n:1']
    lines += ['stress 1','save 7 parts s:6162','save 8 retain_chunk v:7 n:1','save 9 retain_chunk v:7 n:0']
    for i in range(24):
        lines += [f'call serve_parts {string(rng.randbytes(i%16))} n:{i%6-1}',
                  'call consume v:7 n:2','call serve_after c:4 s:61 n:1','collect','call identity v:8','call identity v:9']
    lines += ['call snapshot c:5 v:8','call consume v:7 n:2','drop 7','forget','collect',
              'call identity v:8','call identity v:9','stress 0']
    # Count >2048 selects bytecode before effects rather than extending a native
    # region beyond its established bound. Hold avoids serializing growing data.
    lines += ['save 10 empty_array']+[f'hold 10 push v:10 s:61' for _ in range(2050)]
    lines += ['save 11 array_of nil','hold 11 push v:11 v:10','call consume v:11 n:2048','call consume v:11 n:2049']
    lines += [f'drop {i}' for i in range(32)]+['forget','collect']
    return lines


def verify(image,cpu):
    lines=corpus();script='\n'.join(lines)+'\n'
    references={jit:execute(image,['ruby','--yjit' if jit=='yjit' else '--disable-yjit','tests/owned_runtime_reference.rb'],script,cpu) for jit in ('off','yjit')}
    assert references['off']==references['yjit']
    counts={}
    env={'ASAN_OPTIONS':'detect_leaks=1:halt_on_error=1','UBSAN_OPTIONS':'halt_on_error=1:print_stacktrace=1'}
    for base in (BASE,BASE+'-sanitized'):
        for mode in MODES:
            actual=execute(image,[base+'/tumbler_owned',mode],script,cpu,env)
            assert len(actual)==len(lines)==len(references['off'])
            for i,(expected,observed) in enumerate(zip(references['off'],actual)):
                assert expected==observed,(base,mode,i,lines[i],expected,observed)
            counts[base+'/'+mode]=len(actual)
    unsupported=execute(image,[BASE+'-sanitized/tumbler_owned','native'],'call consume n:1 n:0\ncall consume s:61 n:0\ncollect\nstats\n',cpu,env)
    assert unsupported[0]['error']==unsupported[1]['error']=='TumblerUnsupportedOperand'
    assert unsupported[-1]['root_frames']==unsupported[-1]['frame_depth']==0
    contracts={}
    for mode in ('generic','consume-vm','materialized','native'):
        probe=['save 0 identity s:6162','stats','call serve v:0 n:1','stats',
               'call serve_parts v:0 n:2','stats','save 1 parts v:0','stats',
               'call consume v:1 n:2','stats']
        r=execute(image,[BASE+'/tumbler_owned',mode],'\n'.join(probe)+'\n',cpu)
        fields=('allocations','instructions','native_calls','generic_calls','consumer_calls','fusion_calls','graph_calls')
        def diff(a,b):return {k:b[k]-a[k] for k in fields}
        serve,parts,construct,consume=[diff(r[a],r[b]) for a,b in ((1,3),(3,5),(5,7),(7,9))]
        assert serve['allocations']==(8 if mode=='generic' else 0 if mode=='native' else 5)
        assert parts['allocations']==(11 if mode=='generic' else 0 if mode=='native' else 5)
        assert consume['allocations']==0
        assert serve['fusion_calls']==parts['fusion_calls']==(1 if mode=='native' else 0)
        assert consume['consumer_calls']==(1 if mode in ('materialized','native') else 0)
        contracts[mode]={'serve':serve,'serve_parts':parts,'parts_construction':construct,'retained_consume':consume}
    lifetimes={}
    for mode in ('generic','materialized','native'):
        probe=['forget','collect','stats','save 0 parts s:616263','save 1 retain_chunk v:0 n:1',
               'save 2 retain_chunk v:0 n:0','drop 0','forget','collect','stats',
               'call identity v:1','call identity v:2','drop 1','drop 2','forget','collect','stats']
        r=execute(image,[BASE+'-sanitized/tumbler_owned',mode],'\n'.join(probe)+'\n',cpu,env)
        baseline,retained,released=r[2],r[9],r[16]
        assert retained['live_objects']-baseline['live_objects']==2 # Only selected input/constructed chunk survive.
        assert released['heap_bytes']==baseline['heap_bytes']
        assert retained['root_frames']==released['root_frames']==0
        lifetimes[mode]={'baseline':baseline,'chunks_retained':retained,'all_released':released}
    invalidations={}
    for mode in ('native','materialized'):
        probe=['save 0 identity s:61','call serve v:0 n:1','stats','core integer-to_s builtin private',
               'call serve v:0 n:0','stats','core integer-to_s builtin','call serve v:0 n:1','stats',
               'call serve_after c:5 v:0 n:1','stats']
        r=execute(image,[BASE+'-sanitized/tumbler_owned',mode],'\n'.join(probe)+'\n',cpu,env)
        assert r[4]['error']=='NoMethodError' and r[4]['name']=='to_s'
        assert r[9]['callbacks']==1 and r[9]['value']=='12'
        assert r[5]['root_frames']==r[10]['root_frames']==0
        if mode=='native':assert r[5]['fusion_calls']==r[2]['fusion_calls'] and r[8]['fusion_calls']==r[2]['fusion_calls']+1
        invalidations[mode]=r
    return {'differential_per_mode':counts,'differential_comparisons':sum(counts.values()),'corpus_sha256':hashlib.sha256(script.encode()).hexdigest(),
            'reference_jits':['off','yjit'],'construction_and_consumption_contracts':contracts,'retained_chunks':lifetimes,'guard_invalidation_and_callbacks':invalidations,
            'sanitizers':['address','undefined','leak'],'unsupported_indexing_operands':unsupported}


def benchmark(image,cpu,repeat):
    scenarios=[('serve-small','serve',1_000_000,[string(b'x'*64),'n:1']),
               ('serve-large','serve',100_000,[string(b'x'*8192),'n:1']),
               ('parts-small','serve_parts',500_000,[string(b'x'*64),'n:4']),
               ('parts-large','serve_parts',100_000,[string(b'x'*8192),'n:4']),
               ('early-stop-large','serve_parts',100_000,[string(b'x'*8192),'n:0']),
               ('identity-control','identity',5_000_000,[string(b'x'*64)])]
    modes=['generic','consume-vm','materialized','native','ruby-off','ruby-yjit'];samples=[]
    for name,method,count,tokens in scenarios:
        for repetition in range(repeat):
            for mode in modes[repetition%len(modes):]+modes[:repetition%len(modes)]:
                argv=['ruby','--yjit' if mode=='ruby-yjit' else '--disable-yjit','tests/owned_runtime_reference.rb'] if mode.startswith('ruby') else [BASE+'/tumbler_owned',mode]
                sample=execute(image,argv+['benchmark',method,str(count)]+tokens,cpu=cpu)[-1]
                sample.update(scenario=name,repetition=repetition,variant=mode,cpu_affinity=cpu);samples.append(sample)
                print(json.dumps({k:sample[k] for k in ('scenario','variant','repetition','cpu_seconds','allocated_objects')}),flush=True)
    summaries={}
    for name,_,_,_ in scenarios:
        subset=[s for s in samples if s['scenario']==name];assert len({s['checksum'] for s in subset})==1,name
        summaries[name]={}
        for mode in modes:
            group=[s for s in subset if s['variant']==mode]
            summaries[name][mode]={k:statistics.median(s[k] for s in group) for k in ('cpu_seconds','wall_seconds','allocated_objects','rss_kib','peak_rss_kib')}
            summaries[name][mode]['cpu_range']=[min(s['cpu_seconds'] for s in group),max(s['cpu_seconds'] for s in group)]
    return {'repeat':repeat,'samples':samples,'summaries':summaries,
            'measurement':'fresh process; 2000 warmup calls; same C execution/checksum driver across owned variants; shared host CPU affinity',
            'controls':'consume-vm retains graph construction but uses bytecode consumer; materialized adds native consumer; native enables pure producer-consumer fusion',
            'scope':'body byte accounting and early termination, not byte delivery, streaming Rack bodies, I/O, network, Rails, or response latency',
            'ruby_driver':'Ruby outer loop differs from C. Identity control records the floor; no subtraction or compiler-only Ruby ratio.',
            'allocation_scope':'owned managed objects versus Ruby GC.stat; physical allocation and object layouts differ'}


def main():
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('action',choices=('verify','benchmark'));p.add_argument('--cpu',type=int,default=4);p.add_argument('--repeat',type=int,default=4);a=p.parse_args()
    assert a.repeat>0 and a.cpu in os.sched_getaffinity(0)
    image=subprocess.check_output(['docker','image','inspect','--format','{{.Id}}',IMAGE],text=True).strip()
    versions=run(command(image,['sh','-c','ruby --version && clang --version && opt --version']),True).stdout
    paths=SOURCES+['tools/owned_consumption.py']
    report={'schema_version':1,'date':datetime.now(timezone.utc).date().isoformat(),'image':image,'cpu':a.cpu,'runtime_versions':versions,'source_hashes':{name:digest(ROOT/name) for name in paths}}
    report['results']=verify(image,a.cpu) if a.action=='verify' else benchmark(image,a.cpu,a.repeat)
    target=ROOT/'benchmarks/results'/f'owned-consumption-{a.action}.json';target.parent.mkdir(parents=True,exist_ok=True);target.write_text(json.dumps(report,indent=2)+'\n');print(target)


if __name__=='__main__':main()
