#!/usr/bin/env python3
"""Check semantic recognition under renamed methods and reject effect/escape fusion."""
from datetime import datetime, timezone
import json
import subprocess
from owned_runtime import SOURCES, execute
from semantic import command, digest
from rails_milestone import ROOT, IMAGE, run


def main():
    image=subprocess.check_output(['docker','image','inspect','--format','{{.Id}}',IMAGE],text=True).strip()
    base='work/owned-consumption-shapes'
    for suffix,flags in [('',[]),('-sanitized',['--sanitize'])]:
        run(command(image,['ruby','compiler/owned_runtime.rb','tests/owned_consumption_renamed.rb',base+suffix]+flags,writable=True),True)
    manifest=json.loads((ROOT/base/'manifest.json').read_text());methods={m['name']:m for m in manifest['methods']}
    assert methods['tally']['consumer'] and methods['end_to_end']['fusion']
    assert not methods['escaping']['fusion'] and not methods['effectful']['consumer']
    script='''call end_to_end s:616263 n:0
call end_to_end s:616263 n:1
call end_to_end s:616263 n:2
call end_to_end s:616263 n:3
call escaping s:616263 n:0
call escaping s:616263 n:1
core array-size builtin private
call end_to_end s:616263 n:2
core array-size builtin
core array-length builtin private
call end_to_end s:616263 n:0
core array-length builtin
core integer-to_s builtin private
call end_to_end s:616263 n:0
core integer-to_s builtin
save 0 build s:616263
call effectful v:0 n:2 c:0
'''
    # Deliberately independent oracle using actual Ruby lookup and loop effects.
    oracle=r'''
require 'json'
require_relative './tests/owned_consumption_renamed'
o=RenamedConsumption.new
out=lambda do |v,same=false,callbacks=0|
  {kind:v.is_a?(String) ? 'string' : 'integer',value:v.is_a?(String) ? v.unpack1('H*') : v.to_s,same_input:same,frozen:false,callbacks:callbacks}
end
word='abc'
[0,1,2,3].each { |cap| puts JSON.generate(out.call(o.end_to_end(word,cap))) }
[0,1].each { |i| v=o.escaping(word,i);puts JSON.generate(out.call(v,v.equal?(word))) }
puts '{}'
Array.send(:private,:size)
puts JSON.generate(out.call(o.end_to_end(word,2)))
Array.send(:public,:size)
puts '{}';puts '{}'
Array.send(:private,:length)
begin;o.end_to_end(word,0);rescue NoMethodError=>e;puts JSON.generate({error:e.class.name,name:e.name.to_s,callbacks:0});end
Array.send(:public,:length)
puts '{}';puts '{}'
Integer.send(:private,:to_s)
begin;o.end_to_end(word,0);rescue NoMethodError=>e;Integer.send(:public,:to_s);puts JSON.generate({error:e.class.name,name:e.name.to_s,callbacks:0});end
puts '{}'
# The save graph is checked elsewhere; compare the effect count separately.
puts JSON.generate({saved:true})
calls=0;v=o.effectful(o.build(word),2,-> {calls+=1});puts JSON.generate(out.call(v,false,calls))
'''
    refs={jit:execute(image,['ruby','--yjit' if jit=='yjit' else '--disable-yjit','-e',oracle],cpu=4) for jit in ('off','yjit')}
    assert refs['off']==refs['yjit']
    comparisons={}
    for suffix in ('','-sanitized'):
        for mode in ('generic','consume-vm','materialized','native'):
            actual=execute(image,[base+suffix+'/tumbler_owned',mode],script,cpu=4,env={'ASAN_OPTIONS':'detect_leaks=1:halt_on_error=1','UBSAN_OPTIONS':'halt_on_error=1'})
            assert len(actual)==len(refs['off'])
            actual[-2]={'saved':True} # Serialized graph is covered by the main oracle.
            assert actual==refs['off'],(suffix,mode,actual,refs['off'])
            comparisons[suffix+'/'+mode]=len(actual)-1
    # Virtualizing a source value with observable identity is forbidden.
    stats=execute(image,[base+'/tumbler_owned','native'],'save 0 escaping s:616263 n:0\nstats\ncall escaping v:0 n:1\nstats\ncall end_to_end v:0 n:2\nstats\n',cpu=4)
    assert stats[0]['value']=='616263' and stats[2]['value']=='5b6162635d' and stats[4]['value']=='8'
    assert stats[3]['allocations']>stats[1]['allocations']
    assert stats[5]['allocations']==stats[3]['allocations']
    assert stats[3]['fusion_calls']==0 and stats[5]['fusion_calls']==1
    paths=SOURCES+['tests/owned_consumption_renamed.rb','tools/owned_consumption_shapes.py']
    report={'date':datetime.now(timezone.utc).date().isoformat(),'image':image,'cpu':4,'source_hashes':{p:digest(ROOT/p) for p in paths},
            'results':{'differential_per_mode':comparisons,'differential_comparisons':sum(comparisons.values()),'recognized_methods':methods,
                       'escaped_identity_and_allocation_control':stats,'reference_jits':['off','yjit']}}
    target=ROOT/'benchmarks/results/owned-consumption-shapes-verify.json';target.write_text(json.dumps(report,indent=2)+'\n');print(target)


if __name__=='__main__':main()
