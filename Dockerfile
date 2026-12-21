# syntax=docker/dockerfile:1

FROM debian:trixie-slim AS download

# set the github runner version
ARG RUNNER_VERSION="2.338.2"

# Node.js LTS with npm. Node 24 has no armv7 build, so armv7 gets Node 22.
ARG NODE_VERSION="24.24.0"
ARG NODE_VERSION_ARMV7="22.24.0"

# set automatically by buildx (amd64, arm64, arm)
ARG TARGETARCH

RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl xz-utils \
    && rm -rf /var/lib/apt/lists/*

RUN case "${TARGETARCH}" in \
        amd64) NODE_ARCH="x64" ;; \
        arm64) NODE_ARCH="arm64" ;; \
        arm) NODE_ARCH="armv7l" NODE_VERSION="${NODE_VERSION_ARMV7}" ;; \
        *) echo "unsupported architecture: ${TARGETARCH}" && exit 1 ;; \
    esac \
    && NODE_TAR="node-v${NODE_VERSION}-linux-${NODE_ARCH}.tar.xz" \
    && cd /tmp \
    && curl -fsSLO "https://nodejs.org/dist/v${NODE_VERSION}/${NODE_TAR}" \
    && curl -fsSL "https://nodejs.org/dist/v${NODE_VERSION}/SHASUMS256.txt" | grep " ${NODE_TAR}\$" | sha256sum -c - \
    && mkdir -p /opt/node \
    && tar -xJf "${NODE_TAR}" -C /opt/node --strip-components=1 --no-same-owner \
    && rm -rf "${NODE_TAR}" /opt/node/share/doc /opt/node/CHANGELOG.md /opt/node/README.md

# map the docker target architecture to the runner release naming
# libcoreclrtraceptprovider.so is the optional LTTng tracing provider of .NET. It
# needs liblttng-ust.so.0, which Debian trixie no longer ships (only .so.1), and
# the runtime works without it.
RUN case "${TARGETARCH}" in \
        amd64) RUNNER_ARCH="x64" ;; \
        arm64) RUNNER_ARCH="arm64" ;; \
        arm) RUNNER_ARCH="arm" ;; \
        *) echo "unsupported architecture: ${TARGETARCH}" && exit 1 ;; \
    esac \
    && mkdir -p /opt/actions-runner \
    && curl -fsSL "https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/actions-runner-linux-${RUNNER_ARCH}-${RUNNER_VERSION}.tar.gz" \
        | tar -xz -C /opt/actions-runner \
    && rm -f /opt/actions-runner/bin/libcoreclrtraceptprovider.so


FROM debian:trixie-slim

ARG DEBIAN_FRONTEND=noninteractive

# runtime libraries for the .NET based runner, compilers for native modules,
# tools most workflows expect (including the GitHub CLI), and rpmbuild and bsdtar
# for electron-builder's rpm and pacman targets
RUN apt-get update \
    && apt-get upgrade -y \
    && apt-get install -y --no-install-recommends \
        build-essential ca-certificates curl gh git jq tini python3 python3-venv \
        libarchive-tools rpm \
        libicu76 libkrb5-3 libssl3t64 zlib1g \
    && rm -rf /var/lib/apt/lists/* /var/cache/apt/archives/* \
    && useradd --create-home --uid 1001 --user-group --shell /bin/bash runner \
    && find / -xdev -type f -perm /6000 -exec chmod a-s {} +

# node, npm, npx and the corepack shims for yarn and pnpm
COPY --from=download /opt/node /usr/local
RUN corepack enable \
    && node --version && npm --version

COPY --from=download /opt/actions-runner /opt/actions-runner

# runner binaries belong to root so jobs cannot modify them. The runner user may
# create its config and _work in the runner directory, and the sticky bit stops
# it from replacing or deleting the root owned files.
RUN chown -R root:root /opt/actions-runner \
    && chmod -R go-w /opt/actions-runner \
    && rm -f /opt/actions-runner/run-helper.sh \
    && chown root:runner /opt/actions-runner \
    && chmod 1775 /opt/actions-runner

COPY --chmod=0755 start.sh /usr/local/bin/start.sh

WORKDIR /opt/actions-runner

# start.sh starts as root to keep the access token away from jobs and drops
# to the "runner" user before configuring and starting the runner
ENTRYPOINT ["/usr/bin/tini", "-g", "--", "/usr/local/bin/start.sh"]
