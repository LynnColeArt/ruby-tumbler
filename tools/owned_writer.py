#!/usr/bin/env python3
"""Verify actual retained output bytes and compare writer/fusion controls."""
import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
import random
import statistics
import subprocess
from owned_runtime import SOURCES, execute, string
from semantic import command, digest
from rails_milestone import ROOT, IMAGE, run

BASE='build/owned-writer'
MODES=('generic','leaf','uncached','native','inline','consume-vm','materialized')
REF_ENV={'TUMBLER_OWNED_FIXTURE':'owned_writer_fixture'}
SAN_ENV={'ASAN_OPTIONS':'detect_leaks=1:halt_on_error=1','UBSAN_OPTIONS':'halt_on_error=1:print_stacktrace=1'}
PATHS=SOURCES+['tests/owned_writer_fixture.rb','tests/owned_writer_roots.c','tools/owned_writer.py']


def build(image):
    for suffix,flags in [('',[]),('-sanitized',['--sanitize'])]:
        run(command(image,['ruby','compiler/owned_runtime.rb','tests/owned_writer_fixture.rb',BASE+suffix]+flags,writable=True),True)


def corpus():
    rng=random.Random(61054);lines=[]
    texts=[b'',b'hello','λ🍩'.encode(),b'\x00\xff\xc0\x80',b'x'*8192]+[rng.randbytes(rng.randrange(128)) for _ in range(20)]
    limits=(-2,0,1,2,3,4,16,2048,10**100,-10**100)
    for text in texts:
        for frozen in (False,True):
            token=string(text,frozen)
            for limit in limits:
                lines += [f'call fresh {token} n:{limit}',f'call fresh_parts {token} n:{limit}',
                          f'call write_parts {token} s:505245 n:{limit}',f'call write_parts {token} f:505245 n:{limit}']
        for limit in (-1,0,1,2,4):
            lines += [f'save 0 identity {string(text)}',f'call write_parts v:0 v:0 n:{limit}','call identity v:0']
    for destination in ('nil','true','s:61','f:61'):
        for chunk in ('nil','true','n:1','n:-1',f'n:{2**100}','s:','s:6263'):
            lines += [f'save 0 identity {destination}',f'call append v:0 {chunk}','call identity v:0']
    # Integer concat is a UTF-8 codepoint operation; the writer declines this
    # fast path before writes and the bytecode primitive handles it correctly.
    for code in (0,127,128,2047,2048,0xd800,0xffff,0x10000,0x10ffff,0x110000):
        lines += [f'call append s: n:{code}',f'call append f: n:{code}']
    lines += ['call write','call emit','call write s:61 s: n:1 n:2',
              'call write_empty s:61 s:505245 n:1','call write_empty s:61 f:505245 nil',
              'call write nil nil n:0','call write n:1 f: n:1','call fresh nil n:0',
              'save 0 parts s:6162','save 1 at v:0 n:2','save 2 identity s:505245',
              'call put v:1 n:1 nil','call emit v:0 v:2 n:1','call clear v:2',
              'call emit v:0 v:2 n:2','call identity v:2','call clear v:2',
              'call emit v:0 v:2 n:0','call put v:1 n:1 n:955','call emit v:0 v:2 n:4',
              'call identity v:2','call put v:1 n:1 v:2','call clear v:2','call emit v:0 v:2 n:4','call identity v:2',
              'call put v:1 n:1 nil','call effectful v:0 v:2 n:2 c:6','call identity v:2',
              'save 3 hash n:2 v:1','call emit v:3 s: n:1',
              'call emit nil s: n:0','call emit true s: n:0',
              'save 4 empty_array','call emit v:4 s: n:0',
              'hold 4 push v:4 nil','hold 4 push v:4 nil','hold 4 push v:4 v:4','call emit v:4 s: n:1',
              'save 5 empty_array','call emit v:0 v:5 n:1','call identity v:5','call emit v:0 v:1 n:8',
              'call write_parts s:61 n:1 n:0','call write_parts s:61 n:1 n:-1']
    # Invalidate warmed transitive and consumer proofs, including ignored
    # header work and the writer operator, then restore original bodies.
    lines += ['call fresh_parts s:61','define emit identity','call fresh_parts s:61','define emit emit',
              'define parts response','call fresh_parts s:61','define parts parts',
              'remove render','call fresh_parts s:61 n:0','define render render',
              'visibility emit private','call fresh_parts s:61','call emit v:0 s: n:1','visibility emit public',
              'visibility write private','call fresh s:61','call write s:61 s:','visibility write public']
    for core in ('array[]','array-length','<','+','string<<','string+','bytesize','integer-to_s','string-clear'):
        lines += [f'core {core} builtin private','call fresh s:61 n:0','call fresh s:61 n:1',
                  'call fresh_parts s:61 n:0','call fresh_parts s:61 n:4','call reuse s:61 s: n:1',f'core {core} builtin']
    for core in ('string<<','string+','bytesize','+'):
        lines += [f'core {core} changed','call fresh s:61 n:0','call fresh s:61 n:1',
                  'call fresh_parts s:61 n:4',f'core {core} builtin']
    lines += ['call after c:2 s:61 s: n:4','define decorate decorate','call after c:3 s:61 s: n:4','core + builtin']
    for callback in (0,4,5,6):
        lines += [f'call after c:{callback} s:61 s: n:4',f'call after_destination c:{callback} s:61 s: n:4']
    lines += ['stress 1','save 6 identity s:61','save 7 identity s:505245']
    for i in range(24):
        lines += [f'call write_parts v:6 v:7 n:{i%6-1}','call clear v:7',
                  'call after c:4 v:6 v:7 n:4','call clear v:7','call identity v:6','collect',
                  'call write_parts v:6 v:6 n:1','call clear v:6','call append v:6 s:61']
    lines += ['stress 0','save 8 empty_array']+[f'hold 8 push v:8 s:61' for _ in range(2050)]
    lines += ['save 9 array nil','hold 9 push v:9 v:8','call emit v:9 s: n:2048','call emit v:9 s: n:2049']
    lines += [f'drop {i}' for i in range(32)]+['forget','collect']
    return lines


def verify(image,cpu):
    lines=corpus();script='\n'.join(lines)+'\n'
    refs={jit:execute(image,['ruby','--yjit' if jit=='yjit' else '--disable-yjit','tests/owned_runtime_reference.rb'],script,cpu,REF_ENV) for jit in ('off','yjit')}
    assert refs['off']==refs['yjit']
    counts={}
    for suffix in ('','-sanitized'):
        for mode in MODES:
            actual=execute(image,[BASE+suffix+'/tumbler_owned',mode],script,cpu,SAN_ENV)
            assert len(actual)==len(refs['off'])==len(lines)
            for i,(expected,observed) in enumerate(zip(refs['off'],actual)):
                assert expected==observed,(suffix,mode,i,lines[i],expected,observed)
            counts[suffix+'/'+mode]=len(actual)
    manifest=json.loads((ROOT/BASE/'manifest.json').read_text());methods={m['name']:m for m in manifest['methods']}
    assert methods['emit']['writer'] and methods['write']['writer_fusion'] and methods['write_parts']['writer_fusion']
    assert not methods['effectful']['writer'] and not methods['after']['writer_fusion']
    fields=('allocations','instructions','writer_calls','writer_fusion_calls','string_growths','bytes_written')
    contracts={}
    for mode in ('generic','consume-vm','materialized','native'):
        probe='save 0 identity s:6162\nsave 1 identity s:\nstats\ncall write_parts v:0 v:1 n:4\nstats\ncall clear v:1\ncall write_parts v:0 v:1 n:4\nstats\ncall write_parts v:0 v:0 n:4\nstats\n'
        r=execute(image,[BASE+'/tumbler_owned',mode],probe,cpu)
        differences=[{k:r[b][k]-r[a][k] for k in fields} for a,b in ((2,4),(4,7),(7,9))]
        first,reuse,alias=differences
        assert first['allocations']==reuse['allocations']==(11 if mode=='generic' else 0 if mode=='native' else 5)
        assert first['bytes_written']==reuse['bytes_written']==24 and alias['bytes_written']==35
        assert reuse['string_growths']==0 and first['string_growths']>0
        assert first['writer_fusion_calls']==(1 if mode=='native' else 0)
        assert alias['writer_fusion_calls']==0 and alias['allocations']>0
        assert r[-1]['root_frames']==r[-1]['frame_depth']==0
        contracts[mode]={'initial':first,'reuse':reuse,'aliased':alias}
    lifetimes={}
    for mode in ('generic','materialized','native'):
        probe='forget\ncollect\nstats\nsave 0 fresh_parts s:6162\nforget\ncollect\nstats\ncall identity v:0\ncall clear v:0\nforget\ncollect\nstats\ndrop 0\nforget\ncollect\nstats\n'
        r=execute(image,[BASE+'-sanitized/tumbler_owned',mode],probe,cpu,SAN_ENV)
        base,retained,cleared,released=[r[i] for i in (2,6,11,15)]
        assert retained['live_objects']-base['live_objects']==1
        assert retained['heap_bytes']==cleared['heap_bytes']
        assert released['heap_bytes']==base['heap_bytes']
        lifetimes[mode]={'baseline':base,'output_retained':retained,'output_cleared':cleared,'released':released}
    primitive='work/owned-writer-roots'
    flags=['-O1','-g','-Iruntime','-fsanitize=address,undefined','-fno-omit-frame-pointer']
    run(command(image,['clang',*flags,'runtime/owned_runtime.c','tests/owned_writer_roots.c','-fno-sanitize-link-runtime','-lasan','-lubsan','-o',primitive],writable=True),True)
    roots=execute(image,[primitive],cpu=cpu,env=SAN_ENV)
    assert len(roots)==1 and roots[0]['writer_primitive_roots']==roots[0]['cancellation']=='passed'
    assert 0<=roots[0]['committed_prefix_bytes']<2048*65536
    unsupported=execute(image,[BASE+'-sanitized/tumbler_owned','native'],'call append n:1 n:2\ncollect\nstats\n',cpu,SAN_ENV)
    assert unsupported[0]['error']=='TumblerUnsupportedOperand'
    assert unsupported[-1]['root_frames']==unsupported[-1]['frame_depth']==0
    return {'differential_per_mode':counts,'differential_comparisons':sum(counts.values()),'corpus_sha256':hashlib.sha256(script.encode()).hexdigest(),
            'reference_jits':['off','yjit'],'allocation_and_alias_contracts':contracts,'retained_capacity_and_lifetimes':lifetimes,'primitive_roots_and_cancellation':roots,
            'recognized_methods':methods,'sanitizers':['address','undefined','leak'],'unsupported_integer_shift':unsupported}


def benchmark(image,cpu,repeat):
    # Growing output is bounded at about 4 MiB; final complete-byte hashes are
    # checked independently of the cheap timed result checksum.
    scenarios=[('fresh-small','fresh_parts',400_000,[string(b'x'*64),'n:4']),
               ('fresh-large','fresh_parts',30_000,[string(b'x'*8192),'n:4']),
               ('reuse-small','reuse_parts',400_000,[string(b'x'*64),'s:','n:4']),
               ('reuse-large','reuse_parts',30_000,[string(b'x'*8192),'s:','n:4']),
               ('growing-small','write_parts',20_000,[string(b'x'*64),'s:','n:4']),
               ('partial-large','reuse_parts',30_000,[string(b'x'*8192),'s:','n:1']),
               ('identity-control','identity',2_000_000,[string(b'x'*64)])]
    modes=['generic','consume-vm','materialized','native','ruby-off','ruby-yjit'];samples=[]
    for name,method,count,tokens in scenarios:
        for repetition in range(repeat):
            for mode in modes[repetition%6:]+modes[:repetition%6]:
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
            summaries[name][mode]={k:statistics.median(s[k] for s in group) for k in ('cpu_seconds','wall_seconds','allocated_objects','rss_kib','peak_rss_kib')}
            summaries[name][mode]['cpu_range']=[min(s['cpu_seconds'] for s in group),max(s['cpu_seconds'] for s in group)]
    return {'repeat':repeat,'samples':samples,'summaries':summaries,'measurement':'CPU 4; shared host; rotating fresh processes; 2000 warmup calls; same C driver across owned modes',
            'verification':'timed length/end-byte checksum; full final output FNV-1a hash outside timing; exact differential bytes in verification',
            'scope':'real in-memory output bytes and retained buffers; no network, Rack executor, Rails, backpressure, or response latency',
            'controls':'generic VM; consume-vm native producer with VM writer; materialized native producer/writer; native fused fragments',
            'memory':'warmup included in peak RSS; buffers retain capacity after clear; managed bytes include spare capacity; Ruby and C drivers/layouts differ'}


def main():
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('action',choices=('build','verify','benchmark'));p.add_argument('--cpu',type=int,default=4);p.add_argument('--repeat',type=int,default=4);a=p.parse_args()
    assert a.repeat>0 and a.cpu in os.sched_getaffinity(0)
    image=subprocess.check_output(['docker','image','inspect','--format','{{.Id}}',IMAGE],text=True).strip()
    if a.action=='build':build(image);return
    report={'schema_version':1,'date':datetime.now(timezone.utc).date().isoformat(),'image':image,'cpu':a.cpu,'source_hashes':{path:digest(ROOT/path) for path in PATHS},
            'runtime_versions':run(command(image,['sh','-c','ruby --version && clang --version && opt --version']),True).stdout}
    report['results']=verify(image,a.cpu) if a.action=='verify' else benchmark(image,a.cpu,a.repeat)
    target=ROOT/'benchmarks/results'/f'owned-writer-{a.action}.json';target.write_text(json.dumps(report,indent=2)+'\n');print(target)


if __name__=='__main__':main()
