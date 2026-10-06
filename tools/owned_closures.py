#!/usr/bin/env python3
"""Differential closures/unwinding experiment over the standalone owned writer."""
import argparse
import hashlib
import json
import os
import random
import statistics
import subprocess
from owned_runtime import SOURCES, execute, string
from owned_writer import MODES, SAN_ENV
from semantic import command, digest
from rails_milestone import ROOT, IMAGE, run

BASE='build/owned-closure'
REF_ENV={'TUMBLER_OWNED_FIXTURE':'owned_closure_fixture'}
PATHS=SOURCES+['tests/owned_closure_fixture.rb','tests/owned_closure_roots.c','tools/owned_closures.py']


def build(image):
    for suffix,flags in [('',[]),('-sanitized',['--sanitize'])]:
        run(command(image,['ruby','compiler/owned_runtime.rb','tests/owned_closure_fixture.rb',BASE+suffix]+flags,writable=True),True)


def corpus():
    rng=random.Random(10506);lines=[]
    for text in [b'',b'hello','λ🍩'.encode(),b'\x00\xff',b'x'*8192]+[rng.randbytes(rng.randrange(128)) for _ in range(15)]:
        for frozen in (False,True):
            for fail in (-1,0,1,2,3,4):
                for mode in (0,4,5,6):
                    lines += [f'save 0 identity {string(b"PRE",frozen)}',f'call exercise {string(text)} v:0 c:{mode} n:{fail}','call identity v:0']
        lines += [f'save 0 make_writer s:505245',f'call invoke v:0 {string(text)}','collect',f'call invoke v:0 {string(text)}',
                  f'call boxed_parameter {string(text)}',f'call shadow {string(text)}']
    lines += ['save 0 bindings s:61','save 1 at v:0 n:0','save 2 at v:0 n:1','call call_zero v:1',
              'call invoke v:2 s:6263','collect','call call_zero v:1','call invoke v:2 nil','call call_zero v:1',
              'save 3 nested s:61','save 4 invoke v:3 s:6263','call call_zero v:4','call invoke v:3 s:6465','collect','call call_zero v:4',
              'save 5 cycle s:61','call call_zero v:5','call equal_identity v:5 v:5',
              'call invoke v:5 nil','call invoke v:4 nil','call invoke nil nil']
    for mode in (0,2,4,5,6):
        lines += [f'call tail c:{mode} s:61 s:','define decorate decorate',
                  f'call exercise s:61 s: c:{mode} n:2','define decorate decorate']
    for core in ('string<<','string+','bytesize','integer-to_s','array-length','+'):
        for changed in ('builtin private', 'changed' if core in ('string<<','string+','bytesize','+') else 'builtin'):
            lines += [f'core {core} {changed}','call exercise s:61 s: c:0 n:2','call local_run s:61 s: n:4',f'core {core} builtin']
    lines += ['save 6 make_writer s:','call invoke v:6 s:61','define decorate alternate_decorate','call invoke v:6 s:61',
              'define decorate decorate','remove render','call invoke v:6 s:61','define render render',
              'visibility write_parts private','call invoke v:6 s:61','visibility write_parts public',
              'define write_parts identity','call invoke v:6 s:61','define write_parts write_parts']
    for token in ('nil','true','s:61','f:61'):
        lines += [f'save 7 identity {token}','call ensure_error v:7','call identity v:7','call unmatched v:7','call identity v:7',
                  'call otherwise v:7 false','call identity v:7','call otherwise v:7 true','call identity v:7']
    # First native chunk commits, later invalid chunk enters the VM and raises.
    lines += ['save 8 parts s:61','save 9 at v:8 n:2','call put v:9 n:1 nil','save 10 identity s:',
              'call recover_native v:8 v:10 n:4','call identity v:10','call put v:9 n:1 s:62',
              'call cleanup_call v:8 v:10 n:4','call identity v:10']
    lines += ['stress 1']
    for i in range(24):
        lines += ['save 11 make_writer s:','collect','call invoke v:11 s:61','collect',
                  'save 12 nested s:61','save 13 invoke v:12 s:62','drop 12','forget','collect','call call_zero v:13',
                  'call exercise s:61 s: c:4 n:2','call ensure_error s:','save 14 cycle s:61','drop 14','forget','collect']
    lines += ['stress 0']+[f'drop {i}' for i in range(32)]+['forget','collect']
    return lines


def verify(image,cpu):
    lines=corpus();script='\n'.join(lines)+'\n'
    refs={jit:execute(image,['ruby','--yjit' if jit=='yjit' else '--disable-yjit','tests/owned_runtime_reference.rb'],script,cpu,REF_ENV) for jit in ('off','yjit')}
    assert refs['off']==refs['yjit']
    counts={}
    for suffix in ('','-sanitized'):
        for mode in MODES+('heap-closures',):
            actual=execute(image,[BASE+suffix+'/tumbler_owned',mode],script,cpu,SAN_ENV)
            assert len(actual)==len(refs['off'])==len(lines)
            for i,(expected,observed) in enumerate(zip(refs['off'],actual)):
                assert expected==observed,(suffix,mode,i,lines[i],expected,observed)
            counts[suffix+'/'+mode]=len(actual)
    lifetimes={}
    for mode in ('generic','native'):
        probe='forget\ncollect\nstats\nstress 1\nsave 0 make_writer s:61\nforget\ncollect\nstats\ncall invoke v:0 s:62\nforget\ncollect\nstats\ndrop 0\nforget\ncollect\nstats\nsave 1 cycle s:61\ndrop 1\nforget\ncollect\nstats\n'
        r=execute(image,[BASE+'-sanitized/tumbler_owned',mode],probe,cpu,SAN_ENV)
        base,held,used,released,cycle=[r[i] for i in (2,7,11,15,20)]
        assert held['live_objects']-base['live_objects']==3
        assert used['live_objects']==held['live_objects']
        assert released['heap_bytes']==cycle['heap_bytes']==base['heap_bytes']
        assert all(s['root_frames']==s['frame_depth']==0 for s in (base,held,used,released,cycle))
        lifetimes[mode]={'baseline':base,'escaped':held,'after_call':used,'released':released,'cycle_released':cycle}
    # Compare the pure native writer after effects against materialization,
    # with exactly two lexical cells + one closure allocated per call.
    contracts={}
    for mode in ('generic','materialized','heap-closures','native'):
        probe='save 0 identity s:61\nsave 1 identity s:\nstats\ncall local_run v:0 v:1 n:4\nstats\ncall rescued_run v:0 v:1 n:4\nstats\n'
        r=execute(image,[BASE+'/tumbler_owned',mode],probe,cpu)
        fields=('allocations','instructions','writer_fusion_calls','bytes_written')
        contracts[mode]=[{k:r[b][k]-r[a][k] for k in fields} for a,b in ((2,4),(4,6))]
        assert all(d['allocations']=={'generic':14,'materialized':5,'heap-closures':3,'native':0}[mode] for d in contracts[mode])
        assert r[3]['value']==('3c703e5b615d3c2f703e'+'61')*1+'3c703e5b615d3c2f703e'
        assert r[-1]['root_frames']==r[-1]['frame_depth']==0
    flags=['-O1','-g','-Iruntime','-fsanitize=address,undefined','-fno-omit-frame-pointer']
    probe='work/owned-closure-roots'
    run(command(image,['clang',*flags,'runtime/owned_runtime.c','tests/owned_closure_roots.c','-fno-sanitize-link-runtime','-lasan','-lubsan','-o',probe],writable=True),True)
    roots=execute(image,[probe],cpu=cpu,env=SAN_ENV)
    assert roots[0]['unwind_and_cancellation']=='passed'
    negatives={
        'proc':'proc { 1 }','nonlocal-block':'[1].each { break }','return':'-> { return 1 }',
        'binding':'-> { binding }','rescue-binding':'begin; raise RuntimeError; rescue => e; e; end',
        'optional':'->(x=1) { x }','implicit':'-> { it }','reraise':'begin; raise RuntimeError; rescue; raise; end',
        'dynamic-raise':'raise value','custom-rescue':'begin; value; rescue UnknownError; value; end'}
    rejected={}
    for name,body in negatives.items():
        source=f'work/closure-negative-{name}.rb';(ROOT/source).write_text(f'class Bad; def test(value); {body}; end; end\n')
        r=subprocess.run(command(image,['ruby','compiler/owned_runtime.rb',source,'work/closure-negative-build'],writable=True),cwd=ROOT,capture_output=True,text=True)
        assert r.returncode!=0,(name,r.stdout,r.stderr)
        rejected[name]=r.stderr.strip()
    return {'differential_comparisons':sum(counts.values()),'differential_per_mode':counts,'corpus_sha256':hashlib.sha256(script.encode()).hexdigest(),
            'reference_jits':['off','yjit'],'escaped_and_cyclic_lifetimes':lifetimes,'allocation_contracts':contracts,
            'unwind_probe':roots,'unsupported_syntax_rejected':rejected,'sanitizers':['address','undefined','leak']}


def benchmark(image,cpu,repeat):
    scenarios=[('success-small','local_run',200000,[string(b'x'*64),'s:','n:4']),
               ('success-large','local_run',30000,[string(b'x'*8192),'s:','n:4']),
               ('rescued-small','rescued_run',200000,[string(b'x'*64),'s:','n:4']),
               ('rescued-large','rescued_run',30000,[string(b'x'*8192),'s:','n:4'])]
    modes=['generic','materialized','native','ruby-off','ruby-yjit'];samples=[]
    for name,method,count,tokens in scenarios:
        for repetition in range(repeat):
            for mode in modes[repetition%5:]+modes[:repetition%5]:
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
    return {'repeat':repeat,'samples':samples,'summaries':summaries,
            'measurement':'CPU 4 shared host; rotating fresh processes; 2000 warmup calls; matched C driver for owned controls',
            'verification':'timed length/end-byte checksum and final complete output FNV-1a outside timing; differential bytes separately',
            'scope':'owned lambda/cell/unwind machinery around retained in-memory writes; no general Ruby/Rails compatibility',
            'controls':'generic VM; native materialized producer/writer; native fused writer; CRuby 4.0.7 off/YJIT reference (different Ruby driver)',
            'memory':'warmup included in peak RSS; captured cells and closures traced; cleared String retains capacity; allocation counts differ by runtime'}


def main():
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('action',choices=('build','verify','benchmark'));p.add_argument('--cpu',type=int,default=4);p.add_argument('--repeat',type=int,default=4);a=p.parse_args()
    assert a.repeat>0 and a.cpu in os.sched_getaffinity(0)
    image=subprocess.check_output(['docker','image','inspect','--format','{{.Id}}',IMAGE],text=True).strip()
    if a.action=='build':build(image);return
    report={'schema_version':1,'date':'2026-10-05','image':image,'cpu':a.cpu,'source_hashes':{path:digest(ROOT/path) for path in PATHS},
            'runtime_versions':run(command(image,['sh','-c','ruby --version && clang --version && opt --version']),True).stdout}
    report['results']=verify(image,a.cpu) if a.action=='verify' else benchmark(image,a.cpu,a.repeat)
    target=ROOT/'benchmarks/results'/f'owned-closures-{a.action}.json';target.write_text(json.dumps(report,indent=2)+'\n');print(target)


if __name__=='__main__':main()
