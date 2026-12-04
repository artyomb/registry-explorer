# Backend operations

See [known registry issues](registry-known-issues.md) for active upstream limitations
and deployment pitfalls, including external-GC descriptor cache consistency.

## Configuration

| Variable | Default / meaning |
| --- | --- |
| REGISTRY_STORAGE_ROOT | /var/lib/registry; parent containing docker/registry/v2 |
| REGISTRY_ROOT | Optional exact v2 filesystem root |
| REGISTRY_HOST | HTTP(S) API URL; bare host:port remains supported |
| IMAGES_REGISTRY_HOST | Registry hostname displayed in image references |
| READ_ONLY_MODE | true; enforced below every mutation entry point; DBG defaults to false |
| REGISTRY_AUTO_CLEANUP | Empty/absent disables; JSON daily UTC schedule and retention policy |
| REGISTRY_ACCESS_ENABLED | true; false explicitly disables collection; only true/false are accepted |
| REGISTRY_ACCESS_TOKEN | Absent/empty accepts unauthenticated notifications; nonempty requires a shared 32-512 visible ASCII character secret |
| REGISTRY_ACCESS_DB_PATH | Optional local SQLite path; defaults to STORAGE_LOCK_PATH + .access.sqlite3 |
| REGISTRY_ACCESS_UNAVAILABLE_REASON | Optional public explanation when access collection is disabled |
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

## Access history

Distribution's API and filesystem do not expose historical pull times or client
addresses. Optional notifications provide observations from the time
collection starts, not a reconstruction of past activity. Access information never
changes retention, graph protection or garbage-collection eligibility.

Collection is enabled by default, including when `REGISTRY_ACCESS_TOKEN` is absent
or empty. Set `REGISTRY_ACCESS_ENABLED=false` to turn it off explicitly. Until a
compatible pull notification arrives, enabled collection is shown as unverified,
not as evidence of no activity. Registry notification destinations must still be
configured; enabling the collector does not configure the registry automatically.

Set `REGISTRY_ACCESS_TOKEN` on the explorer to a long random shared secret (for
example, `openssl rand -hex 32`). Configure the registry notification endpoint with
the same value in its Authorization header. An example registry configuration:

```yaml
notifications:
  endpoints:
    - name: registry-explorer
      url: https://explorer.internal/registry-events
      headers:
        Authorization: ["Bearer REPLACE_WITH_THE_SAME_SECRET"]
      timeout: 1s
      threshold: 5
      backoff: 1s
```

Use the callback address reachable from the registry, not the browser's localhost.
Keep the callback private, use TLS across untrusted networks and allow it through
ingress authentication with the shared bearer credential. Do not log the secret.
Use a distinct token and index per registry, not one database for unrelated registries.
For a private, trusted notification network, leave `REGISTRY_ACCESS_TOKEN` absent
or empty to accept notifications without authentication. Omit the registry
endpoint's `headers` section in that mode. Nonempty invalid/weak tokens and invalid
`REGISTRY_ACCESS_ENABLED` values fail startup rather than silently changing the
authentication or collection mode. Restart/recreate the explorer after changing
these settings.

Unauthenticated collection logs a startup warning. Restrict `/registry-events`
to trusted registry senders using network/ingress controls: any reachable caller
can otherwise submit forged access timestamps and IPs. Do not expose this mode
on a public endpoint. Without callback authentication, omit only the notification
Authorization header; existing registry/client authentication is unrelated.

The callback also works in explorer read-only mode: only its separate metadata
index is written, never registry data. When a token is configured, missing/invalid
credentials are rejected before reading the body. Both modes enforce the same JSON
validation, at most 1 MiB and 1,000 events per request, and retryable storage errors.

Native access notifications work with Registry 2.8.3 and 3.1.2; support is not
inferred from a version string or a successful registry API request. Older or
restricted registries need no application changes and can leave collection off.
Well-formed unsupported events are acknowledged but do not verify access support.
The UI distinguishes:

- **Unavailable**: collection is disabled, explicitly unavailable, or its index
  cannot be read. An optional `REGISTRY_ACCESS_UNAVAILABLE_REASON` describes a
  known operator restriction when collection is disabled.
- **Not verified**: collection is configured but no compatible access event has
  arrived. Push-only notifications do not verify access collection. This may mean
  an idle registry, incompatible configuration, access restrictions or failed delivery.
- **No observed access**: at least one compatible access event has verified
  collection, but none applies to this object. This is not a claim of never used.
- A UTC timestamp and IP: latest direct observation in the displayed scope.
  A valid timestamp remains visible as **IP unavailable** if the address is absent
  or malformed. GET, HEAD and UNKNOWN (legacy payloads) identify the request method.

The expandable source indicator and `GET /registry-access-status` expose the first
verification and last notification receipt times, not a live capability probe.
Delivery cannot be proven continuous: an idle registry and a disconnected sender
cannot be distinguished reliably. Inspect sender errors when in doubt. Existing
observations persist through explorer restarts and are not cleared by registry scans.

Repository folders aggregate descendants; repository detail pages use the exact
repository. Tags show the newest explicit tag observation across its history or
access to its current digest in that repository. The tooltip names the actual
observed tag/digest; access via an alias is not presented as an exact tag request.
Image revisions and their digest trees are scoped to that repository. Standalone
digest/archive pages and the blob inventory show the latest observation across
repositories. Access to a shared layer is never inferred as a pull of every image
that uses it. Collection keeps only the latest record per repository/digest/tag,
not an unbounded event audit log; deleted references can retain historical records.

Notifications are best effort and asynchronous, may arrive out of order and can be
lost across sender restarts. Registry-side event filters can make observations
incomplete; keep manifest/blob access events enabled. Timestamps without a timezone
or over five minutes ahead of the explorer's clock are ignored; synchronize both
hosts' clocks. Manifest access (including HEAD) is not proof of a
completed image download or running container; conditional 304/cache hits may not
emit a notification. Client addresses come only from the registry event, never
the callback connection. NAT, proxies and Swarm may hide the original address.
Sanitize forwarded headers at a trusted registry ingress; an untrusted
X-Forwarded-For value can falsify the recorded address. IP data should have the same
restricted access and backup policy as other operational metadata.

The default SQLite file sits beside the shared explorer lock. Alternatively set
`REGISTRY_ACCESS_DB_PATH` to an absolute path on a private persistent writable LOCAL
metadata volume (especially with physically read-only registry mounts). Include
the directory in UID/GID permissions and backup planning; do not copy a live SQLite
file without its WAL or SQLite's backup procedure. All same-host explorer workers
must share the same index; WAL must not be used on NFS or across hosts. Multi-host
deployments need one collector/index host or a future shared-database integration.
Storage errors preserve browsing and produce an unavailable state plus a structured
warning. Callback storage failures return 503 so the registry can retry. Do not
delete the database to fix a delivery problem: that discards observed history.

For local Docker debugging, Compose forwards `REGISTRY_ACCESS_TOKEN` and
`REGISTRY_ACCESS_ENABLED` to the explorer. Collection defaults to enabled without
authentication if no token is supplied; set `REGISTRY_ACCESS_ENABLED=false` to opt
out. `REGISTRY_NOTIFICATIONS_ENDPOINTS` on Distribution defaults to an empty array.
Set it to a JSON endpoint array with callback
`http://registry_explorer:7000/registry-events` and the matching bearer header when
using a nonempty token. For tokenless testing, omit the token and endpoint headers.
Recreate both services. This JSON is a Distribution environment override;
registry YAML does not automatically interpolate shell variables. For native IDE
debugging, set the token in the IDE environment and choose a callback host/port
reachable from the registry container. Development-mode Sinatra also checks the
callback Host header; do not disable that protection globally for testing.

Disposable notification compatibility tests create their own registry data and
callback server, and remove their containers afterward:

```sh
REGISTRY_ACCESS_INTEGRATION=true bundle exec rspec spec/integration/access_notifications_spec.rb
```

They cover Registry 3.1.2 and 2.8.3 with authenticated, empty-token and absent-token
delivery, Registry 3.0.0 with tokenless delivery, 2.8.3 with notifications disabled,
and 3.1.2 with collection explicitly disabled.
Real manifest GET/HEAD and blob GET observations are checked. No supplied backup
is modified.

### Swarm collection diagnostics

If the UI reports "Notification collection is not configured", check the explorer's
actual task environment for `REGISTRY_ACCESS_ENABLED=false`. An absent or empty
`REGISTRY_ACCESS_TOKEN` does not disable collection. A healthy `/healthcheck` does
not verify notification setup. Enable a deliberately disabled collector with:

```text
REGISTRY_ACCESS_ENABLED=true
```

Keep nondefault settings in the deployment source, not only in a local shell. A
manager can enable collection on the inspected service without changing its
storage or retention policy:

```sh
docker service update --env-add 'REGISTRY_ACCESS_ENABLED=true' builder_registry_registry_explorer
```

This replaces the explorer task; expect a brief interruption. An ad hoc service
update is not persistent across a redeployment that restores a disabled value.
On builds with this default, no token environment entry is needed. If a running
image predates default-enabled collection, deploy the current build first.

The registry must also send notifications to the collector. Keep all existing
endpoint settings, including `alistener`, and append this item under
`notifications.endpoints` in the registry's mounted configuration:

```yaml
- name: registry-explorer
  disabled: false
  url: http://registry_explorer:7000/registry-events
  timeout: 1s
  threshold: 5
  backoff: 1s
```

Use the internal service alias on the shared overlay network. The public explorer
URL may be protected by interactive OAuth and is not the callback address. A
separate listener at `/on_registry_events` does not forward observations into the
explorer automatically. Do not replace its endpoint or remove existing filters
without checking their purpose; the explorer endpoint needs pull events enabled.
Apply/redeploy the registry configuration in a controlled no-push window. Swarm
service inspection shows the config name/ID, not its contents; inspect the actual
registry task's `/etc/distribution/config.yml`, not an nginx registry-UI container.

On the node running the explorer task, read its status without going through OAuth:

```sh
EXPLORER_ID=$(docker ps -q --filter label=com.docker.swarm.service.name=builder_registry_registry_explorer)
docker exec "$EXPLORER_ID" curl -fsS http://127.0.0.1:7000/registry-access-status
```

Expected progression: `unavailable/not_configured` when explicitly disabled,
`unverified/delivery_not_verified` when enabled (the default), then `available`
after a compatible pull notification. If it stays unverified, check the registry's
delivery errors, callback DNS/connectivity and endpoint filters. An empty-envelope
POST can check readiness without manufacturing access observations:

```sh
docker exec "$EXPLORER_ID" curl --fail-with-body -sS -H 'Content-Type: application/json' \
  --data '{"events":[]}' http://127.0.0.1:7000/registry-events
```

Tokenless mode returns 202 with `accepted: 0`; disabled mode returns 503; configured
Bearer mode needs its credential and returns 401 without it. Do not disable auth
to work around an incorrect token. This checks collector readiness, not delivery
from the registry. Pull a known image again after setup; earlier
uncollected pulls cannot be reconstructed. The existing `/var/docker-registry` to
`/var/lib/registry` mount already persists the default access database, so no extra
volume is needed for the inspected writable single-node setup. Keep tokenless
callbacks private; neither this setup nor access observations change deletion.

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
digests after filesystem GC, including a successful HEAD without blob data and
acceptance of a later manifest referencing the missing cached layer. This was
reproduced in filesystem mode on both Registry 3.0.0 and 3.1.2, without concurrent
pushes. Inspect physical storage to confirm removal and validate retained image
bytes, not only HEAD responses. Evaluate disabling Distribution's native
`storage.cache.blobdescriptor` (empty string), or a controlled registry restart
after GC. Restart clears metadata, not missing bytes. Neither option changes
retention; disabling descriptor caching has extra filesystem-I/O cost and a
single-replica restart interrupts availability. The explorer does not automatically
restart or reconfigure Distribution. See [the reproduction and runbook](descriptor-cache-gc.md).

## Build and run

Docker builds Ruby 3.4.11, installs the frozen lock with Bundler 4.0.22, runs the
non-Docker tests and excludes development/test gems from runtime. The runtime does
not require Node/yarn, an external database/cache service or Docker socket access.
The optional access index uses embedded SQLite; no database server is needed.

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
