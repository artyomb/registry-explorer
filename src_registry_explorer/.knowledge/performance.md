# Registry performance

## Scan costs

Normal browsing reads repository metadata, current links and historical
revision-link/folder existence. It reuses the blob inventory. Full refreshes also
inventory blob files and validate revision-link contents. Unchanged scans reuse
the manifest graph and both presentation views without reparsing JSON.

When signatures change, views are rebuilt from reusable immutable JSON records.
Initial loading includes JSON content-hash validation and graph construction.
Maintenance additionally validates registry-wide retained reachability and performs
physical link/blob removals. Its duration depends on the number of files removed
and the storage filesystem.

## Measurements

The [recorded samples](benchmark-2026-10-07.json) use local Linux storage and
Ruby 3.3.1 with warmed filesystem pages. The fixture contains 27 repositories,
83 tags, 510 history index directories and 4,463 stored blobs, approximately 34 GiB.
Both attestation views and full historical metadata are included.

| Operation | Samples | Time |
| --- | ---: | ---: |
| Initial snapshot | 1 | 1,153.2 ms |
| Unchanged full refresh, median | 20 | 272.89 ms |
| Unchanged full refresh, p95 | 20 | 353 ms |
| Normal browse, median | 20 | 43.98 ms |
| Normal browse, p95 | 20 | 48.26 ms |

The process RSS after these scans is 139,428 kB. An unchanged full refresh allocates
approximately 231,000 objects; browsing allocates approximately 38,000. The warm
samples parse no JSON and reuse the snapshot's graph and views. These measurements
exclude HTTP rendering and are not production or network-storage latency guarantees.
Metadata/history volume affects memory usage; physical removal still incurs I/O.

## Repeatable benchmarks

From the service directory:

```sh
CONSOLE_LEVEL=error bundle exec ruby benchmarks/refresh.rb /path/to/docker/registry/v2 20
CONSOLE_LEVEL=error bundle exec ruby benchmarks/scaling.rb 50 500 1000
```

The refresh benchmark reads the supplied root without modifying it and puts its
own lock in the system temporary directory. It records an initial snapshot,
full-refresh and browse samples, phase timings, allocations, digest counts and RSS
where available. Run against inactive data: this separate benchmark lock does not
coordinate maintenance on an active registry. The scaling benchmark creates
disposable synthetic fixtures with three versions per tag and a shared layer.

## Observability

Logging and OTEL cover coarse phases: metadata discovery, blob inventory, graph
loading, view building and total refresh. Aggregate counts report repositories,
tags, blobs, parsed/reused JSON and snapshot reuse. Maintenance reports completed
removals and errors. There are no per-blob spans or tag/digest metric labels.

Keep `PERFORMANCE=true` to avoid method-level TracePoint overhead.
`CACHE_DIAGNOSTICS=true` deliberately adds a second full scan; leave it disabled
for routine operation. See [backend-operations.md](backend-operations.md) for
telemetry configuration and safe real-registry validation.

## Browser search

Main-page search caches row metadata and hierarchy, then computes visibility and
applies changed classes in linear passes. Striping is updated once per render,
not once per match. Rapid input events share one animation-frame callback.
Rendering thousands of visible table rows still incurs browser layout/paint costs;
this optimization does not virtualize rows or change server freshness policies.

The opt-in browser fixture renders 2,040 tags, 6,168 image-history entries and
3,080 tree rows across 1,020 repositories. Small shared synthetic blobs keep data
generation cheap; the benchmark measures browser filtering, not storage I/O.
On a local warm-page run, the `release` search decreased from about 2,934 ms to
150 ms, including the next rendered frame. Measurements vary by browser, query,
visible row count and hardware; these are not production latency guarantees.

Start the read-only fixture from the service directory:

```sh
bundle exec rackup spec/browser/fixture.ru -o 127.0.0.1 -p 18796 -s falcon
```

With Node.js, Playwright and Google Chrome available, run in another terminal:

```sh
npm install --prefix /tmp/registry-explorer-browser playwright
NODE_PATH=/tmp/registry-explorer-browser/node_modules node spec/browser/main_search.cjs
```

`CHROME_BIN` overrides `/usr/bin/google-chrome`; `SEARCH_TEST_URL` overrides the
fixture URL; `SEARCH_SCREENSHOTS` overrides `/tmp/registry-explorer-search`.
`--benchmark-only` skips behavioral assertions and prints filter-to-render timings.
The suite covers both views, all scope combinations, ancestor/subtree expansion,
last-row expansion, stripes, case sensitivity, coalesced input, bounded DOM writes
and filtered deletion/confirmation. It also checks all seven sort columns in both
directions and views, numeric/number-aware/date ordering, missing values, keyboard
activation, preserved expansion and filtering after reorder. Sorting costs
O(n log n) only on header/view changes; ordinary search retains its linear passes.
The fixture includes varied versions, byte sizes, dates with timezone offsets and
missing metadata. Deletion HTTP calls are intercepted; no real
registry data is used. Desktop/mobile screenshots are saved outside the project.
The fixture's temporary registry is removed when its server exits. Node/Playwright
are optional development tools, not application or production-image dependencies.

For access-history UI checks, also start a fresh read-only fixture on port 18797
with `REGISTRY_ACCESS_TOKEN=browser-access-token-01234567890123456789`, then run
`NODE_PATH=/tmp/registry-explorer-browser/node_modules node spec/browser/access_history.cjs`.
The original fixture on 18796 keeps collection disabled. The second fixture must
be fresh because the suite verifies unverified-to-verified transitions and posts
synthetic observations to its callback. It checks all availability states,
repository boundaries, actual last-access sorting, partial IP data and desktop/mobile
screenshots. `ACCESS_TEST_URL` and `ACCESS_SCREENSHOTS` override its URL/output;
`REGISTRY_ACCESS_TOKEN` on the test process must match the enabled fixture.

## Optional access collection

Access notifications never trigger registry scans, graph rebuilding or snapshot
invalidation. Each bounded envelope commits only latest-observation upserts and
receipt metadata in a separate SQLite transaction. Browsing reuses a frozen bulk
index until its database/WAL fingerprint changes; per-row tag/digest/folder lookups
use in-memory maps, not SQL or additional HTTP requests. Disabling collection does
no access-index filesystem work. UI cells use native tooltips and cached markup,
not thousands of additional UIkit tooltip instances or request handlers.
