FROM ghcr.io/gleam-lang/gleam:v1.19.2-erlang@sha256:e125c71f3195b5683b9553209a82de30c40d9f179510c4789d99dff13a45a56e AS build
WORKDIR /build
COPY server/gleam.toml server/manifest.toml ./
RUN gleam deps download
COPY server/src ./src
RUN gleam export erlang-shipment

FROM python:3.12-slim AS migrate
WORKDIR /work
RUN pip install --no-cache-dir 'psycopg[binary]==3.3.9'
COPY scripts/migrate.py scripts/runtime_role.py scripts/github_access.py ./scripts/
COPY db ./db
USER 65534:65534
CMD ["sh", "-ec", "python scripts/migrate.py && python scripts/runtime_role.py"]

FROM ghcr.io/gleam-lang/gleam:v1.19.2-erlang-slim@sha256:ceb69ea64b98c0b327480ad8eab48ce0dda1fff83e014c183ec801e50daa4835 AS app
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY --from=build /build/build/erlang-shipment/ ./
COPY server/public ./public
ENV PORT=8000 BIND_ADDRESS=0.0.0.0
USER 65534:65534
EXPOSE 8000
HEALTHCHECK --interval=30s --timeout=5s --start-period=15s CMD curl -fsS "http://127.0.0.1:${PORT}/health" || exit 1
ENTRYPOINT ["./entrypoint.sh"]
CMD ["run"]
