# Registry Explorer

Registry Explorer is a Ruby/Sinatra web application for inspecting and maintaining
container images stored in a Distribution filesystem registry. It reads repository
metadata and blob files directly, and uses the registry HTTP API for retagging and
hard manifest deletion.

## Capabilities

- Browse nested repositories, tags, full image history and build metadata.
- Inspect manifests, configs, layers, archive members and attestation views.
- View unique-blob sizes, missing data and garbage-collection candidates.
- Optionally collect last observed manifest/blob access and client IP through
  registry notifications, with explicit unavailable and unverified states.
- Create tags from current or historical manifests without changing their digest.
- Apply history retention and garbage collection with registry-wide protection for
  current images, retained history, referrers and shared dependencies.

Read-only mode is the deployment default. During cleanup or garbage collection,
administrators must prevent external pushes, uploads, writers and native registry
GC. Explorer instances coordinate through a shared filesystem lock; that lock does
not coordinate Distribution itself.

Missing or invalid clearly identified attestations produce warnings during
deletion and cleanup rather than blocking them. Existing reachable image data
and shared current/history digests remain protected. Missing runnable image data
still blocks maintenance; health views continue to report attestation problems.

## Documentation

- [Service Guide](src_registry_explorer/README.md): entry points and tests.
- [Architecture](src_registry_explorer/.knowledge/architecture.md): scanning,
  snapshots, size calculations and maintenance safety.
- [Backend Operations](src_registry_explorer/.knowledge/backend-operations.md):
  configuration, deployment, validation and failure handling.
- [Performance](src_registry_explorer/.knowledge/performance.md): measurements,
  phase timings and benchmark instructions.
- [Debugging Resources](debugging_registry_explorer/README.md): local development
  data and optional inspection samples, outside the application Docker image.

## Local Development

The [debugging Compose file](debugging_registry_explorer/docker-compose.yaml) is
the only local development configuration. It enables retagging, deletion and GC
on a writable copy, never on the original backup. Before the first run, create
that copy without hard links:

```sh
cp -a --reflink=auto registry_example_backup debugging_registry_explorer/registry_data
docker compose -f debugging_registry_explorer/docker-compose.yaml up --build -d
```

Run the copy command only when `registry_data` does not exist; do not merge it into
an existing development registry. The Registry API is at `http://127.0.0.1:5500`
and the Docker explorer at `http://127.0.0.1:7003`.

In the IDE, run the shared `registry-explorer (local Docker)` configuration. It
builds before startup with Docker's cache enabled. Source-only changes reuse the
system-tool and gem installation layers; changing `Gemfile` or `Gemfile.lock`
reinstalls gems. The build still runs specs before starting the service.

For native Ruby debugging, use
`docker compose -f debugging_registry_explorer/docker-compose.yaml up -d registry`,
then run the shared `config.ru` configuration at `http://127.0.0.1:7000`.
It uses the same writable data without building the explorer Docker image.
The compose definition under `docker/` is for CI image builds, not local startup.

## Automatic Cleanup

Daily retention and garbage collection are opt-in:

```sh
export READ_ONLY_MODE=false
export REGISTRY_AUTO_CLEANUP='{"time_utc":"00:00","keep_last":10,"keep_days":30}'
```

`time_utc` is the daily UTC execution time. `keep_last` includes the current version;
`keep_days` protects recent build dates. Both conditions protect their union.
Either retention field may be null or omitted, but at least one must be configured.
Unset/empty configuration disables the scheduler. See
[Backend Operations](src_registry_explorer/.knowledge/backend-operations.md#automatic-cleanup)
for deployment, missed runs, shared state and external-push risks.

## Tests

```sh
cd src_registry_explorer
bundle install
bundle exec rake spec
```

Real-registry integration tests require a separate disposable copy of the data.
See [Backend Operations](src_registry_explorer/.knowledge/backend-operations.md)
before enabling these destructive tests.
