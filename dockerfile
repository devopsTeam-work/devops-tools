# ==========================================================
# Minimal hardened image containing only Python, crane, and registry.
# Built locally inside ELTA using ephemeral build-time CA secrets and
# assembled into a clean final stage with zero corporate CA certificates
# and zero internal ELTA/Artifactory metadata so it is safe to push to
# Docker Hub (public registry).
#
# Local ELTA build:
#   docker build --provenance=false --sbom=false \
#     --secret id=ca,src=/etc/ssl/certs/ca-certificates.crt \
#     -t python-crane-registry:1.2 .
# ==========================================================

ARG DOCKER_REGISTRY=artifactory.gcp.elta.co.il/docker.io
ARG DHI_REGISTRY=artifactory.gcp.elta.co.il/dhi.io
ARG GO_TAG=1.27.4-alpine
ARG PYTHON_TAG=3.14.10-alpine3.24
ARG DHI_KEYS_TAG=3.12-alpine3.24-dev
ARG CRANE_TAG=v0.22.1
ARG REGISTRY_TAG=3.1.2

# Compile both crane and registry from source using Go 1.27.4 so neither binary
# embeds vulnerable Go stdlib (fixes all 13 Go 1.26.8 CVEs from upstream
# library/registry:3.1.2 and Go 1.27.1 CVEs from upstream crane:v0.22.1) and
# bump vulnerable Go module dependencies in distribution/v3.
FROM ${DOCKER_REGISTRY}/library/golang:${GO_TAG} AS go-builder

ARG CRANE_TAG
ARG REGISTRY_TAG
ARG GOPROXY=https://proxy.golang.org

RUN --mount=type=secret,id=ca,target=/tmp/ca.crt \
    --mount=type=cache,target=/go/pkg/mod \
    --mount=type=cache,target=/root/.cache/go-build \
    set -eux; \
    if [ -s /tmp/ca.crt ]; then export SSL_CERT_FILE=/tmp/ca.crt; fi; \
    export GOPROXY="${GOPROXY}"; \
    mkdir -p /out/bin; \
    # 1. Build crane with Go 1.27.4
    CGO_ENABLED=0 GOBIN=/out/bin go install -trimpath -ldflags="-s -w" \
      "github.com/google/go-containerregistry/cmd/crane@${CRANE_TAG}"; \
    # 2. Build distribution/v3 registry with Go 1.27.4 + patched Go module deps
    MOD_DIR=$(go mod download -json "github.com/distribution/distribution/v3@v${REGISTRY_TAG}" \
      | sed -n 's/.*"Dir": "\([^"]*\)".*/\1/p'); \
    cp -r "${MOD_DIR}" /tmp/dist; \
    chmod -R u+w /tmp/dist; \
    cd /tmp/dist; \
    go get \
      github.com/go-jose/go-jose/v4@v4.1.9 \
      github.com/klauspost/compress@v1.20.5 \
      go.opentelemetry.io/otel@v1.47.0 \
      go.opentelemetry.io/otel/sdk@v1.47.0 \
      go.opentelemetry.io/otel/sdk/log@v1.47.0 \
      go.opentelemetry.io/otel/exporters/otlp/otlptrace@v1.47.0 \
      go.opentelemetry.io/otel/exporters/otlp/otlptrace/otlptracegrpc@v1.47.0 \
      go.opentelemetry.io/otel/exporters/otlp/otlptrace/otlptracehttp@v1.47.0 \
      golang.org/x/net@v0.63.0; \
    CGO_ENABLED=0 go build -mod=mod -trimpath \
      -ldflags="-s -w -X github.com/distribution/distribution/v3/version.version=${REGISTRY_TAG} -X github.com/distribution/distribution/v3/version.mainpkg=github.com/distribution/distribution/v3" \
      -o /out/bin/registry ./cmd/registry; \
    rm -rf /tmp/dist; \
    /out/bin/crane version; \
    /out/bin/registry --version

# Only used to copy the official /etc/distribution/config.yml (no Go 1.26.8 binary)
FROM ${DOCKER_REGISTRY}/library/registry:${REGISTRY_TAG} AS registry-config

# Only used at build time to verify package signatures from the public DHI Alpine 3.24 APK repo
FROM ${DHI_REGISTRY}/python:${DHI_KEYS_TAG} AS dhi-keys

# Build and patch the complete root filesystem in an intermediate stage so no
# corporate CA secret references, ELTA URLs, or stale vulnerable layers survive
# into the final image.
FROM ${DOCKER_REGISTRY}/library/python:${PYTHON_TAG} AS rootfs

ARG PIP_INDEX_URL=https://artifactory.gcp.elta.co.il/artifactory/api/pypi/pypi.org/simple
ARG PIP_VERSION=26.3
ARG APK_REPO=https://dhi.io/apk/alpine/v3.24/main

# 1. Upgrade Alpine 3.24 OS packages (fixes CVE-2026-95691 and all OpenSSL/zlib CVEs)
#    using signed packages from the public DHI Alpine 3.24 repo, then remove temporary DHI keys.
# 2. Upgrade pip to 26.3 (fixes vendored urllib3 & msgpack CVEs) and remove ensurepip bundled wheel.
# 3. Remove dead vendored pip/_vendor/pkg_resources (extracted from setuptools 70.3.0;
#    unconditionally unused on Python 3.14+ where pip only uses importlib.metadata) and
#    keep vendor.txt, bom.cdx.json, and RECORD accurate (fixes CVE-2026-23949 & CVE-2025-47273).
RUN --mount=type=secret,id=ca,target=/tmp/ca.crt \
    --mount=type=bind,from=dhi-keys,source=/etc/apk/keys,target=/tmp/dhi-keys \
    set -eux; \
    if [ -s /tmp/ca.crt ]; then export PIP_CERT=/tmp/ca.crt SSL_CERT_FILE=/tmp/ca.crt; fi; \
    cp /tmp/dhi-keys/*dhi*.rsa.pub /etc/apk/keys/; \
    apk upgrade --no-cache \
      --repositories-file /dev/null \
      --repository "${APK_REPO}"; \
    rm -f /etc/apk/keys/*dhi*.rsa.pub; \
    pip install --no-cache-dir --root-user-action=ignore --index-url "${PIP_INDEX_URL}" --upgrade "pip==${PIP_VERSION}"; \
    rm -rf /usr/local/lib/python3.14/ensurepip/_bundled /root/.cache /var/cache/apk/*; \
    python3 - <<'PY'
import base64
import hashlib
import json
import pathlib
import shutil

site = pathlib.Path("/usr/local/lib/python3.14/site-packages")
vendor = site / "pip" / "_vendor"
dist_info = next(site.glob("pip-*.dist-info"))

shutil.rmtree(vendor / "pkg_resources", ignore_errors=True)
shutil.rmtree(dist_info / "licenses" / "src" / "pip" / "_vendor" / "pkg_resources", ignore_errors=True)

vendor_txt = vendor / "vendor.txt"
vendor_lines = [
    ln for ln in vendor_txt.read_text(encoding="utf-8").splitlines()
    if not ln.strip().lower().startswith("setuptools==")
]
vendor_txt.write_text("\n".join(vendor_lines) + "\n", encoding="utf-8")

bom_path = vendor / "bom.cdx.json"
if bom_path.exists():
    bom = json.loads(bom_path.read_text(encoding="utf-8"))
    bom["components"] = [c for c in bom.get("components", []) if c.get("name") != "setuptools"]
    cleaned_deps = []
    for dep in bom.get("dependencies", []):
        if "setuptools@" in dep.get("ref", ""):
            continue
        if "dependsOn" in dep:
            dep["dependsOn"] = [d for d in dep["dependsOn"] if "setuptools@" not in d]
        cleaned_deps.append(dep)
    bom["dependencies"] = cleaned_deps
    bom_path.write_text(json.dumps(bom, indent=2) + "\n", encoding="utf-8")

rec_path = dist_info / "RECORD"
updated = {"pip/_vendor/vendor.txt": vendor_txt}
if bom_path.exists():
    updated["pip/_vendor/bom.cdx.json"] = bom_path
new_rec = []
for line in rec_path.read_text(encoding="utf-8").splitlines():
    rel = line.split(",", 1)[0]
    if "pip/_vendor/pkg_resources/" in rel:
        continue
    if rel in updated:
        data = updated[rel].read_bytes()
        digest = base64.urlsafe_b64encode(hashlib.sha256(data).digest()).rstrip(b"=").decode("ascii")
        new_rec.append(f"{rel},sha256={digest},{len(data)}")
    else:
        new_rec.append(line)
rec_path.write_text("\n".join(new_rec) + "\n", encoding="utf-8")
PY

COPY --from=go-builder /out/bin/crane /usr/local/bin/crane
COPY --from=go-builder /out/bin/registry /usr/local/bin/registry
COPY --from=registry-config /etc/distribution/config.yml /etc/distribution/config.yml

# Verify all tools and stdlib modules work cleanly and confirm no build secret remains
RUN [ ! -e /tmp/ca.crt ] && \
    python3 --version && \
    python3 -c "import ssl, hashlib, ctypes, zlib, sqlite3, lzma, bz2; print(ssl.OPENSSL_VERSION)" && \
    pip --version && \
    pip check && \
    crane version && \
    registry --version && \
    rm -rf /root/.cache /tmp/* /var/cache/apk/*

# ==========================================================
# Final clean public image:
# - Zero corporate CA certificates (only upstream public root CAs)
# - Zero ELTA / Artifactory / ca.crt metadata in layer history
# - Single squashed rootfs layer (no stale vulnerable lower layers)
# ==========================================================
FROM scratch

COPY --from=rootfs / /

ENV PATH="/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin" \
    LANG="C.UTF-8" \
    PYTHON_VERSION="3.14.10" \
    PYTHON_SHA256="de414a57119abef52784d8993e341d53aed635fc2b05c2607d9f98a2c5b72032"

LABEL org.opencontainers.image.title="python-crane-registry" \
      org.opencontainers.image.description="Minimal Python + crane + OCI registry image"

CMD ["/bin/sh"]
