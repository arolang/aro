# =============================================================================
# ARO Runtime Docker Image
# =============================================================================
# The container an `aro build` output runs in.
#
# It used to be `ubuntu:22.04` plus libcurl, libssl, libstdc++, libatomic and
# libxml2, with **every Swift `.so` copied out of `swift:6.3-jammy`** and an
# `LD_LIBRARY_PATH` pointing at them. That image was the operational admission
# that built binaries were not standalone (GitLab #625): if the runtime has to
# ship the Swift runtime, the binary did not contain it.
#
# It does now. `Linker.swift` links the Foundation archives from
# `swift_static/linux` inside the `-Bstatic` bracket (GitLab #600), so a glibc
# `--static` build resolves Swift and Foundation at link time and needs none of
# those files. What is left is the C runtime and the two libraries Foundation
# itself dlopens through: libcurl for URLSession, and the TLS roots it verifies
# against.
#
# For `--target linux-musl` even this is more than necessary — that output has
# no dynamic dependencies at all and runs on `scratch`. See the note at the
# bottom.
#
# Usage (in a multi-stage build):
#   FROM ghcr.io/arolang/aro-buildsystem:latest AS builder
#   WORKDIR /app
#   COPY *.aro ./
#   RUN aro build . --optimize
#
#   FROM ghcr.io/arolang/aro-runtime:latest
#   COPY --from=builder /app/myapp /usr/local/bin/myapp
#   ENTRYPOINT ["/usr/local/bin/myapp"]
# =============================================================================

FROM debian:bookworm-slim

LABEL org.opencontainers.image.title="ARO Runtime"
LABEL org.opencontainers.image.description="Runtime environment for ARO compiled binaries: a C runtime, libcurl and TLS roots. No Swift."
LABEL org.opencontainers.image.source="https://github.com/arolang/aro"
LABEL org.opencontainers.image.vendor="ARO Language"

# Make apt tolerate a flaky mirror. The arm64 build fetches through QEMU
# emulation, which intermittently drops connections; without retries
# `apt-get update` only WARNS on a failed index fetch, returns 0, and the
# install dies with a misleading "no installation candidate" against an empty
# cache.
RUN printf 'Acquire::Retries "8";\nAcquire::http::Timeout "30";\nAcquire::https::Timeout "30";\n' \
      > /etc/apt/apt.conf.d/99-aro-retries

# What a statically linked ARO binary still resolves at run time:
#
#   libcurl4        FoundationNetworking's transport — URLSession, and so the
#                   Request action and the HTTP client
#   ca-certificates the roots libcurl verifies against; without them every
#                   HTTPS request fails with a certificate error rather than
#                   a missing-library one, which is worse to diagnose
#
# libstdc++, libgcc_s, libm, libz and libc itself are in the base image. There
# is deliberately nothing else here: an addition to this list means something
# stopped being linked statically, and that is worth noticing.
RUN apt-get update && apt-get install -y --no-install-recommends \
    libcurl4 \
    ca-certificates \
    libstdc++6 \
    libatomic1 \
    && rm -rf /var/lib/apt/lists/*

# Create non-root user for running applications
RUN useradd -m -s /bin/bash aro

WORKDIR /app
USER aro

# =============================================================================
# Smaller still: musl
# =============================================================================
# `aro build . --target linux-musl` produces a binary with no dynamic
# dependencies whatsoever — `ldd` reports "not a dynamic executable". That one
# needs no base image at all:
#
#   FROM ghcr.io/arolang/aro-runtime-static:latest   # scratch + TLS roots
#   COPY --from=builder /app/myapp /myapp
#   ENTRYPOINT ["/myapp"]
#
# docker/runtime-static is that image. libxml2 and libzmq5 are not installed
# here any more either: no produced binary links libxml2 (GitLab #456), and
# libzmq is the toolchain's (`aro kernel`), never an application's.
# =============================================================================
