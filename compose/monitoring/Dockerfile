FROM ghcr.io/mm503/tautulli-exporter:latest@sha256:3cc1c29c7444a9b49296c740028f98778384511a486771edc40a5b73c3ecb912 AS tautulli-binary
FROM druggeri/nut_exporter:3.3.0@sha256:276460d141c732772f8b1fcd785a7de272473e6d39fd85c32b163efc2999cb9a AS nut-binary

FROM alpine:3.25@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e AS base
RUN apk add --no-cache ca-certificates

FROM base AS tautulli-exporter
COPY --from=tautulli-binary /app/tautulli-exporter /app/tautulli-exporter
ENTRYPOINT ["/docker-entrypoint.sh", "/app/tautulli-exporter"]

FROM base AS nut-exporter
COPY --from=nut-binary /nut_exporter /nut_exporter
ENTRYPOINT ["/docker-entrypoint.sh", "/nut_exporter"]
