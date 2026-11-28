# =============================================================================
# ARO Static Runtime Image — for `aro build --target *-linux-musl`
# =============================================================================
# A fully static ARO binary has no dynamic dependencies at all (GitLab #454):
# no libc, no Swift, no libcurl. It needs exactly one file from the outside
# world, and only if it makes HTTPS requests: the CA roots its statically
# linked libcurl verifies servers against. That is this image — `scratch`
# plus `/etc/ssl/certs/ca-certificates.crt` (GitLab #625).
#
# Usage:
#   FROM ghcr.io/arolang/aro-buildsystem:latest AS builder
#   WORKDIR /app
#   COPY . .
#   RUN aro build . --target linux-musl --strip
#
#   FROM ghcr.io/arolang/aro-runtime-static:latest
#   COPY --from=builder /app/app /app
#   ENTRYPOINT ["/app"]

FROM alpine:3.20 AS certs
RUN apk add --no-cache ca-certificates

FROM scratch
LABEL org.opencontainers.image.title="ARO Static Runtime"
LABEL org.opencontainers.image.description="scratch + TLS roots: the whole runtime a fully static (musl) ARO binary needs."
LABEL org.opencontainers.image.source="https://github.com/arolang/aro"
LABEL org.opencontainers.image.vendor="ARO Language"
COPY --from=certs /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
