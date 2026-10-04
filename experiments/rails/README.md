# External Rails baseline

This fixture fetches the MIT-licensed [mfmfuyu/store](https://github.com/mfmfuyu/store)
at `32aa59370d4dd010ee2a5e21beea12adfc2bc9c4`, without modifying its application
source or dependency lockfile. The original MIT notice is in `LICENSE`.
`Gemfile` and `Gemfile.lock` are verbatim dependency snapshots for the image build.

Use ordinary local CRuby before assessing compiler coverage. Ruby stays inside
Docker; no host Ruby installation is required. Dependency builds use the network;
app execution has no network and uses a disposable SQLite database in `/tmp`.

```sh
python3 tools/rails.py fetch
docker pull ruby:3.4.7-alpine
python3 tools/rails.py image --runtime app
python3 tools/rails.py image --runtime compiler
python3 tools/rails.py upstream-test --runtime app
python3 tools/rails.py upstream-test --runtime compiler
python3 tools/rails.py verify --runtime app
python3 tools/rails.py coverage --runtime compiler
python3 tools/rails.py matrix --repeat 4
python3 tools/rails.py profile --runtime app --jit yjit
python3 tools/rails.py profile --runtime compiler --jit yjit
```

The compiler image requires the existing `tumbler-native-dev:local` image. Build
that with `python3 tools/native.py image` when absent. Base image content IDs are
captured when building; gem versions remain frozen. StackProf 0.2.28 is an
additional diagnostic gem, loaded only by the separate profiling action. Its
presence does not change the app lockfile.

Upstream tests and a separate request probe establish behavior. The probe covers
anonymous list/detail access, missing records, write authentication, failed and
successful login, form rendering, invalid product validation, create/update/delete,
SQL-looking literal input, HTML escaping, and logout. These checks do not establish
browser/JavaScript, streaming, mail-delivery or background-job compatibility.

`matrix` rotates four CRuby/JIT configurations through fresh processes, then saves
one report per configuration with all repetitions. It measures 1,000 sequential
in-process requests: 500 index requests over 100 products and 500 detail requests.
This includes Rails middleware, routing, ORM, templates and the integration client.
It measures no HTTP server, concurrency limit or sustainable network throughput.

The test environment is eager-loaded; forgery protection is disabled by the
upstream test configuration, top-level Rails/ActiveRecord loggers use `/dev/null`,
and Bootsnap is disabled. Existing framework logging overhead remains.
Treat memory as this test process's RSS, including test gems, SQLite, the integration
client and YJIT. Ruby object bytes do not include all native memory. SQL/view spans
are collected separately and overlap; do not sum them as CPU attribution.

`coverage` checks every unchanged `app/**/*.rb` file against the current frontend.
It additionally checks verbatim isolated method definitions to distinguish class
loading from method-body limitations. Isolated acceptance is not safe installation
into the original class and is not Rails compilation.

Before running, the harness checks the pinned commit, source cleanliness, and
identical dependency snapshots. If an app bug appears, preserve the original
baseline, record a separate patch and its behavior test, and make the fixed
baseline explicit before attributing any failure to Tumbler.

## Compiled class path and production HTTP

The separate class frontend now compiles the original product controller bodies
and Rails' tag-construction method. It runs the original prepared app through
ordinary Puma and CRuby; no packaged Tumbler executable/server exists yet.

```sh
python3 tools/rails_milestone.py build
python3 tools/rails_milestone.py prepare
python3 tools/rails_milestone.py semantic-check
python3 tools/rails_milestone.py upstream-test
python3 tools/rails_milestone.py verify
python3 tools/rails_milestone.py benchmark --jit yjit --concurrency 1 --repeat 4
python3 tools/rails_milestone.py benchmark --jit off --concurrency 1 --repeat 4
python3 tools/rails_milestone.py benchmark --jit yjit --concurrency 4 --repeat 4
```

`prepare` replaces only the ignored production snapshot, creates its SQLite
schemas, precompiles assets, and seeds one fixture user and 100 products. Each run
copies that snapshot into a disposable container. Production checks use real
CSRF tokens and include an invalid-token rejection. Development/test gems are
excluded; the upstream-test action loads test dependencies separately.

The local TCP client and Puma server run in separate processes. Four modes rotate
through four repetitions, with 200 warmups then 500 mixed index/detail requests
offered at 250 requests/second. Concurrency, scheduled/service latency, dispatch
lateness, server CPU/GC/allocations and RSS/after-GC memory are recorded. These
short bursts do not establish maximum sustainable throughput. See the
[class-path report](../../docs/rails-class-path.md) for results and restrictions.

The newer [steady measurements](../../docs/rails-steady.md) reuse the boundary
units with 2,000 warmups, 5,000 requests per timing window, three rotating modes,
and per-thread server/client CPU affinity. Use `tools/rails_steady.py` for timing
and separate complete-route CPU/object profiles. Its selected audit verifies
every input fingerprint, method counter, response hash, and live thread mask.
Profiling is explicitly diagnostic and is absent from primary timing processes.
