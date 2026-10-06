#!/usr/bin/env python3
"""Compare native activation code size with the preceding compiler on identical source."""
import hashlib,io,json,subprocess,tarfile
from pathlib import Path
from owned_activations import BASE,SOURCE,assemble,PATHS
from rails_milestone import ROOT,IMAGE,run
from semantic import command,digest

def main():
    image=subprocess.check_output(['docker','image','inspect','--format','{{.Id}}',IMAGE],text=True).strip()
    ref=subprocess.check_output(['git','rev-parse','629442c'],cwd=ROOT,text=True).strip()
    archive=subprocess.check_output(['git','archive',ref,'compiler','runtime'],cwd=ROOT)
    baseline=ROOT/'work/owned-activation-baseline';baseline.mkdir(exist_ok=True)
    with tarfile.open(fileobj=io.BytesIO(archive)) as contents:
        contents.extractall(baseline,filter='data')
    assemble();(baseline/'source.rb').write_bytes((ROOT/SOURCE).read_bytes())
    run(command(image,['sh','-c','cd work/owned-activation-baseline && ruby compiler/owned_runtime.rb source.rb build'],writable=True),True)
    binaries={'prior_compiler':'work/owned-activation-baseline/build/tumbler_owned','native_activations':BASE+'/tumbler_owned'}
    size=run(command(image,['llvm-size','--format=berkeley',*binaries.values()]),True).stdout
    rows=size.strip().splitlines()[1:];assert len(rows)==2,size
    result={}
    for (name,path),line in zip(binaries.items(),rows):
        fields=line.split();values=list(map(int,fields[:4]))
        result[name]={'text_bytes':values[0],'data_bytes':values[1],'bss_bytes':values[2],
                      'file_bytes':(ROOT/path).stat().st_size,'binary_sha256':digest(ROOT/path)}
    report={'schema_version':1,'date':'2026-10-05','image':image,'prior_ref':ref,'fixture_sha256':digest(ROOT/SOURCE),
            'source_hashes':{path:digest(ROOT/path) for path in PATHS+['tools/owned_activation_footprint.py']},
            'archive_sha256':hashlib.sha256(archive).hexdigest(),'results':result,
            'scope':'Same assembled Ruby fixture and pinned compiler flags. File size includes debug data; ELF text/data/bss recorded separately. This is not a process-RAM measurement.'}
    target=ROOT/'benchmarks/results/owned-activations-footprint.json';target.write_text(json.dumps(report,indent=2)+'\n');print(target)
if __name__=='__main__':main()
