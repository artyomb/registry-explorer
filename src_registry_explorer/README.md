# Registry Explorer Service

The service serves the Sinatra/Slim interface through Rack and Falcon. Its backend
reads a Distribution filesystem registry, publishes immutable snapshots and
coordinates maintenance through a shared storage lock.

## Entry Points

- `config.ru`: Rack setup, request context and Sinatra application.
- `config.rb`: logging, telemetry and runtime defaults.
- `sinatra/sinatra_server.rb`: HTTP routes and template rendering.
- `backend/`: storage, manifest graph, snapshots, maintenance, daily cleanup, optional access history, API and archive readers.
- `utils/`: template helpers and measurement utilities.
- `spec/`: unit, request and opt-in real-registry integration tests.
- `benchmarks/`: refresh and synthetic scaling measurements.
- `public/js/registry_search.js`: indexed main-page filtering and tree interaction.

The Docker runtime uses Ruby 3.4.11 and Bundler 4.0.22. Dependencies are pinned in
`Gemfile.lock`; `.ruby-version` selects the development Ruby version.

Local Docker development uses
[debugging_registry_explorer/docker-compose.yaml](../debugging_registry_explorer/docker-compose.yaml)
and the shared `registry-explorer (local Docker)` IDE run. Each launch builds with
caching: source edits reuse the system-tool and gem layers, while specs still run
before startup. The native `config.ru` run remains available for Ruby debugging.

## Tests

From this directory:

```sh
bundle install
bundle exec rake spec
```

Integration specs are destructive and require explicitly configured disposable
registry data. They are skipped when that configuration is absent.

The optional `spec/browser/main_search.cjs` suite validates main-page search,
expansion and filtered deletion with 2,040 tags and 6,168 image-history entries.
Its fixture is read-only and deletion requests are intercepted. See
[Browser Search](.knowledge/performance.md#browser-search) for setup and commands.

Optional last-access tracking uses authenticated Distribution notifications and a
local SQLite index, independent of registry snapshots and cleanup policy. It shows
timestamps and registry-reported client addresses, and distinguishes unavailable
collection, unverified delivery and verified collection with no observations.
See [Access History](.knowledge/backend-operations.md#access-history) for setup,
older-registry compatibility and limitations.

## Documentation

- [Project Guide](../readme.md): local Compose and IDE setup.
- [Architecture](.knowledge/architecture.md): data flow and safety invariants.
- [Backend Operations](.knowledge/backend-operations.md): environment variables,
  deployment, integration tests and error handling.
- [Performance](.knowledge/performance.md): benchmark usage and measurements.
