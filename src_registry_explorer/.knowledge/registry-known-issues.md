# Known registry issues

Findings checked on 2026-12-03 against Distribution 3.1.2 unless noted otherwise.
These are operational limitations, not evidence that production data is damaged.
Deployment-specific cautions reflect the last supplied service inspection; verify
the live configuration before applying changes. No runtime, retention or deletion
policy changes are implied by this document.

## Descriptor cache and external filesystem GC

With `storage.cache.blobdescriptor: inmemory`, the registry can retain descriptors
after explorer GC removes the corresponding unused files. This is reproduced in
filesystem mode on both 3.0.0 and 3.1.2, without concurrent pushes. HEAD may return
200 for absent data, GET may truncate, and a later push can skip a missing layer
and publish an unpullable image. There is no expiry interval guaranteeing repair.

Evaluate disabling only Distribution's descriptor cache, or a controlled registry
restart after GC before pushes resume. Neither restores missing bytes or changes
retained-history/shared-digest protection. See the [full runbook](descriptor-cache-gc.md)
for verified results, tradeoffs and the standalone reproduction tool.

## Filesystem tag-list performance and pagination

Large filesystem repositories can have slow `GET /v2/<repo>/tags/list` responses
because 3.1.2 walks tag entries. Upstream [issue 5038](https://github.com/distribution/distribution/issues/5038)
is closed by [PR 5045](https://github.com/distribution/distribution/pull/5045), but
the fix is not part of released 3.1.2. Check the actual release contents rather
than assuming a closed issue means the deployed image contains the fix.

Explorer's main catalog reads filesystem metadata and does not call this endpoint;
other inventory/synchronization clients and shared-disk contention can still be
affected. Benchmark large individual repositories under realistic I/O. Pagination
does not necessarily eliminate the filesystem overhead.

For paginated tag requests, `tags.maxtags` defaults to 1,000 and clamps an explicit
larger `n`. Clients must follow the `Link` continuation header or risk incomplete
inventories. Omitting `n` still returns all tags; there is no blanket 1,000-tag cap.
See the [tag handler](https://github.com/distribution/distribution/blob/v3.1.2/registry/handlers/tags.go).

## Notification credentials in registry logs

Distribution logs endpoint headers at INFO; DEBUG includes those records too.
An authenticated callback's Authorization header can therefore expose its shared
token in registry logs. Configure native registry logging at WARN or reliably
redact that record when using callback credentials. Explorer's own log settings
do not configure the Go registry. See the
[endpoint logging code](https://github.com/distribution/distribution/blob/v3.1.2/registry/handlers/app.go#L500-L520).

An absent or empty explorer `REGISTRY_ACCESS_TOKEN` accepts unauthenticated
collection by default and needs no Authorization header, but requires trusted-network/ingress
restrictions against forged observations. See [access history setup](backend-operations.md#access-history).

## External listener digest forwarding

The separately deployed `artyomb/registry_listener` version 0.1.128, revision
`25abe4369d15708cb0eed3cae45e36a06996f793`, reads `event[:digest]` when forwarding
updates. Native notifications put the digest in `event[:target][:digest]`, so the
forwarded value can be nil. This is outside the explorer's event collector and
must be checked/fixed in the listener before relying on forwarded digest values.
See its [event handler](https://github.com/artyomb/registry_listener/blob/25abe4369d15708cb0eed3cae45e36a06996f793/listener/src/registry_events.rb).

Notifications are asynchronous/best effort, not a durable event log. The last
reported external-listener timeout was 1s with 10s backoff; slow acknowledgments
can delay its deployment notifications. Each endpoint has its own delivery state;
check explorer delivery independently. Sender restarts can lose queued events.
Keep the existing listener when adding an explorer endpoint:
`REGISTRY_NOTIFICATIONS_ENDPOINTS` replaces the whole endpoint array, rather than
appending to it.

## Deployment and storage cautions

These are configuration risks to verify, not confirmed failures:

- One replica with stop-first restarts interrupts availability. A 5-second Swarm
  update monitor does not validate real push/pull correctness.
- Host bind `/var/docker-registry` must stay on the data-bearing node. A constraint
  of `node.role == manager` alone does not ensure this for registry or explorer.
  See [Swarm bind mounts](https://docs.docker.com/engine/swarm/services/#bind-mounts).
- An absent `http.secret` generates a new upload-state signing secret at startup;
  existing partial-upload URLs may not resume after restart. Persist a separate
  strong value and finish active uploads before changing it.
- Without `http.draintimeout`, Docker's stop grace alone does not enable explicit
  registry draining. If configured, Docker's grace must exceed the drain timeout.
  See the [shutdown code](https://github.com/distribution/distribution/blob/v3.1.2/registry/registry.go#L325-L355).
- Traefik authentication/TLS does not protect direct backend access on attached
  networks. Keep registry port 5000, debug port 5001 and tokenless explorer callbacks
  restricted to trusted networks.
- Filesystem metadata replacement requires parent-directory write/rename permission
  and directory-sync support. Allow disk/inode headroom and measure fsync costs on
  network/FUSE storage; a Linux bind path does not identify its underlying filesystem.
  See the [filesystem driver](https://github.com/distribution/distribution/blob/v3.1.2/registry/storage/driver/filesystem/driver.go).
- Configure native registry tracing explicitly with `OTEL_TRACES_EXPORTER=otlp`
  when wanted. `STACK_SERVICE_NAME` is not its OTEL service name; use
  `OTEL_SERVICE_NAME` for grouping. Collector availability must not gate registry
  liveness. See [tracing initialization](https://github.com/distribution/distribution/blob/v3.1.2/tracing/tracing.go).

Use the explorer's existing retained-root/history policy for cleanup. Native
`garbage-collect --delete-untagged` is not a substitute for that policy. Keep
consistent backups and validate actual retained GET bytes/digests, not only HEAD.
