# syntax=docker/dockerfile:1.7
# ==========================================================
# Hardened build — same tooling, same entrypoint.
# Changes are security-only: pinned versions, no remote
# script execution, OS package upgrade, cache cleanup.
# ==========================================================

# ---------- Base images (override to point at Artifactory) ----------
ARG REGISTRY=docker.io
ARG ALPINE_TAG=3.22
ARG GO_TAG=1.27.4-alpine
ARG REGISTRY_TAG=3.1.2
ARG DOCKER_CLI_TAG=29.10.1-cli
ARG NODE_TAG=24.22.3-slim
ARG JENKINS_TAG=2.592
ARG UV_IMAGE=ghcr.io/astral-sh/uv:0.13.10

# Named stages for every external image, so all of them are overridable for
# the air-gapped build, e.g.:
#   --build-arg REGISTRY=artifactory.corp/docker-remote \
#   --build-arg UV_IMAGE=artifactory.corp/ghcr-remote/astral-sh/uv:0.13.10
FROM ${UV_IMAGE} AS uv
FROM ${REGISTRY}/library/registry:${REGISTRY_TAG} AS registry
FROM ${REGISTRY}/library/docker:${DOCKER_CLI_TAG} AS docker-cli
FROM ${REGISTRY}/jenkins/jenkins:${JENKINS_TAG} AS jenkins

FROM ${REGISTRY}/library/golang:${GO_TAG} AS ct-builder
RUN mkdir -p /out/bin && \
    CGO_ENABLED=0 GOBIN=/out/bin go install -trimpath -ldflags="-s -w" github.com/helm/chart-testing/v3/ct@v3.15.0 && \
    /out/bin/ct version

FROM ${REGISTRY}/library/node:${NODE_TAG} AS node-builder
RUN npm install -g --prefix=/opt/gitlab-mcp "@structured-world/gitlab-mcp@9.1.2" && \
    npm cache clean --force


# ==========================================================
# Stage 1: Binaries Downloader & Builder
# ==========================================================
FROM ${REGISTRY}/library/alpine:${ALPINE_TAG} AS builder

# -e + pipefail: a failing curl in a "curl | tar" pipe now fails the build
SHELL ["/bin/ash", "-eo", "pipefail", "-c"]

RUN apk upgrade --no-cache && \
    apk add --no-cache --upgrade curl wget tar unzip bash ca-certificates

WORKDIR /downloads

# ---------- Pinned tool versions (single place to bump) ----------
ARG JFR_VERSION=1.0-beta-32
ARG JFROG_CLI_VERSION=2.134.0
ARG HELM_VERSION=3.22.1
ARG KUBECTL_VERSION=1.37.3
ARG YQ_VERSION=4.54.3
ARG RANCHER_VERSION=2.15.4
ARG CRANE_VERSION=0.22.1

ENV CURL_OPTS="--proto =https --tlsv1.2 -fsSL --retry 3 --retry-delay 2 --max-time 600"

RUN mkdir -p /out/bin /out/jfr

# 1. Rancher CLI
RUN : "${RANCHER_VERSION:?RANCHER_VERSION is not defined}" \
    && curl ${CURL_OPTS} \
        "https://github.com/rancher/cli/releases/download/v${RANCHER_VERSION}/rancher-linux-amd64-v${RANCHER_VERSION}.tar.gz" \
        -o /tmp/rancher-cli.tar.gz \
    && tar -xzf /tmp/rancher-cli.tar.gz -C /tmp \
    && mv "/tmp/rancher-v${RANCHER_VERSION}/rancher" \
          "/out/bin/rancher" \
    && chmod 0755 "/out/bin/rancher" \
    && rm -f /tmp/rancher-cli.tar.gz \
    && rm -rf "/tmp/rancher-v${RANCHER_VERSION}"

# 2. Jenkinsfile Runner
RUN curl ${CURL_OPTS} -o /tmp/jfr.zip "https://github.com/jenkinsci/jenkinsfile-runner/releases/download/${JFR_VERSION}/jenkinsfile-runner-${JFR_VERSION}.zip" && \
    unzip -q /tmp/jfr.zip -d /out/jfr && rm -f /tmp/jfr.zip

# 3. JFrog CLI
RUN ARCH=$(uname -m | sed 's/x86_64/amd64/;s/aarch64/arm64/') && \
    curl ${CURL_OPTS} -o /out/bin/jf \
      "https://releases.jfrog.io/artifactory/jfrog-cli/v2-jf/${JFROG_CLI_VERSION}/jfrog-cli-linux-${ARCH}/jf"

# 4. Helm
RUN ARCH=$(uname -m | sed 's/x86_64/amd64/;s/aarch64/arm64/') && \
    curl ${CURL_OPTS} "https://get.helm.sh/helm-v${HELM_VERSION}-linux-${ARCH}.tar.gz" \
      | tar -xz --strip-components=1 -C /out/bin "linux-${ARCH}/helm"

# 5. Kubectl and yq
RUN ARCH=$(uname -m | sed 's/x86_64/amd64/;s/aarch64/arm64/') && \
    curl ${CURL_OPTS} -o /out/bin/kubectl "https://dl.k8s.io/release/v${KUBECTL_VERSION}/bin/linux/${ARCH}/kubectl" && \
    curl ${CURL_OPTS} -o /out/bin/yq "https://github.com/mikefarah/yq/releases/download/v${YQ_VERSION}/yq_linux_${ARCH}"

# 6. Crane (go-containerregistry)
RUN ARCH=$(uname -m | sed 's/aarch64/arm64/') && \
    curl ${CURL_OPTS} "https://github.com/google/go-containerregistry/releases/download/v${CRANE_VERSION}/go-containerregistry_Linux_${ARCH}.tar.gz" \
      | tar -xz -C /out/bin crane

RUN chmod 0755 /out/bin/* /out/jfr/bin/jenkinsfile-runner

# Sanity check
RUN /out/bin/jf --version >/dev/null && \
    /out/bin/kubectl version --client >/dev/null && \
    /out/bin/helm version --short >/dev/null && \
    /out/bin/yq --version >/dev/null && \
    /out/bin/crane version >/dev/null

# ==========================================================
# Stage 2: Final Production Image (Ubuntu based for manylinux)
# ==========================================================
FROM ${REGISTRY}/library/ubuntu:24.04

LABEL org.opencontainers.image.title="devops-jenkinsfile-runner" \
      org.opencontainers.image.description="Jenkinsfile Runner + K8s/Helm/GitOps toolchain" \
      org.opencontainers.image.base.name="ubuntu:24.04"

SHELL ["/bin/bash", "-eo", "pipefail", "-c"]

# ----------------------------------------------------------

# Copy external binary tools (from ARG-driven stages for air-gapped builds)
COPY --from=ct-builder /out/bin/ct /usr/local/bin/ct
COPY --from=uv /uv /bin/
COPY --from=registry /bin/registry /usr/local/bin/registry
COPY --from=registry /etc/distribution/config.yml /etc/distribution/config.yml
COPY --from=docker-cli /usr/local/bin/docker /usr/local/bin/docker
COPY --from=docker-cli /usr/local/libexec/docker/cli-plugins/docker-buildx /usr/local/libexec/docker/cli-plugins/docker-buildx
COPY --from=node-builder /usr/local/bin/node /usr/local/bin/node
COPY --from=node-builder /opt/gitlab-mcp /opt/gitlab-mcp

# Copy all pre-downloaded binaries from builder stage
COPY --from=builder /out/bin/ /usr/local/bin/
COPY --from=builder /out/jfr /opt/jfr
COPY --from=builder /out/bin/rancher /opt/rancher
ENV JAVA_HOME=/usr \
    JENKINS_HOME=/opt/jenkins \
    PATH="/opt/jfr/bin:${PATH}" \
    CURL_OPTS="--proto =https --tlsv1.2 -fsSL --retry 3 --retry-delay 2 --max-time 600" \
    DEBIAN_FRONTEND=noninteractive \
    PIP_BREAK_SYSTEM_PACKAGES=1

# Install base OS packages via apt (Ubuntu).
# docker CLI/buildx and Node.js come from official pinned stages above instead of
# stale Ubuntu packages (docker.io/npm pulled vulnerable containerd/buildkit/node-lodash).
RUN apt-get update && \
    apt-get upgrade -y && \
    apt-get install -y --no-install-recommends \
    git git-lfs bash tcsh curl sudo python3 python3-pip python3-venv iputils-ping tcpdump \
    wget skopeo zip util-linux jq vim nano podman podman-compose fuse-overlayfs openjdk-21-jre-headless \
    unzip tar fonts-dejavu-core sshpass openssh-client openssh-server \
    iptables openssl uidmap xfsprogs xz-utils pigz btrfs-progs e2fsprogs kmod ca-certificates && \
    apt-get clean && \
    rm -rf /var/lib/apt/lists/*

# Install Python MCP packages
# Thanks to Ubuntu's glibc, pip identifies the system correctly and pulls manylinux wheels.
RUN uv pip install --system --no-cache --prefix=/opt/mcp-atlassian mcp-atlassian==0.24.8 && \
    uv pip install --system --no-cache --prefix=/opt/jenkins-mcp mcp-jenkins==3.5.0 && \
    rm -rf /root/.cache /tmp/*

# ---------- Jenkins WAR hardening + plugins ----------
ARG COMMONS_CODEC_VERSION=1.23.0

# TODO: replace every `:latest` with the exact version from /opt/jenkins/plugins.lock
# (written by the build below). `:latest` makes this image non-reproducible and
# is an unreviewed supply-chain entry point in an image labelled "Hardened".
ARG JENKINS_PLUGINS="\
    workflow-aggregator:latest \
    workflow-job:latest \
    workflow-cps:latest \
    workflow-basic-steps:latest \
    workflow-durable-task-step:latest \
    workflow-step-api:latest \
    workflow-support:latest \
    script-security:latest \
    git:latest \
    git-client:latest"

RUN --mount=type=bind,from=jenkins,source=/usr/share/jenkins/jenkins.war,target=/tmp/jenkins.war \
    mkdir -p ${JENKINS_HOME}/plugins /tmp/war-patch/WEB-INF/lib && \
    cp /tmp/jenkins.war "${JENKINS_HOME}/jenkins.war" && \
    if unzip -Z1 "${JENKINS_HOME}/jenkins.war" "WEB-INF/lib/commons-codec-1.22.*.jar" >/dev/null 2>&1; then \
        curl ${CURL_OPTS} -o "/tmp/war-patch/WEB-INF/lib/commons-codec-${COMMONS_CODEC_VERSION}.jar" \
          "https://repo1.maven.org/maven2/commons-codec/commons-codec/${COMMONS_CODEC_VERSION}/commons-codec-${COMMONS_CODEC_VERSION}.jar" && \
        zip -d "${JENKINS_HOME}/jenkins.war" "WEB-INF/lib/commons-codec-1.22.*.jar" && \
        (cd /tmp/war-patch && zip -u "${JENKINS_HOME}/jenkins.war" "WEB-INF/lib/commons-codec-${COMMONS_CODEC_VERSION}.jar"); \
    fi && \
    COMMONS_IO_ENTRY=$(unzip -Z1 "${JENKINS_HOME}/jenkins.war" "WEB-INF/lib/commons-io-*.jar" | awk 'NR==1 {print}') && \
    COMMONS_IO_JAR=$(basename "${COMMONS_IO_ENTRY}") && \
    COMMONS_IO_VER=$(printf '%s' "${COMMONS_IO_JAR}" | sed -E 's/^commons-io-(.*)\.jar$/\1/') && \
    mkdir -p "/opt/jfr/repo/commons-io/commons-io/${COMMONS_IO_VER}" && \
    unzip -p "${JENKINS_HOME}/jenkins.war" "${COMMONS_IO_ENTRY}" > "/opt/jfr/repo/commons-io/commons-io/${COMMONS_IO_VER}/${COMMONS_IO_JAR}" && \
    rm -rf /opt/jfr/repo/commons-io/commons-io/2.11.0 && \
    sed -i "s|commons-io/2\.11\.0/commons-io-2\.11\.0\.jar|commons-io/${COMMONS_IO_VER}/${COMMONS_IO_JAR}|g" /opt/jfr/bin/jenkinsfile-runner && \
    rm -rf /tmp/war-patch && \
    for p in ${JENKINS_PLUGINS}; do \
        name="${p%%:*}"; ver="${p##*:}"; \
        if [ "$ver" = "latest" ]; then \
            url="https://updates.jenkins.io/latest/${name}.hpi"; \
        else \
            url="https://updates.jenkins.io/download/plugins/${name}/${ver}/${name}.hpi"; \
        fi; \
        curl ${CURL_OPTS} -o "${JENKINS_HOME}/plugins/${name}.hpi" "$url"; \
    done && \
    for f in ${JENKINS_HOME}/plugins/*.hpi; do \
        n=$(basename "$f" .hpi); \
        v=$(unzip -p "$f" META-INF/MANIFEST.MF | tr -d '\r' | awk -F': ' '/^Plugin-Version:/{print $2}'); \
        echo "${n}:${v}"; \
    done > ${JENKINS_HOME}/plugins.lock && \
    cat ${JENKINS_HOME}/plugins.lock


# Final cleanup and sanity check: no build caches, no leftover archives in the image
RUN rm -rf /root/.cache /root/.npm /tmp/* /var/tmp/* && \
    ct version >/dev/null && \
    crane version >/dev/null && \
    registry --version >/dev/null && \
    docker --version >/dev/null && \
    docker buildx version >/dev/null && \
    node --version >/dev/null && \
    jenkinsfile-runner --version >/dev/null


ENTRYPOINT ["jenkinsfile-runner", "-w", "/opt/jenkins", "-f", "/workspace/Jenkinsfile", "-p", "/opt/jenkins/plugins", "--workspace", "/workspace"]
