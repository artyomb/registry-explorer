# Backend operations

## Configuration

| Variable | Default / meaning |
| --- | --- |
| REGISTRY_STORAGE_ROOT | /var/lib/registry; parent containing docker/registry/v2 |
| REGISTRY_ROOT | Optional exact v2 filesystem root |
| REGISTRY_HOST | HTTP(S) API URL; bare host:port remains supported |
| IMAGES_REGISTRY_HOST | Registry hostname displayed in image references |
| READ_ONLY_MODE | true; enforced below every mutation entry point; DBG defaults to false |
| REGISTRY_AUTO_CLEANUP | Empty/absent disables; JSON daily UTC schedule and retention policy |
| STORAGE_LOCK_PATH | v2/.registry-explorer.lock; same underlying file across instances |
| CACHE_AUTO_REFRESH | true; worker starts lazily on first data access |
| CACHE_REFRESH_INTERVAL | 1800 seconds; must be positive |
| CACHE_DIAGNOSTICS | false; true adds an immediate second full scan for comparison |
| PERFORMANCE | true; keep enabled in production |
| CONSOLE_LEVEL / CONSOLE_OUTPUT | info / JSON |
| OTEL_EXPORTER_OTLP_ENDPOINT | Optional OTLP endpoint; empty disables tracing |
| OTEL_BSP_EXPORT_TIMEOUT / OTEL_BLRP_EXPORT_TIMEOUT | 1000 ms export budgets |
| PROMETHEUS_METRICS_EXPORT | stack-service-base metrics opt-in |

Storage must use Distribution's filesystem layout. Run registry/explorer with
compatible UID/GID and file permissions. The lock needs write access even with
READ_ONLY_MODE=true. For physically read-only data, mount a separate writable lock
directory shared by all relevant explorer instances. Private /tmp locks in separate
containers do not coordinate those containers.

Administrators must exclude pushes and other external writers during cleanup/GC.
The explorer flock serializes explorer operations, not Distribution or native GC.
Pulls can remain available during maintenance.

## Automatic cleanup

Enable only on writable registry storage, using the explorer's environment:

```sh
export READ_ONLY_MODE=false
export REGISTRY_AUTO_CLEANUP='{"time_utc":"00:00","keep_last":10,"keep_days":30}'
```

The root and CI/deployment Compose definitions forward this variable, defaulting
to empty. Restart/recreate the explorer to apply changed configuration. Invalid
JSON, unknown fields, an invalid time, nonpositive/noninteger retention values or
enabled cleanup in read-only mode cause startup failure.

- `time_utc` is required: daily HH:MM, 00:00 through 23:59, always UTC.
- `keep_last` includes the current version and retains the newest dated history.
- `keep_days` retains versions created on or after scheduled time minus that many
  24-hour days. Dates are image build times, not push times.
- Null or an omitted retention field disables that condition. At least one must
  be active. Both active conditions protect their union, not their intersection.
- Current versions, undated history, shared dependencies and linked referrers
  remain protected. Retention can therefore keep more than the configured count.

Count-only and date-only examples:

```json
{"time_utc":"01:30","keep_last":10,"keep_days":null}
{"time_utc":"00:00","keep_last":null,"keep_days":30}
```

The job applies retention to all tags, then physically collects all unprotected
blobs, including previously unused content. Unlike manual tag cleanup, it includes
GC. Intentionally retained untagged/digest-only images need a retained owner;
otherwise they are eligible for collection.

The scheduler starts during app boot even without incoming requests or automatic
cache refresh. Missed runs are skipped, not executed at startup or outside the
60-second launch window. A run can wait for the shared storage lock after launch.
Stopping the service waits for active cleanup to finish.

Keep the shared storage lock and its sibling `.auto-cleanup.lock` and
`.auto-cleanup.json` files persistent and accessible to all workers/replicas. The
JSON stores `last_attempt` and `last_success` UTC dates. Daily attempts are claimed
before deletion; failed/crashed jobs are not retried by another worker that day.
Corrupt state blocks cleanup and is reported in logs. Do not remove/reset these
files on a running deployment; investigate failures with the explorer stopped.
Use the same schedule/policy on every instance accessing the same registry.

Logs report the next UTC run, policy/cutoff, phase duration, completed removals and
failures using stack-service-base. Startup warns about concurrent pushes. No
automatic push blocking is performed: notifying users does not prevent race
conditions or corruption if they push during cleanup. Keep registry backups.

Distribution's descriptor cache can report stale metadata for removed unused
digests after filesystem GC, including a successful HEAD without blob data.
Inspect physical storage to confirm removal and validate retained image bytes,
not only HEAD responses. Restarting the registry clears its in-memory cache;
the explorer does not automatically restart or reconfigure Distribution.

## Build and run

Docker builds Ruby 3.4.11, installs the frozen lock with Bundler 4.0.22, runs the
non-Docker tests and excludes development/test gems from runtime. The runtime does
not require Node/yarn, a database, external cache service or Docker socket access.

[docker/docker-compose.yml](../../docker/docker-compose.yml) is the CI build
definition. For deployment, configure the storage mount, registry API URL,
permissions, shared lock and read-only mode. Deploy read-only first and verify
health/catalog before enabling mutation.

`debugging_registry_explorer/docker-compose.yaml` is the only local development
setup, pinning Registry 3.1.2 by digest. Both services use writable
`debugging_registry_explorer/registry_data/`; the original backup is never mounted.
Registry environment settings enable writes and API deletion;
explorer READ_ONLY_MODE=false enables retagging, deletion, retention and GC.
Prepare the data only once, when the destination does not yet exist:

```sh
cp -a --reflink=auto registry_example_backup debugging_registry_explorer/registry_data
```

Do not use hard links or merge a fresh backup into an existing development registry.
The copy may change during manual tests, while `registry_example_backup/` stays
untouched. Missing bind sources fail rather than silently creating an empty registry.
REGISTRY_UID/GID default to 1000; run containers and the IDE as compatible users.
They share the default `docker/registry/v2/.registry-explorer.lock` inside the copy,
so no separate lock volume is needed for this writable development setup.
Development builds default to host networking and forward
HTTP_PROXY/HTTPS_PROXY/ALL_PROXY variables. Set BUILD_NETWORK=default to use the
default build network instead.
Runtime services still use the isolated compose network and loopback port bindings.

```sh
docker compose -f debugging_registry_explorer/docker-compose.yaml up --build -d
```

Registry API: `http://127.0.0.1:5500`; Docker explorer:
`http://127.0.0.1:7003`. Both ports are loopback-only.

For IDE Docker development, run the shared `registry-explorer (local Docker)`
configuration from [.run/registry-explorer.run.xml](../../.run/registry-explorer.run.xml).
Its Build mode is Always (`--build`), without `--no-cache`. The Compose service
also uses `pull_policy: build` and `build.no_cache: false`, so running the Compose
file directly rebuilds rather than starting a stale explorer image. The Dockerfile
installs system tools and locked gems before copying sources; source-only changes
reuse those layers. Changed gem definitions invalidate the gem-install layer.
Builds still run the ordinary specs; CI and production builds are unchanged.
Do not prune Docker's build cache between normal debug runs.

For native Ruby debugging, start only the registry, then run the shared Rack
`config.ru` configuration from [.run/config.ru.run.xml](../../.run/config.ru.run.xml):

```sh
docker compose -f debugging_registry_explorer/docker-compose.yaml up -d registry
```

The IDE serves `http://127.0.0.1:7000`, reads the same writable copy on the host,
uses `http://127.0.0.1:5500` for the API, and shares the container explorer's lock.
Its environment explicitly selects the storage root, API and writable mode.
IDE telemetry is disabled unless explicitly configured. Restart the IDE server
after changing its run environment.

Manual write workflows are available in this local setup. Stop external pushes
before running cleanup/GC, as with any other deployment. Do not retarget this
writable configuration at the original backup or production storage.

For a command-line Rack server, install the Ruby version selected by
`.ruby-version` (3.4.11) and run `bundle install` from `src_registry_explorer`.
Start the registry with Compose, then run:

```sh
cd src_registry_explorer
REGISTRY_STORAGE_ROOT=../debugging_registry_explorer/registry_data \
REGISTRY_HOST=http://127.0.0.1:5500 \
IMAGES_REGISTRY_HOST=127.0.0.1:5500 READ_ONLY_MODE=false \
OTEL_EXPORTER_OTLP_ENDPOINT= \
bundle exec rackup -o 127.0.0.1 -p 7000 -s falcon
```

Optional local registry/config/archive examples live outside the service source in
`debugging_registry_explorer/`; see [Debugging Resources](../../debugging_registry_explorer/README.md)
for their contents and a read-only scan command. Samples are not spec fixtures or
runtime dependencies and are git-ignored.
The supplied `registry_example_backup/` stays in place and must remain untouched;
`temp/` is the DBG storage fallback, not the compose/IDE data source.
`debugging_registry_explorer/registry_data/` is the active local development copy
and is git-ignored. The archived small examples are not active runtime data.

## Repeatable validation

Run the ordinary specs from the service directory:

```sh
cd src_registry_explorer
bundle exec rake spec
```

Read-only refresh and disposable synthetic scaling benchmarks:

```sh
CONSOLE_LEVEL=error bundle exec ruby benchmarks/refresh.rb /path/to/docker/registry/v2 20
CONSOLE_LEVEL=error bundle exec ruby benchmarks/scaling.rb 50 500 1000
```

The refresh benchmark puts its lock in the system temporary directory rather than
the supplied data. Run it against inactive data; its separate lock does not
coordinate maintenance on a live registry. Both attestation views and all retained
historical versions are included. See [Performance](performance.md) for output
fields and measurement limits.

Docker integration needs a fresh writable copy with canonical root starting with
/tmp/registry-explorer-integration-. Copy the complete backup without hard links,
start a separate registry:3.1.2 on that copy, and match host/container UID/GID. Its
API URL must serve that same copy, not the active development registry or original
backup. The example below assumes this separate registry uses port 5501. The backup spec
assumes the supplied original 83-tag fixture and is destructive: run once per fresh
copy, before the API spec adds its generated repository.

```sh
INTEGRATION_REGISTRY_ROOT=/tmp/registry-explorer-integration-example/docker/registry/v2 \
INTEGRATION_REGISTRY_URL=http://127.0.0.1:5501 \
bundle exec rspec spec/integration/registry_backup_spec.rb spec/integration/registry_api_spec.rb
```

Default tests skip the Docker integration examples unless configured. Integration
coverage includes current/history overlap, shared manifests, multi-platform
children, linked OCI referrers and exact-digest retagging. Do not run native GC
concurrently. Use native GC `--dry-run` only as an inspection reference; its
history policy is not the explorer's retention policy.

## Failure and rollback

Incomplete/unsupported retained runnable graphs return 409 before maintenance.
Malformed input is 400, read-only mutation 403 and missing data 404. Failure logs
include the phase, error and completed removal counts. Filesystem/API mutations are
not transactional: a failure can follow earlier completed steps. Inspect the outcome and obtain a
fresh preview before retrying. Uncertain PUT/DELETE outcomes are never auto-retried.

Missing or invalid clearly identified attestation manifests, compatibility configs
and in-toto payloads do not block tag/history deletion, manual retention, GC or
scheduled cleanup. This policy is always active for maintenance; no extra environment
setting is required. Identification follows the Docker attestation index annotation
plus unknown/unknown platform, explicit Docker attestation artifact type, or legacy
all-in-toto manifests without another artifact type. Unknown platform alone, arbitrary
JSON, generic referrers and ordinary image layers are not exempt. Missing runnable
manifests/configs/layers and invalid filesystem links remain blockers.

The operation logs a warning with attestation_warnings and at most ten example
problems. Completion counts include the same unique-problem count; HTTP deletion
and cleanup responses append a warning to the existing success message. Scheduled
cleanup with only attestation warnings counts as successful. Current/retained image
bytes, shared history and all readable existing attestation dependencies remain
protected. A digest also required by a runnable image must pass strict validation.
Unreferenced metadata with no readable retained owner may be collected.

This tolerance does not repair indexes or restore missing provenance/SBOM data:
health views continue to show these problems. Retagging an incomplete index still
fails, because the registry must validate the original manifest's dependencies.
Restore metadata from a backup or republish the image to repair it; do not rewrite
blob JSON under its old digest. Keep external writers stopped for maintenance.

Every attempted mutation invalidates cache state. The next data request builds a
fresh generation. Repeated GC skips removed/protected candidates safely.

The explorer uses Distribution's filesystem format. Switching explorer images
does not restore deleted data; recovery of intentionally removed content requires
a registry backup. Maintain and verify normal registry backups.

Archive previews support tar/gzip. Zstd remains valid opaque graph content but
zstd preview is unsupported. Limits are 100,000 headers and 16 MiB per file.
Symlink/hardlink members are never followed.
