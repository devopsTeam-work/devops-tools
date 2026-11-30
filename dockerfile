# syntax=docker/dockerfile:1.7
# ==========================================================
# Minimal hardened image containing only Python, crane, and registry.
# Override REGISTRY to point at Artifactory for air-gapped builds.
# ==========================================================

ARG REGISTRY=docker.io
ARG GO_TAG=1.27.4-alpine
ARG PYTHON_TAG=3.14.10-alpine3.24
ARG REGISTRY_TAG=3.1.2

FROM ${REGISTRY}/library/golang:${GO_TAG} AS crane-builder
RUN mkdir -p /out/bin && \
    CGO_ENABLED=0 GOBIN=/out/bin go install -trimpath -ldflags="-s -w" github.com/google/go-containerregistry/cmd/crane@v0.22.1 && \
    /out/bin/crane version

FROM ${REGISTRY}/library/registry:${REGISTRY_TAG} AS registry

FROM ${REGISTRY}/library/python:${PYTHON_TAG}

LABEL org.opencontainers.image.title="python-crane-registry" \
      org.opencontainers.image.description="Minimal Python + crane + OCI registry image"

ARG PIP_VERSION=26.3

# Upgrade Alpine packages (fixes openssl/zlib MEDIUMs), upgrade pip to 26.3
# (fixes vendored urllib3/msgpack HIGHs), and remove stale bundled ensurepip wheel
RUN apk upgrade --no-cache && \
    pip install --no-cache-dir --root-user-action=ignore --upgrade "pip==${PIP_VERSION}" && \
    rm -rf /usr/local/lib/python3.14/ensurepip/_bundled

COPY --from=crane-builder /out/bin/crane /usr/local/bin/crane
COPY --from=registry /bin/registry /usr/local/bin/registry
COPY --from=registry /etc/distribution/config.yml /etc/distribution/config.yml

# Verify all three tools execute cleanly
RUN python3 --version && \
    pip --version && \
    crane version && \
    registry --version

CMD ["/bin/sh"]
