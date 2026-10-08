ARG RUBY_VERSION=3.4.11
FROM ruby:${RUBY_VERSION}-slim-bookworm AS build
RUN apt-get update && apt-get install -y --no-install-recommends build-essential libssl-dev zlib1g-dev pkg-config \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY Gemfile Gemfile.lock ./
RUN gem install bundler --version 4.0.22 --no-document \
    && bundle config set frozen true && bundle install --jobs 4 --retry 3
COPY . .
RUN bundle exec rspec
RUN bundle config set without 'development test' && bundle clean --force \
    && rm -rf /usr/local/bundle/cache /app/coverage /app/spec/results

FROM ruby:${RUBY_VERSION}-slim-bookworm AS deploy
RUN apt-get update && apt-get install -y --no-install-recommends curl libssl3 zlib1g libstdc++6 \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY --from=build /usr/local/bundle /usr/local/bundle
COPY --from=build /app /app
ENV RACK_ENV=production SERVER_ENV=production DOCKER_CONTAINER=true PORT=7000 PERFORMANCE=true
HEALTHCHECK --interval=30s --timeout=5s --retries=3 --start-period=30s CMD curl --fail http://localhost:$PORT/healthcheck || exit 1
CMD ["sh", "-c", "exec bundle exec rackup -o 0.0.0.0 -p ${PORT} -s falcon"]
