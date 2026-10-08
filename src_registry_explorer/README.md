# Registry Explorer Service

The service serves the Sinatra/Slim interface through Rack and Falcon. Its backend
reads a Distribution filesystem registry, publishes immutable snapshots and
coordinates maintenance through a shared storage lock.

## Entry Points

- `config.ru`: Rack setup, request context and Sinatra application.
- `config.rb`: logging, telemetry and runtime defaults.
- `sinatra/sinatra_server.rb`: HTTP routes and template rendering.
- `backend/`: storage, manifest graph, snapshots, maintenance, API and archive readers.
- `utils/`: template helpers and measurement utilities.
- `spec/`: unit, request and opt-in real-registry integration tests.
- `benchmarks/`: refresh and synthetic scaling measurements.

The Docker runtime uses Ruby 3.4.11 and Bundler 4.0.22. Dependencies are pinned in
`Gemfile.lock`; `.ruby-version` selects the development Ruby version.

## Tests

From this directory:

```sh
bundle install
bundle exec rake spec
```

Integration specs are destructive and require explicitly configured disposable
registry data. They are skipped when that configuration is absent.

## Documentation

- [Project Guide](../readme.md): local Compose and IDE setup.
- [Architecture](.knowledge/architecture.md): data flow and safety invariants.
- [Backend Operations](.knowledge/backend-operations.md): environment variables,
  deployment, integration tests and error handling.
- [Performance](.knowledge/performance.md): benchmark usage and measurements.
