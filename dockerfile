# ==========================================================
# Minimal image containing only Python, crane, and registry
# Default registries use ELTA Artifactory mirrors; override
# DOCKER_REGISTRY / GCR_REGISTRY / PIP_INDEX_URL if building
# outside ELTA.
# ==========================================================

ARG DOCKER_REGISTRY=artifactory.gcp.elta.co.il/docker.io
ARG GCR_REGISTRY=artifactory.gcp.elta.co.il/gcr.io
ARG PYTHON_TAG=3.14.10-alpine3.24
ARG CRANE_TAG=v0.22.1
ARG REGISTRY_TAG=3.1.2

FROM ${GCR_REGISTRY}/go-containerregistry/crane:${CRANE_TAG} AS crane
FROM ${DOCKER_REGISTRY}/library/registry:${REGISTRY_TAG} AS registry

FROM ${DOCKER_REGISTRY}/library/python:${PYTHON_TAG}

LABEL org.opencontainers.image.title="python-crane-registry" \
      org.opencontainers.image.description="Minimal Python + crane + OCI registry image"

ARG PIP_INDEX_URL=https://pypi.org/simple
ARG PIP_VERSION=26.3

# Upgrade pip to 26.3 (fixes vendored urllib3 2.8.0 & msgpack 1.2.4 CVEs)
# and remove stale bundled ensurepip wheel
RUN --mount=type=secret,id=ca,target=/tmp/ca.crt \
    if [ -s /tmp/ca.crt ]; then export PIP_CERT=/tmp/ca.crt; fi && \
    pip install --no-cache-dir --root-user-action=ignore --index-url "${PIP_INDEX_URL}" --upgrade "pip==${PIP_VERSION}" && \
    rm -rf /usr/local/lib/python3.14/ensurepip/_bundled

COPY --from=crane /ko-app/crane /usr/local/bin/crane
COPY --from=registry /bin/registry /usr/local/bin/registry
COPY --from=registry /etc/distribution/config.yml /etc/distribution/config.yml

# Verify all three tools execute cleanly
RUN python3 --version && \
    pip --version && \
    crane version && \
    registry --version

CMD ["/bin/sh"]
