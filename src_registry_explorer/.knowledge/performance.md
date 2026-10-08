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
