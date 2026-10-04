#!/usr/bin/env python3
"""Untimed static-file miss probe in the pinned production fixture."""
import json
import subprocess
from rails_milestone import ROOT, IMAGE, container, run
from rails_dispatch import digest


def main():
    image = subprocess.check_output(['docker','image','inspect','--format','{{.Id}}',IMAGE],text=True).strip()
    expected = json.loads((ROOT/'docs/results/rails-boundary-audit.json').read_text())['image']
    assert image == expected
    source = 'experiments/rails/static_lookup_probe.rb'
    before = digest(ROOT/source)
    output = run(container(image)+['sh','-c',
        'cp -R /tumbler/work/rails-production /tmp/store && cd /tmp/store && exec ruby --yjit /tumbler/'+source],True)
    report = json.loads(output.stdout)
    assert digest(ROOT/source) == before and report['checks'] == 8 and report['diagnostic_only']
    # Hash the exact library file read from the same immutable image.
    static = '/usr/local/bundle/gems/actionpack-8.1.2/lib/action_dispatch/middleware/static.rb'
    sha = run(container(image)+['ruby','-rdigest','-e','puts Digest::SHA256.file(ARGV.fetch(0)).hexdigest',static],True).stdout.strip()
    report.update(date='2026-10-04',image=image,probe_sha256=before,runner_sha256=digest(ROOT/'tools/rails_static_lookup.py'),
                  library_source={'path':static,'sha256':sha})
    path = ROOT/'benchmarks/results/rails-steady-static-lookup.json'
    path.write_text(json.dumps(report,indent=2)+'\n')
    print(path)


if __name__ == '__main__':
    main()
