#!/usr/bin/env python3
"""Verify shared container graphs and measure bounded native response construction."""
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


def corpus():
    lines = []
    for token in ('nil', 'false', 'true', 'n:0', 'n:-1', 'n:'+str(10**300), 's:', 's:6162', 'f:6162', 's:cebbee8da9', 'c:0'):
        lines += [f'call array_of {token}', f'call shared_graph {token}']
    lines += ['call paired_keys s:61', 'call paired_keys f:61', 'call captured_array s:61', 'call captured_hash s:61']
    for key in ('nil', 'false', 'true', 'n:1', 'n:'+str(10**300), 's:6b6579', 'f:6b6579'):
        lines += [f'save 0 hash_of {key} s:76616c7565', f'call at v:0 {key}', 'call keys_of v:0',
                  f'call put v:0 {key} n:17', 'call identity v:0', 'call size_of v:0']
    lines += ['save 15 array_of s:61', 'call push v:15 s:62', 'save 16 hash_of s:61 s:62', 'call put v:16 s:63 s:64', 'collect', 'call identity v:15', 'call identity v:16']
    lines += ['save 0 empty_array', 'call at v:0 n:'+str(2**62), 'call at v:0 n:'+str(2**63-1), 'call at v:0 n:'+str(-(2**63)), 'call at v:0 n:'+str(2**63), 'call put v:0 n:'+str(2**61)+' n:1', 'call put v:0 n:'+str(2**62)+' n:1', 'call at v:0 n:0', 'call at v:0 n:-1', 'call push v:0 s:61',
              'save 1 identity v:0', 'call same v:0 v:1', 'call put v:0 n:4 n:9', 'call identity v:1',
              'call at v:0 n:-1', 'call put v:0 n:-2 s:62', 'call put v:0 n:-6 n:1',
              'call at v:0 n:99', 'call at v:0 n:'+str(10**100), 'call at v:0 s:61',
              'call freeze_of v:0', 'call frozen_of v:0', 'call push v:0 nil', 'call put v:0 n:0 n:1',
              'call clear_of v:0', 'call put v:0 s:61 n:1', 'call put v:0 n:-99 n:1', 'call put v:0 n:'+str(10**100)+' n:1',
              'call freeze_of nil', 'call frozen_of nil', 'call frozen_of n:'+str(10**100),
              'save 2 identity s:6b6579', 'save 3 hash_of v:2 s:6f6c64',
              'call snapshot c:5 v:2', 'call at v:3 s:6b6579', 'call at v:3 v:2', 'call keys_of v:3',
              'call put v:3 s:6b6579 s:6e6577', 'call put v:3 n:0 n:8', 'call put v:3 nil n:9',
              'call identity v:3', 'call freeze_of v:3', 'call put v:3 nil n:10', 'call clear_of v:3',
              'call key_timing c:5 s:6265666f7265', 'call key_timing c:5 f:6265666f7265',
              'call graph_after c:5 s:6265666f7265', 'call graph_after c:4 s:6265666f7265',
              'call graph_after c:6 s:61', 'collect',
              'save 4 array_cycle', 'save 5 array_cycle', 'call same v:4 v:5', 'call equal v:4 v:5',
              'call equal v:4 nil', 'save 6 hash_cycle', 'save 7 hash_cycle', 'call equal v:6 v:7',
              'save 8 mixed_cycle', 'save 9 mixed_cycle', 'call equal v:8 v:9', 'call identity v:8',
              'call push v:4 n:1', 'call equal v:4 v:5', 'call clear_of v:4', 'call identity v:4']
    for token in ('n:0', 'n:-1', 'n:'+str(10**300), 'n:-'+str(10**300), 's:6162'):
        lines += [f'call text {token}']
    lines += ['call graph_forward s:61', 'call forward n:7', 'define identity step', 'call forward n:7', 'call graph_forward s:61', 'define identity identity',
              'call forward n:7', 'remove identity', 'call forward n:7', 'define identity identity']
    for token in ('s:', 's:68656c6c6f', string('λ🍩'.encode()), 's:0001', 's:'+('78'*8192), 'n:1', 'nil'):
        lines += [f'call response {token}']
    lines += ['save 10 response s:68656c6c6f', 'collect', 'call identity v:10',
              'call response_after c:2 s:61', 'call response s:61', 'define decorate decorate',
              'define response alternate_response', 'call response_after c:4 s:61', 'call response_after c:6 s:61', 'define response response',
              'remove render', 'call response s:61', 'define render render',
              'core string+ changed', 'call response s:61', 'core string+ builtin',
              'core bytesize changed', 'call response s:61', 'core bytesize builtin',
              'core bytesize builtin private', 'call response s:61', 'core bytesize builtin',
              'core integer-to_s builtin private', 'call response s:61', 'core integer-to_s builtin',
              'core hash[]= builtin private', 'call response s:61', 'call put v:3 nil n:9', 'core hash[]= builtin',
              'core hash-keys builtin private', 'call keys_of v:3', 'core hash-keys builtin',
              'core array[] builtin private', 'call at v:1 n:0', 'core array[] builtin', 'core array-size builtin private', 'call size_of v:1', 'call length_of v:1', 'core array-size builtin', 'core array-length builtin private', 'call length_of v:1', 'call size_of v:1', 'core array-length builtin',
              'core array<< builtin private', 'call push v:1 n:1', 'core array<< builtin',
              'core array== builtin private', 'call equal v:4 v:5', 'core array== builtin',
              'core hash== builtin private', 'call equal v:6 v:7', 'core hash== builtin',
              'visibility response private', 'call response s:61', 'call response_after c:0 s:61', 'visibility response public',
              'save 11 hash_of f:504154485f494e464f f:2f', 'call put v:11 f:51554552595f535452494e47 s:68656c6c6f',
              'call call v:11', 'call put v:11 f:504154485f494e464f f:2f6d697373696e67', 'call call v:11']
    # Every managed allocation and every buffer growth collects here. The value
    # oracle uses ordinary GC; stress must not change observable Ruby behavior.
    lines += ['stress 1', 'save 15 array_of s:61', 'call push v:15 s:62', 'save 16 hash_of s:61 s:62', 'call put v:16 s:63 s:64', 'save 12 empty_array', 'save 13 empty_hash', 'save 14 response s:72657461696e6564']
    rng = random.Random(4913)
    for i in range(64):
        token = 'n:'+str(rng.randint(-(2**100),2**100)) if i%3==0 else string(rng.randbytes(i%16))
        lines += [f'call push v:12 {token}', f'call put v:13 n:{i} v:12', 'collect',
                  f'call at v:12 n:{i}', f'call at v:13 n:{i}', 'call identity v:14']
    lines += ['call keys_of v:13', 'call size_of v:12', 'call size_of v:13',
              'call response_after c:4 s:61', 'call graph_after c:5 s:6265666f7265',
              'call key_timing c:5 s:6265666f7265', 'call graph_after c:6 s:61', 'call array_cycle', 'call hash_cycle',
              'call mixed_cycle', 'call shared_graph s:61', 'call clear_of v:12', 'call clear_of v:13',
              'call identity v:12', 'call identity v:13', 'call identity v:14', 'stress 0']
    lines += [f'drop {i}' for i in range(32)] + ['forget','collect']
    return lines


def verify(image,cpu):
    lines=corpus(); script='\n'.join(lines)+'\n'
    references={jit:execute(image,['ruby','--yjit' if jit=='yjit' else '--disable-yjit','tests/owned_runtime_reference.rb'],script,cpu) for jit in ('off','yjit')}
    assert references['off']==references['yjit']
    counts={}
    for base in (BASE,BASE+'-sanitized'):
        for mode in ('generic','leaf','uncached','native','inline'):
            actual=execute(image,[base+'/tumbler_owned',mode],script,cpu,{'ASAN_OPTIONS':'detect_leaks=1:halt_on_error=1','UBSAN_OPTIONS':'halt_on_error=1:print_stacktrace=1'})
            assert len(actual)==len(lines)==len(references['off'])
            for i,(expected,observed) in enumerate(zip(references['off'],actual)):
                assert expected==observed,(base,mode,i,lines[i],expected,observed)
            counts[base+'/'+mode]=len(actual)
    # A 20,001-deep live chain cannot rely on recursive C marking. The protocol
    # holds it without serializing it, avoiding an unrelated JSON depth limit.
    lifetimes={}
    for mode in ('generic','native','inline'):
        for base in (BASE,BASE+'-sanitized'):
            probe=['forget','collect','stats','hold 0 deep_graph n:20000','forget','collect','stats',
                   'drop 0','collect','stats','save 0 array_cycle','save 1 hash_cycle','save 2 mixed_cycle',
                   'forget','collect','stats','drop 0','drop 1','drop 2','collect','stats',
                   'stress 1','save 3 response s:6162','forget','collect','stats','call identity v:3','drop 3','forget','collect','stats']
            records=execute(image,[base+'/tumbler_owned',mode],'\n'.join(probe)+'\n',cpu,{'ASAN_OPTIONS':'detect_leaks=1:halt_on_error=1','UBSAN_OPTIONS':'halt_on_error=1'})
            baseline,deep,released,cycles,cycles_released,response,response_released=[records[i] for i in (2,6,9,15,20,25,30)]
            assert deep['live_objects']-baseline['live_objects']==20001
            assert deep['traced_edges']>=20000
            assert released['heap_bytes']==cycles_released['heap_bytes']==response_released['heap_bytes']==baseline['heap_bytes']
            assert cycles['live_objects']-baseline['live_objects']==4
            # All intermediate String values are dead after the explicit GC.
            assert response['live_objects']-baseline['live_objects']==5
            for stats in (baseline,deep,released,cycles,cycles_released,response,response_released):
                assert stats['root_frames']==stats['frame_depth']==0
            lifetimes[base+'/'+mode]={'baseline':baseline,'deep_live':deep,'deep_released':released,'cycles_live':cycles,'cycles_released':cycles_released,'response_live':response,'response_released':response_released}
    unsupported=execute(image,[BASE+'-sanitized/tumbler_owned','native'],'call hash_of c:0 nil\ncall hash_of nil c:0\ncall hash_of s:61 nil\ncall text nil\ncollect\nstats\n',cpu,{'ASAN_OPTIONS':'detect_leaks=1:halt_on_error=1','UBSAN_OPTIONS':'halt_on_error=1'})
    assert unsupported[0]['error']==unsupported[3]['error']=='TumblerUnsupportedOperand'
    assert unsupported[-1]['root_frames']==unsupported[-1]['frame_depth']==0
    # Primitive C callers get the same operand-rooting contract even without
    # VM/external slots. This catches roots accidentally overwritten by a clone.
    stem='work/owned-graph-roots'
    flags=['-O1','-g','-Iruntime','-fsanitize=address,undefined','-fno-omit-frame-pointer']
    run(command(image,['clang',*flags,'runtime/owned_runtime.c','tests/owned_graph_roots.c','-fno-sanitize-link-runtime','-lasan','-lubsan','-o',stem],writable=True),True)
    roots_probe=execute(image,[stem],cpu=cpu,env={'ASAN_OPTIONS':'detect_leaks=1:halt_on_error=1','UBSAN_OPTIONS':'halt_on_error=1'})
    assert roots_probe==[{'primitive_operand_roots':'passed','layouts':2}]
    # The leaf control has earlier scalar/String acceleration enabled, but the
    # response constructor remains VM bytecode. Isolate this change from that.
    construction={}
    for mode in ('generic','leaf','native','inline'):
        records=execute(image,[BASE+'/tumbler_owned',mode],'stats\ncall response s:61\nstats\n',cpu)
        before,after=records[0],records[2]
        construction[mode]={key:after[key]-before[key] for key in ('allocations','native_calls','generic_calls','graph_calls','instructions','container_allocations','cell_allocations')}
        assert construction[mode]['allocations']==(9 if mode=='generic' else 6) # includes input String
        assert construction[mode]['container_allocations']==3
        assert construction[mode]['cell_allocations']==(0 if mode=='inline' else 3)
        assert construction[mode]['graph_calls']==(1 if mode in ('native','inline') else 0)
    # Send compiled response graphs through an explicit host adapter into the
    # installed Rack::Lint. This verifies the data contract, not an embedded
    # server or Rack/gem execution inside the owned runtime.
    responses=execute(image,[BASE+'/tumbler_owned','native'],'call response s:\ncall response s:68656c6c6f\ncall response '+string('λ🍩'.encode())+'\n',cpu)
    payload='\n'.join(json.dumps(r) for r in responses)+'\n'
    rack=execute(image,['ruby','tests/owned_rack_contract.rb'],payload,cpu)
    assert len(rack)==3 and all(r['lint']=='passed' for r in rack)
    return {'differential_per_mode':counts,'differential_comparisons':sum(counts.values()),'corpus_sha256':hashlib.sha256(script.encode()).hexdigest(),
            'reference_jits':['off','yjit'],'lifetime_contracts':lifetimes,'construction_contracts':construction,'rack_host_adapter':rack,'explicit_unsupported_operands':unsupported,'primitive_operand_roots':roots_probe}


def benchmark(image,cpu,repeat):
    scenarios=[('response-small','response',1_000_000,[string(b'x'*64)]),('response-large','response',100_000,[string(b'x'*8192)]),
               ('identity-string','identity',5_000_000,[string(b'x'*64)])]
    modes=['generic','leaf','native','inline','ruby-off','ruby-yjit'];samples=[]
    for name,method,count,tokens in scenarios:
        for repetition in range(repeat):
            for mode in modes[repetition%6:]+modes[:repetition%6]:
                argv=['ruby','--yjit' if mode=='ruby-yjit' else '--disable-yjit','tests/owned_runtime_reference.rb'] if mode.startswith('ruby') else [BASE+'/tumbler_owned',mode]
                sample=execute(image,argv+['benchmark',method,str(count)]+tokens,cpu=cpu)[-1]
                sample.update(scenario=name,repetition=repetition,variant=mode,cpu_affinity=cpu);samples.append(sample)
                print(json.dumps({k:sample[k] for k in ('scenario','variant','repetition','cpu_seconds','allocated_objects')}),flush=True)
    summaries={}
    for name,_,_,_ in scenarios:
        subset=[s for s in samples if s['scenario']==name];assert len({s['checksum'] for s in subset})==1
        summaries[name]={}
        for mode in modes:
            group=[s for s in subset if s['variant']==mode]
            summaries[name][mode]={k:statistics.median(s[k] for s in group) for k in ('cpu_seconds','wall_seconds','allocated_objects','rss_kib','peak_rss_kib')}
            summaries[name][mode]['cpu_range']=[min(s['cpu_seconds'] for s in group),max(s['cpu_seconds'] for s in group)]
    return {'repeat':repeat,'samples':samples,'summaries':summaries,
            'measurement':'fresh process, 2000 warmup calls, CPU affinity on shared host; execution and deterministic acyclic graph checksum included',
            'control':'leaf disables only graph candidates; inline keeps native graphs but packs initial container cells beside the header; same C outer driver as native',
            'scope':'bounded response data construction; no network, Rack execution, Rails, concurrent load, or request latency',
            'ruby_driver':'Ruby outer loop and recursive graph checksum differ from C; report as end-to-end fixtures, not compiler-only speedups',
            'allocation_scope':'owned managed objects vs Ruby GC.stat; layouts and checksum bookkeeping differ'}


def main():
    parser=argparse.ArgumentParser(description=__doc__);parser.add_argument('action',choices=('verify','benchmark'));parser.add_argument('--cpu',type=int,default=4);parser.add_argument('--repeat',type=int,default=4);args=parser.parse_args()
    assert args.repeat>0 and args.cpu in os.sched_getaffinity(0)
    image=subprocess.check_output(['docker','image','inspect','--format','{{.Id}}',IMAGE],text=True).strip()
    paths=SOURCES+['tools/owned_graphs.py','tests/owned_rack_contract.rb','tests/owned_graph_roots.c']
    versions=run(command(image,['sh','-c','ruby --version && clang --version && opt --version']),True).stdout
    report={'schema_version':1,'date':datetime.now(timezone.utc).date().isoformat(),'image':image,'cpu':args.cpu,'runtime_versions':versions,'source_hashes':{p:digest(ROOT/p) for p in paths}}
    report['results']=verify(image,args.cpu) if args.action=='verify' else benchmark(image,args.cpu,args.repeat)
    target=ROOT/'benchmarks/results'/('owned-graphs-'+args.action+'.json');target.parent.mkdir(parents=True,exist_ok=True);target.write_text(json.dumps(report,indent=2)+'\n');print(target)


if __name__=='__main__':main()
