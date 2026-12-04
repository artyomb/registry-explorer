# Distribution descriptor cache and external filesystem GC

Investigated on 2026-12-03 against pinned Registry 3.0.0 and 3.1.2 images, using
the explorer's actual maintenance service on private synthetic filesystem data.
No production storage, backup, deployment configuration or deletion algorithm
was changed. This is also relevant to the daily automatic cleanup job.

## Two independent caches

The explorer's snapshot/graph caches describe the registry catalog and calculate
sizes and retained reachability. Maintenance invalidates these after a mutation.
These are not Distribution's `storage.cache.blobdescriptor: inmemory` cache.

Distribution caches descriptors (digest, size, media type) and repository blob
membership, not the layer/config bytes. On a hit, its cached statter returns the
descriptor without checking the backing file or repository link. The in-memory
cache is bounded/evicted, not a freshness TTL synchronized with filesystem GC.
Waiting a fixed interval is not a reliable invalidation strategy; a hot entry can
remain cached until eviction or registry restart.
See [the cached statter](https://github.com/distribution/distribution/blob/v3.1.2/registry/storage/cache/cachedblobdescriptorstore.go)
and [the memory provider](https://github.com/distribution/distribution/blob/v3.1.2/registry/storage/cache/memory/memory.go).

Explorer GC runs outside the registry process. It removes only unprotected blob
directories and eligible links after computing retained reachability, but it cannot
invalidate descriptors held inside the live Distribution process. No general
public descriptor-cache flush API was found in the checked released routes.

## Reproduced sequence

1. Upload a valid tar layer and HEAD it so the live registry caches its descriptor.
   No retained manifest references this disposable layer.
2. With no push in progress, run `runtime.maintenance.collect([digest])` on the
   same disposable filesystem. Confirm one removal and absence of the blob file.
3. HEAD/GET that digest, then PUT a new manifest referencing it without uploading
   replacement layer bytes. This models a client trusting the successful HEAD and
   skipping an upload. The PUT happens after GC, not concurrently with it.
4. Verify original retained manifest/config/layer bodies and their SHA-256 values.
5. Restart the disposable registry and retry HEAD. Then force a real upload of
   the missing layer bytes and verify a complete, digest-correct GET.

Observed results:

| Registry | Descriptor cache | HEAD after GC | GET after GC | New manifest without layer re-upload |
| --- | --- | --- | --- | --- |
| 3.0.0 | inmemory | 200 | 200 headers, 0/2048 bytes, curl exit 18 | 201, accepted |
| 3.0.0 | disabled | 404 | 404 with JSON error | 400, rejected |
| 3.1.2 | inmemory | 200 | 200 headers, 0/2048 bytes, curl exit 18 | 201, accepted |
| 3.1.2 | disabled | 404 | 404 with JSON error | 400, rejected |

All retained test objects remained byte/digest-correct in all four cases. After
restart, the removed digest returned 404 in every case. Restart alone did not
restore bytes. Forced byte re-upload restored the exact layer in every case.

This confirms the failure is not limited to pull-through caches or one registry
version. The upstream
[open issue 5010](https://github.com/distribution/distribution/issues/5010)
reports related symptoms in proxy mode; the local test independently covers the
supplied filesystem/non-proxy configuration. It is not a benchmark of production
disk latency or a claim that every ordinary Docker push takes the simulated path.

## Why responses and writes behave this way

`linkedBlobStore.Stat` uses cached membership/descriptor data. Blob serving sets
the response length from that descriptor; the file reader opens storage lazily
and treats a missing backing object as EOF. Thus headers can say 200 even though
the body is truncated. See [blob serving](https://github.com/distribution/distribution/blob/v3.1.2/registry/storage/blobserver.go)
and [the reader](https://github.com/distribution/distribution/blob/v3.1.2/registry/storage/filereader.go).

Manifest dependency validation also uses the cached blob statter, allowing the
later test PUT to accept a missing cached dependency. The operational risk is
therefore more than misleading removal diagnostics: a later push may publish an
unpullable image if its client skips the missing layer based on the stale HEAD.
Excluding overlapping pushes remains necessary, but does not by itself clear
these stale entries when pushes resume.

The [3.1.2 write-path fix](https://github.com/distribution/distribution/pull/4868)
checks the physical driver rather than a cached stat before `blobStore.Put` skips
writing existing content. It does not invalidate every cached read or manifest
dependency lookup. A forced layer upload can restore bytes, but a client that
trusts the stale HEAD may never send them. See
[blobStore.Put](https://github.com/distribution/distribution/blob/v3.1.2/registry/storage/blobstore.go)
and [upload finalization](https://github.com/distribution/distribution/blob/v3.1.2/registry/storage/blobwriter.go).

This is not evidence that retained history/shared layers are eligible for deletion.
Current roots, kept history, shared descendants and referrers retain their existing
protection. No retention, warning, cutoff/count or deletion-policy change is
proposed here. Explorer invalidation cannot flush a separate process's native cache.

## Configuration choices

For frequent external GC, evaluate disabling only the native descriptor cache:

```yaml
storage:
  cache:
    blobdescriptor: ""
```

Alternatively set `REGISTRY_STORAGE_CACHE_BLOBDESCRIPTOR=` on the registry service.
Keep its existing filesystem, delete, tag-concurrency, maintenance and notification
settings. Apply the config through the deployment source and recreate the registry
in a controlled window. This setting belongs to Distribution, not the explorer.
If an environment override still sets `inmemory`, changing YAML alone is insufficient.

This was verified in both pinned versions. It removes cached descriptor/membership
shortcuts, not the explorer's graph caches or operating-system page cache. Expect
more filesystem metadata lookups on pulls and validation; measure on the actual
node/storage. No production performance measurement was performed here. It does
not restore already missing bytes or replace the no-push maintenance rule.

Keeping `inmemory` and deliberately restarting the registry after GC is another
option. Keep pushes paused until restart and validation finish. The single-replica,
stop-first deployment will be unavailable during that restart; in-flight requests
can fail. A restart discards memory entries but does not repair previously accepted
broken manifests. Do not equate an explorer restart/cache refresh with a registry
restart. The explorer neither controls Docker nor schedules a registry restart.

Do not add native `garbage-collect --delete-untagged` to solve this: it does not
implement explorer history retention and could remove deliberately kept versions.
Do not assume changing to Redis is a correctness fix for external filesystem GC.

## Validation and incident handling

- Check the real registry blob file and actual GET bytes, not just HEAD or UI sizes.
- Use a fresh client/data directory when testing a pull. Locally cached layers can
  hide missing registry content. For a selected blob, require successful complete
  GET and compare its SHA-256 to the requested digest; 200 headers alone are not a
  pass. Use existing secure credentials and never paste tokens into logs.
- If a retained object is genuinely missing, cache clearing does not recover it.
  Restore exact bytes from a trusted backup/source or force a complete upload, then
  verify the affected manifest's full dependency chain. Do not rewrite an index
  merely to suppress a missing-layer error.
- Keep backups and do not run exploratory deletion against production or an
  original backup. These checks do not prove all existing production content is
  complete; they only verify the isolated scenarios described above.

Run `debugging_registry_explorer/registry_descriptor_cache_check.rb` using the
[debugging instructions](../../debugging_registry_explorer/README.md#descriptor-cache-check).
The check pins both images, owns temporary data/containers, uses the real explorer
GC and removes its resources on exit. It makes no production changes and can be
repeated as a standalone diagnostic.
