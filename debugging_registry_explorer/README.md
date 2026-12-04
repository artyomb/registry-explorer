# Local debugging resources

This directory contains the writable development registry and optional inspection
samples. Data is git-ignored and outside the Docker build context. Image configs
may contain private build metadata; keep them local rather than shipping them to
production. Ordinary specs use their own fixtures.

- `legacy_registry/`: a small filesystem registry sample, about 209 MiB, for
  read-only scans and metadata inspection.
- `extracted_layer/`: an extracted nginx template and its directory listing.
  This is an inspection sample, not an application archive-reader cache.
- `config_snapshots/`: two JSON image configs for comparing build metadata/history.
- `registry_descriptor_cache_check.rb`: reproduces post-GC stale descriptors in
  pinned Registry 3.0.0 and 3.1.2, with/without descriptor caching. Uses actual
  explorer GC on disposable fixtures, then verifies HEAD, complete GET bodies,
  subsequent manifest validation, restart and forced byte re-upload. See
  [known registry issues](../src_registry_explorer/.knowledge/registry-known-issues.md).

`registry_data/` is the writable local development registry, copied from
`../registry_example_backup/` without hard links.
[docker-compose.yaml](docker-compose.yaml) and the shared IDE runs use this copy.
Tag creation, deletion and GC are enabled, so its contents will change during manual testing. The default
lock lives inside its v2 directory and is shared by Docker and the IDE.
The original backup remains untouched and is not mounted into either service.
`../temp/` is the DBG storage fallback, not the compose/IDE data source.

From the repository root, start both services with:

```sh
docker compose -f debugging_registry_explorer/docker-compose.yaml up --build -d
```

In the IDE, use the shared `registry-explorer (local Docker)` run configuration.
Each launch rebuilds with caching, reusing tool and gem installation layers when
only sources change. Specs still run when sources change. The explorer is at
`http://127.0.0.1:7003` and the Registry API at `http://127.0.0.1:5500`.
The native `config.ru` run remains available at `http://127.0.0.1:7000`; start only
`registry` with the same Compose file before using it.

Use [benchmarks](../src_registry_explorer/benchmarks/) for read-only refresh and
synthetic scaling measurements, and [integration specs](../src_registry_explorer/spec/integration/)
for destructive tests on separate disposable registry copies.

For a manual read-only scan of the small sample, from the repository root:

```sh
cd src_registry_explorer
CONSOLE_LEVEL=error bundle exec ruby benchmarks/refresh.rb \
  ../debugging_registry_explorer/legacy_registry/docker/registry/v2 5
```

Never run destructive integration specs on an original backup. Make a disposable
copy under `/tmp/registry-explorer-integration-...` first; see
[Backend Operations](../src_registry_explorer/.knowledge/backend-operations.md).

## Descriptor cache check

The standalone cache probe requires local Docker, `curl`, the explorer bundle and these
images (pull once before running):

```sh
docker pull registry:3.0.0@sha256:6c5666b861f3505b116bb9aa9b25175e71210414bd010d92035ff64018f9457e
docker pull registry:3.1.2@sha256:82f6ff4a7f982960c8aa51617fea3aabc485df6e55cce80d22deb1de36f1bc3c
cd src_registry_explorer
bundle exec ruby ../debugging_registry_explorer/registry_descriptor_cache_check.rb
```

The probe creates private `/tmp/registry-explorer-cache-check-*` data and
loopback-bound `registry-cache-check-*` containers, and removes them on
completion/failure. It does not use Compose data, production storage or the
supplied backup. It rejects non-Unix-socket Docker endpoints;
ensure the chosen daemon is local to this checkout. See the
[descriptor-cache investigation](../src_registry_explorer/.knowledge/descriptor-cache-gc.md)
for the failure mechanism and operational choices; the probe does not alter any
deployment settings or cleanup policy.
