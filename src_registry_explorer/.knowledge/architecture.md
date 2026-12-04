# Backend architecture

See [backend-operations.md](backend-operations.md) for deployment and maintenance,
and [performance.md](performance.md) for measurements and diagnostics.

## Boundaries

- FilesystemRegistry owns discovery, validated paths/digests, live current links,
  revision existence, blob stats and inter-process flock. It prunes only _uploads,
  _manifests and _layers; nested repositories remain discoverable.
- BlobStore caches immutable parsed JSON by SHA-256 and file fingerprint (device,
  inode, size, mtime, ctime). Missing/replaced data invalidates reuse. JSON reads
  use the measured size plus one byte, capped at 32 MiB; content hashes are verified.
  Binary layers are not parsed as JSON.
- ManifestGraph follows typed OCI/Docker descriptors, not arbitrary nested digest
  keys. Immutable source records are shared across distinct attestation views.
  Raw provenance JSON is preserved; subject/referrer relationships are explicit.
  Traversal is bounded to 256 levels with cycle detection. Parent-specific layer
  command/date lives on a presentation copy, not a shared node.
- Snapshot contains frozen catalog data, both views, full historical build metadata,
  subtree sizes and a reverse index of referring images. Root sizes use actual
  digest sets, never a repository-path-only cache.
- SnapshotManager runs a lazy, fork-aware background worker. Requests coalesce before
  a scan begins; a fresh request arriving later gets another scan. Publication occurs
  under the read lock before a writer can invalidate it. Failed refreshes retain the
  last valid snapshot, while fresh callers receive the error.
- RequestContext isolates session/view choices by fiber and pins one generation per
  request. Template view overrides change a copy, not the saved cookie or another
  request. Template helpers delegate storage and maintenance work to the backend.
- MaintenanceService validates a complete batch under an exclusive storage lock.
  Registry-wide retained reachability is computed before mutation. Browser GC lists
  are only requested subsets and are rechecked against fresh disk state. Protected
  blob presence is checked after successful sweeps. Failures invalidate cache state
  and report completed physical removals/API deletions, not fabricated success.
- AutoCleanup validates optional JSON configuration and starts a daily UTC worker
  at application boot, independently of HTTP traffic and cache auto-refresh. It
  restarts on runtime access after a fork. Shared election/state files alongside
  the storage lock prevent duplicate daily attempts across workers and replicas.
- RegistryClient uses persistent Faraday connections and bounded timeouts, with
  safe-method retries only. Retagging uses original bytes. Hard digest deletion is
  rejected when another retained tag/parent needs that digest.
- ArchiveReader streams Minitar headers/member reads, with bounded listings,
  16 MiB previews and a 16-entry fingerprinted listing cache. It does not extract
  whole layers or follow archive links. Duplicate members use the final entry.
- AccessHistory receives optional Distribution notifications into a
  separate local SQLite index. Immutable per-request views aggregate last direct
  observations; registry scanning, snapshot invalidation and maintenance never
  depend on this optional source.

## Freshness and safety

Normal browsing freshly reads catalog/current links and checks historical revision
link/folder existence, while using cached blob stats. Registry health, revision,
blob-data and GC requests perform full fresh scans that additionally inventory blob
files and validate revision-link contents. The built-in `/healthcheck` does not
scan registry data. Changed signatures rebuild derived views using reusable
JSON. Unchanged signatures share graph/views without reparsing. Required fresh GETs
are not replaced with background-only or TTL-only results.

Historical build metadata is collected for every linked version. Presentation
ordering is current first, then dated history newest first, then problem entries.
The two attestation views have separate filtering and sizes but share immutable
source records. Refresh diagnostics can request a second full scan explicitly.

## Main-page search

`public/js/registry_search.js` indexes the rendered `#registryTree` rows once,
including lowercase repository/tag keys, parent indexes, subtree end offsets and
DOM references. Each search reads the two scope checkboxes once and computes
visibility in linear passes: matches expose descendants, then a reverse pass
exposes ancestors. Empty tree searches restore root-only visibility; table mode
shows matching tag rows without repository headings. Names are matched as literal,
case-insensitive substrings, preserving original names in requests and links.

Input events share one pending animation-frame callback; only the latest controls
are read when it runs. Rendering updates changed visibility/arrows/stripe classes
once, with no layout reads or per-match DOM queries. Normal clicks open one child
level or collapse a subtree; Ctrl-click opens the entire subtree. View labels use
one table-mode class rather than toggling every cell separately. The index lives
only for that page; successful maintenance retains the existing reload prompt.

Filtered deletion uses the same matcher on tag records, independently of DOM
visibility, manual collapse or a pending repaint. Repository context rows do not
implicitly select additional tags. The query, checkbox options and concrete tag
selection are captured before confirmation, and blank searches remain blocked.
Whole-registry retention still targets all tags, not only the search results.
Search performs no registry writes or extra HTTP refreshes.

All seven main-page headers are native sort buttons, with a direction indicator and
`aria-sort` on the active column. Initial ordering is the existing name order;
clicking the same header reverses direction, and switching columns starts ascending.
The chosen ordering survives view changes but resets on page reload. Counts/bytes
and original creation timestamps are supplied as raw row attributes and parsed
once; human-readable size/date strings are not used as sort keys. Versions use
number-aware text ordering. Missing values stay last in both directions; equal
values retain their original name order. A tag without a version never inherits
the preceding tag's version label.

Tree ordering sorts sibling branches and tags within each parent, retaining the
existing tag-before-subrepository grouping and contiguous subtrees. Cached parent
indexes/subtree ends are rebuilt after ordering. List ordering sorts all tag rows
globally using a separate display sequence; the canonical tree hierarchy remains
intact. Restoring tree view restores that sequence before filtering. Header clicks
preserve current row visibility/expansion and the filter; striping follows display
order. Existing DOM nodes are moved only where needed, without rebuilding rows,
changing their links or selecting additional tags for deletion.

## Access observations

`POST /registry-events` is a session-free, bounded callback. Collection defaults
to enabled; `REGISTRY_ACCESS_ENABLED=false` explicitly opts out without filesystem
work. An absent or empty `REGISTRY_ACCESS_TOKEN` accepts unauthenticated delivery
with a startup warning; a nonempty value requires a valid bearer credential.
Tokenless deployments must restrict the callback to trusted senders. Invalid
enabled flags and malformed nonempty secrets fail startup, never silently changing
authentication. Both enabled modes share UI states and read-only behaviour, and
never change maintenance policy. Until a compatible access notification arrives,
the enabled collector reports unverified delivery, not unavailable or no activity.
It accepts native v1/v2 envelopes and older compatible event shapes; malformed
envelopes fail before writes, unsupported events are ignored, and storage failures
return retryable 503 responses. Only valid pull observations with a repository,
SHA-256, explicitly zoned timestamp and identifiable manifest/blob target are
stored. GET/HEAD are retained; an omitted legacy method is marked UNKNOWN.
Missing or invalid IPs do not discard timestamps. Client addresses are parsed as
literal IPs, never DNS-resolved or taken from the callback connection.

One SQLite upsert per repository/digest/tag keeps timestamp and IP together only
when newer than the existing row. Duplicates/reordering are harmless. Event storage
is independent of the registry storage lock and does not invalidate snapshots.
Each operation owns and closes its connection, avoiding inherited live connections
after a fork. A local monitor and SQLite transactions coordinate same-host workers.
WAL requires local disk; multi-host/NFS sharing is not supported.

RequestContext pins one frozen access view. File fingerprints detect another
worker's committed changes; unchanged views use only two file checks, with no
per-row SQL or registry requests. A changed index is read in one transaction and
aggregated into repository-prefix, exact-repository, tag and digest lookup maps.
Folder rows aggregate descendants; tag rows combine explicit tag history and the
current digest. Scoped image trees do not cross repository boundaries; standalone
blob pages aggregate a digest globally. Shared-layer access is not inferred as
access to every owning image. Actual observed references are shown in tooltips.

Disabled/unreadable collection is unavailable. Enabled collection remains unverified
until a compatible pull event arrives; push-only or unsupported delivery is not
proof of access capability. Only then can a missing observation mean "No observed
access". First verification/last receipt timestamps are exposed, but not a promise
of continuous delivery or successful image downloads. Read-only mode still allows
writing this separate index. There is no polling, version gate or cleanup-policy
change. See backend-operations.md for sender setup and trust/privacy limitations.

## Size calculations

Blob sizes come from filesystem stats, not compressed-layer extraction or registry
API downloads. Each image or repository scope collects its reachable SHA-256
digests, then sums each existing blob's size once. Shared layers count once within
that scope. Root and subtree totals use unions of digest sets, so summing individual
tag sizes is not the same as measuring their combined storage footprint.

History and attestation options determine the displayed digest set. Full scans
refresh blob stats; normal browsing reuses that inventory until a full refresh.
Parsed JSON and derived views are reused only while their validation signatures
match the observed registry state.

## Maintenance rules

Administrators must ensure no registry push, upload, other filesystem writer or
native GC is in progress during explorer maintenance. The explorer lock cannot
enforce this operating requirement against Distribution.
All explorer instances must share the same underlying lock file.

Protection includes all current roots, retained linked history and linked OCI
referrers, including child manifests/configs/layers shared across repositories.
Detaching A's old index must not remove B's current revision or reachable bytes.
Display attestation preferences never weaken protection. Missing history/revision
links do not remove a current root from protection. Incomplete or unsupported
runnable graphs block maintenance rather than risk deleting unknown dependencies.

Healthy retained roots reuse cached immutable reachability. Incomplete roots use
contextual validation: clearly identified broken attestations are warning-only
during tag/history deletion, retention and physical GC. Identification uses Docker's
attestation index annotation together with unknown/unknown platform, the explicit Docker attestation
artifact type, or legacy manifests whose nonempty layers are all in-toto JSON and
which have no other artifact type. Unknown platform alone is insufficient.
Attestation configs and in-toto payloads may be missing/invalid; ordinary layers and
subject dependencies remain mandatory. Validation is contextual: a digest optional
for an attestation is still mandatory when used by a runnable image. All existing
reachable blobs stay protected, including readable dependencies of malformed
attestations. Only existing protected blobs are checked after mutation. Health
views still report attestation problems, and retagging remains strict. Maintenance
results include an attestation_warnings count when nonzero; structured warning logs
include up to ten problem digests, and existing HTTP success messages append a
warning. No manifest bytes or digests are rewritten to hide corruption.

Retention always keeps the current entry. A requested count includes that current
entry, with any remaining slots filled by newest dated history. Entries within the
date window are also kept, and undated history is retained conservatively. GC query
`with_history=false` preserves linked history; `with_history=true` permits its
removal while still protecting all current images and linked referrers. Display
session settings do not determine GC policy. An empty candidate list is a no-op,
not permission to delete all eligible blobs.

Retagging accepts a digest belonging to the source tag's current or linked history
and sends the original manifest bytes and content type through the registry API.
Hard digest deletion is repository-wide, so retained owners and parent manifests
are checked before the API call. Maintenance removes eligible metadata first,
then unreachable blobs, and verifies protected blob presence after the sweep.

## Scheduled cleanup

`REGISTRY_AUTO_CLEANUP` is absent/empty by default. When enabled it requires
`READ_ONLY_MODE=false`, an explicit `time_utc` in HH:MM format, and at least one
positive integer `keep_last` or `keep_days`. Null or omitted retention fields
disable that condition. The policies are combined as a union; creation timestamps
come from image configs, not registry push times.

The worker calculates the cutoff from the scheduled UTC instant minus `keep_days`
times 86,400 seconds. It does not catch up at startup, and skips a launch missed by
60 seconds or more. Clock changes are checked at least once per minute. Shutdown
wakes an idle worker immediately and waits for active maintenance to finish.

Each due run claims its UTC date durably before mutation. A nonblocking election
lock prevents overlapping scheduled workers; an atomically replaced JSON state
stores the last attempt and success dates. Failed/crashed attempts are not retried
automatically that day. Invalid state fails closed. All instances must share these
files and use the same schedule/policy.

`MaintenanceService.clean_registry` reuses retention selection, retained-graph
protection, metadata detachment and GC sweeping. A single fresh snapshot and
exclusive storage lock cover the complete operation. Protected reachability is
calculated from the planned remaining roots before mutation; the same validated
inventory is used for the sweep without a second scan. It collects both newly
orphaned and previously unreferenced blobs, never discarding retained history.
Maintenance invalidates snapshots even on failure. It is resumable, not transactional.

Startup logs warn that overlapping external pushes can corrupt data. The scheduler
does not implement a push barrier or modify UI behavior; operating warnings do not
eliminate that risk. Untagged images without a retained owner or protected referrer
relationship are eligible for GC.

## Runtime

stack-service-base 0.0.109 owns logging, OTEL, Rack integration and the cheap built-in
healthcheck. PERFORMANCE defaults true, disabling method TracePoint/debugger work.
Only coarse registry phases have custom spans; aggregate counters have no tag/digest
metric labels. Request trace context is propagated to refresh tickets. Export is
optional and OTLP-only, with default 1000 ms trace/log export budgets. Business logic
uses otl_span, never a gated otl_current_span block.

The production image uses Ruby 3.4.11 and Bundler 4.0.22. Gemfile requires Ruby >=3.3,
and Gemfile.lock pins dependencies. Registry storage uses Distribution's filesystem
layout. Parsed records and snapshots live in process memory; no external database
or cache service is required. Optional access observations persist in a separate
SQLite file. Memory usage grows with registry metadata, history and observed references.

Local development uses debugging_registry_explorer/docker-compose.yaml and a writable
copy at debugging_registry_explorer/registry_data. The shared Docker IDE run rebuilds
with caching on each launch; system-tool and gem layers precede source copying.
The native config.ru IDE run uses the same copy and API without building Docker.
Both explorers share the default lock inside its v2 directory. This local
configuration explicitly enables mutations on the copy, never on the original
backup. Other deployments default to read-only mode unless explicitly configured.
