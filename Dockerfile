# syntax=docker/dockerfile:1
#
# Agent image (the agent service in compose). An unprivileged container with Claude Code / Codex CLI and dev tools;
# it does not include dockerd (Docker is provided by the rootless sidecar. docs/docker.md).
# devcontainer features are not used; everything is baked in here.
#
# Built via compose (`dcc build`). ARGs come from build.args in compose:
#   USERNAME / USER_UID / USER_GID  ← DCC_USER / DCC_UID / DCC_GID
#   GO_VERSION                      ← DCC_GO_VERSION
# Stages: `base` (Debian packages, the container user), one stage per downloaded tool, and the final image, which
# installs the third-party apt packages and copies the tools in. BuildKit runs the stages in parallel, so a tool that
# does not need another one gets its own stage. A stage installs to the final path; the last section copies it.
# Versions of downloaded tools are pinned by an ARG right before each tool (never latest; the same Dockerfile gives the same versions).
# The `# renovate:` comment above each version tells Renovate where new releases come from; it opens the bump PRs
# (renovate.json, docs/architecture.md). Keep the comment directly above the ARG when adding a tool.
# Downloads are checked with sha256. Where the distributor publishes a checksum file (Go / yq / uv / Codex / Terraform) we check against it
# (same origin, so this detects corruption and substitution in transit); where not (duckdb / AWS CLI / Volta / d2 /
# Claude Code's install.sh) the sha256 is written in an ARG and checked. A `# sha256: <url>` comment above such an ARG
# lets `make sha256` (scripts/update-sha256.sh) recompute it after a bump; Renovate runs it in its PR. install.sh has
# none on purpose: it changes independently of the version, and a change should be read before it is trusted.
# Things installed via apt (Docker CLI / gh / Corretto, etc.) rely on apt's signature verification and are not version-pinned.
# Add personal tools in a local/Dockerfile that does `FROM dcc:base` instead of editing this file
# (docs/customization.md).

FROM debian:bookworm-slim AS base

ARG USERNAME=agent
ARG USER_UID=1000
ARG USER_GID=${USER_UID}

ENV DEBIAN_FRONTEND=noninteractive
ENV LANG=C.UTF-8
ENV LC_ALL=C.UTF-8
ENV DOCKER_BUILDKIT=1
ENV GOROOT=/usr/local/go
ENV GOPATH=/go
ENV PATH=/home/${USERNAME}/.local/bin:/usr/local/go/bin:/go/bin:$PATH

# APT lean config + base packages + container user
#
# Keep the image small by not installing recommends / suggests / doc / man / locale.
# No sudo. Steps that need root in the container (system gitconfig, etc.) go in lifecycle_hooks/postCreate-root.sh
# and dcc calls them with `compose exec --user root`. compose sets no-new-privileges and cap_drop ALL, so
# the agent's processes cannot become root (docs/boundaries.md).
# ~/.claude and ~/.codex are created and owned here. An empty named volume inherits this directory's owner and mode
# on first mount, so postCreate does not need to chown (root has no CAP_CHOWN).
RUN set -eux; \
    { \
      echo 'APT::Install-Recommends "false";'; \
      echo 'APT::Install-Suggests "false";'; \
      echo 'Acquire::Languages "none";'; \
    } > /etc/apt/apt.conf.d/99lean; \
    { \
      echo 'path-exclude=/usr/share/doc/*'; \
      echo 'path-exclude=/usr/share/man/*'; \
      echo 'path-exclude=/usr/share/info/*'; \
      echo 'path-exclude=/usr/share/lintian/*'; \
      echo 'path-exclude=/usr/share/linda/*'; \
      echo 'path-exclude=/usr/share/locale/*'; \
      echo 'path-include=/usr/share/locale/locale.alias'; \
    } > /etc/dpkg/dpkg.cfg.d/01_nodoc; \
    apt-get update; \
    apt-get install -y \
      apt-transport-https \
      ca-certificates \
      curl \
      g++ \
      gcc \
      git \
      git-lfs \
      gnupg \
      iproute2 \
      jq \
      less \
      libc6-dev \
      libffi-dev \
      make \
      net-tools \
      openssh-client \
      pigz \
      pinentry-curses \
      procps \
      python-is-python3 \
      python3 \
      python3-pip \
      python3-venv \
      rsync \
      strace \
      tree \
      unzip \
      wget \
      zip \
    ; \
    rm -rf /var/lib/apt/lists/* /var/cache/apt/* /tmp/* /var/tmp/*; \
    if ! getent group "${USERNAME}" >/dev/null 2>&1; then \
      groupadd --gid "${USER_GID}" "${USERNAME}"; \
    fi; \
    if ! id -u "${USERNAME}" >/dev/null 2>&1; then \
      useradd \
        --uid "${USER_UID}" \
        --gid "${USER_GID}" \
        --create-home \
        --shell /bin/bash \
        "${USERNAME}"; \
    fi; \
    install -d -m 0700 -o "${USERNAME}" -g "${USER_GID}" \
      "/home/${USERNAME}/.claude" "/home/${USERNAME}/.codex"

# Go compiler
FROM base AS go
# renovate: datasource=golang-version depName=go
ARG GO_VERSION=1.27.5
RUN set -eux; \
    arch="$(uname -m)"; \
    case "${arch}" in \
      x86_64)  goarch=amd64 ;; \
      aarch64) goarch=arm64 ;; \
      armv7l)  goarch=armv6l ;; \
      i686)    goarch=386 ;; \
      *) echo "Unsupported architecture: ${arch}"; exit 1 ;; \
    esac; \
    url="https://dl.google.com/go/go${GO_VERSION}.linux-${goarch}.tar.gz"; \
    curl -fsSL -o /tmp/go.tgz "${url}"; \
    echo "$(curl -fsSL "${url}.sha256")  /tmp/go.tgz" | sha256sum -c -; \
    tar -xz -C /usr/local -f /tmp/go.tgz; \
    rm -f /tmp/go.tgz; \
    mkdir -p /go/bin; \
    chown -R "${USERNAME}:${USERNAME}" /go

# Claude Code CLI (native install into the container user's home)
#
# Run install.sh as the container user and place it at ~/.local/bin/claude (the binary lives in ~/.local/share/claude).
# Claude Code's auto-update and `claude doctor` treat this location as the managed install, so putting it in
# /usr/local/bin as root produces the "~/.local/bin/claude missing or broken" warning.
# The version installed here is authoritative and is not a volume. `claude update` in postCreate updates it in the container layer
# (docs/claude-code.md). ~/.local/bin is on PATH via the ENV PATH above (resolvable from non-interactive shells too).
# install.sh is not run via `curl | bash`; its sha256 is checked, then it runs with CLAUDE_CODE_VERSION as the argument.
# install.sh itself verifies the binary against the checksum in the distributor's manifest. The sha256 changes when the
# distributor updates install.sh, so if the build fails, re-fetch it with `curl -fsSL https://claude.ai/install.sh | sha256sum` and review the diff.
FROM base AS claude-code
# renovate: datasource=npm depName=@anthropic-ai/claude-code
ARG CLAUDE_CODE_VERSION=2.1.355
ARG CLAUDE_INSTALL_SHA256=2c5506d110560bf618bbe88f678f2c2a0047c86a9c6585fc84976120b1de0b44
RUN set -eux; \
    curl -fsSL -o /tmp/claude-install.sh https://claude.ai/install.sh; \
    echo "${CLAUDE_INSTALL_SHA256}  /tmp/claude-install.sh" | sha256sum -c -; \
    chmod 0644 /tmp/claude-install.sh; \
    su - "${USERNAME}" -c "bash /tmp/claude-install.sh ${CLAUDE_CODE_VERSION}"; \
    rm -f /tmp/claude-install.sh; \
    chown -R "${USERNAME}:${USERNAME}" "/home/${USERNAME}/.local"; \
    test -x "/home/${USERNAME}/.local/bin/claude"

# yq (YAML/JSON/XML processor)
FROM base AS yq
# renovate: datasource=github-releases depName=mikefarah/yq
ARG YQ_VERSION=v4.55.1
RUN set -eux; \
    arch="$(uname -m)"; \
    case "${arch}" in \
      x86_64)  yqarch=amd64 ;; \
      aarch64) yqarch=arm64 ;; \
      *) echo "Unsupported architecture: ${arch}"; exit 1 ;; \
    esac; \
    base="https://github.com/mikefarah/yq/releases/download/${YQ_VERSION}"; \
    mkdir -p /tmp/yq; \
    cd /tmp/yq; \
    curl -fsSL -O "${base}/yq_linux_${yqarch}"; \
    curl -fsSL -O "${base}/checksums-bsd"; \
    grep -E "^SHA256 \(yq_linux_${yqarch}\) = " checksums-bsd | sha256sum -c -; \
    install -m 0755 "yq_linux_${yqarch}" /usr/local/bin/yq; \
    cd /; \
    rm -rf /tmp/yq

# duckdb CLI
#
# From 2.0 the CLI ships as duckdb-cli-linux-<arch>.tar.gz (the duckdb binary at the top), no longer as a zip.
FROM base AS duckdb
# renovate: datasource=github-releases depName=duckdb/duckdb
ARG DUCKDB_VERSION=v2.0.1
# sha256: https://github.com/duckdb/duckdb/releases/download/${DUCKDB_VERSION}/duckdb-cli-linux-amd64.tar.gz
ARG DUCKDB_SHA256_AMD64=b676268be4d39e4e41a904442c9796c9914e645cc085c7505f048f2c992b5eca
# sha256: https://github.com/duckdb/duckdb/releases/download/${DUCKDB_VERSION}/duckdb-cli-linux-arm64.tar.gz
ARG DUCKDB_SHA256_ARM64=84e37891fcc45c887e30220f51a4914995cd8174139e87f8efd311ac83c956a7
RUN set -eux; \
    arch="$(uname -m)"; \
    case "${arch}" in \
      x86_64)  ddbarch=amd64; sha="${DUCKDB_SHA256_AMD64}" ;; \
      aarch64) ddbarch=arm64; sha="${DUCKDB_SHA256_ARM64}" ;; \
      *) echo "Unsupported architecture: ${arch}"; exit 1 ;; \
    esac; \
    curl -fsSL "https://github.com/duckdb/duckdb/releases/download/${DUCKDB_VERSION}/duckdb-cli-linux-${ddbarch}.tar.gz" \
      -o /tmp/duckdb.tgz; \
    echo "${sha}  /tmp/duckdb.tgz" | sha256sum -c -; \
    tar -xz -C /usr/local/bin -f /tmp/duckdb.tgz duckdb; \
    chmod 0755 /usr/local/bin/duckdb; \
    rm -f /tmp/duckdb.tgz

# jsonnet / jsonnetfmt (go-jsonnet)
#
# Make it possible to run this repo's own `make generate / fmt / check` inside the container.
# go-jsonnet is built from source with the Go of the go stage. Only the binaries are copied, so the build cache stays out of the image.
# The same version is installed by both workflows (.github/workflows/), so generated files compare byte for byte.
FROM go AS jsonnet
# renovate: datasource=github-releases depName=google/go-jsonnet
ARG JSONNET_VERSION=v0.22.0
RUN set -eux; \
    GOBIN=/usr/local/bin go install \
      github.com/google/go-jsonnet/cmd/jsonnet@${JSONNET_VERSION} \
      github.com/google/go-jsonnet/cmd/jsonnetfmt@${JSONNET_VERSION}; \
    jsonnet --version; \
    jsonnetfmt --version

# AWS CLI v2
FROM base AS awscli
# renovate: datasource=github-tags depName=aws/aws-cli
ARG AWSCLI_VERSION=2.44.2
# sha256: https://awscli.amazonaws.com/awscli-exe-linux-x86_64-${AWSCLI_VERSION}.zip
ARG AWSCLI_SHA256_X86_64=42d4fca8d3bbab5de734bab00318ddda03d61a7f7dac6dfda7b683b704c1001d
# sha256: https://awscli.amazonaws.com/awscli-exe-linux-aarch64-${AWSCLI_VERSION}.zip
ARG AWSCLI_SHA256_AARCH64=cdd0573ef9b806a0509739f8bf4a500c6b754bfcebe72e3fe96c504e4634d56e
RUN set -eux; \
    arch="$(uname -m)"; \
    case "${arch}" in \
      x86_64)  awsarch=x86_64; sha="${AWSCLI_SHA256_X86_64}" ;; \
      aarch64) awsarch=aarch64; sha="${AWSCLI_SHA256_AARCH64}" ;; \
      *) echo "Unsupported architecture: ${arch}"; exit 1 ;; \
    esac; \
    curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-${awsarch}-${AWSCLI_VERSION}.zip" \
      -o /tmp/awscliv2.zip; \
    echo "${sha}  /tmp/awscliv2.zip" | sha256sum -c -; \
    unzip -q /tmp/awscliv2.zip -d /tmp; \
    /tmp/aws/install; \
    rm -rf /tmp/awscliv2.zip /tmp/aws; \
    aws --version

# uv / uvx (Python package & project manager)
FROM base AS uv
# renovate: datasource=github-releases depName=astral-sh/uv
ARG UV_VERSION=0.13.15
RUN set -eux; \
    arch="$(uname -m)"; \
    case "${arch}" in \
      x86_64)  uvarch=x86_64 ;; \
      aarch64) uvarch=aarch64 ;; \
      *) echo "Unsupported architecture: ${arch}"; exit 1 ;; \
    esac; \
    base="https://github.com/astral-sh/uv/releases/download/${UV_VERSION}"; \
    tgz="uv-${uvarch}-unknown-linux-gnu.tar.gz"; \
    mkdir -p /tmp/uv; \
    cd /tmp/uv; \
    curl -fsSL -O "${base}/${tgz}"; \
    curl -fsSL -O "${base}/${tgz}.sha256"; \
    sha256sum -c "${tgz}.sha256"; \
    tar -xz --strip-components=1 -C /usr/local/bin -f "${tgz}"; \
    cd /; \
    rm -rf /tmp/uv; \
    chmod 0755 /usr/local/bin/uv /usr/local/bin/uvx; \
    uv --version

# Codex CLI (standalone package; no Node needed)
#
# codex-package-* bundles codex-resources/bwrap and codex-path/rg in addition to bin/codex (the single-binary
# tarball does not). The official install.sh is not used: it rewrites the shell profile and puts the binary under CODEX_HOME (~/.codex),
# and ~/.codex is a volume / host bind, so putting the binary there diverges for the same reason the claude binary
# is not a volume. The version extracted to /opt/codex is authoritative; to update, bump CODEX_VERSION and rebuild.
# Verified with codex-package_SHA256SUMS from the same release (even with --ignore-missing, it fails if nothing was verified).
# The versioning regex skips pre-release tags (rust-v<x.y.z>-alpha.N).
FROM base AS codex
# renovate: datasource=github-releases depName=openai/codex versioning=regex:^rust-v(?<major>\d+)\.(?<minor>\d+)\.(?<patch>\d+)$
ARG CODEX_VERSION=rust-v0.177.4
RUN set -eux; \
    arch="$(uname -m)"; \
    case "${arch}" in \
      x86_64)  codextarget=x86_64-unknown-linux-musl ;; \
      aarch64) codextarget=aarch64-unknown-linux-musl ;; \
      *) echo "Unsupported architecture: ${arch}"; exit 1 ;; \
    esac; \
    base="https://github.com/openai/codex/releases/download/${CODEX_VERSION}"; \
    mkdir -p /tmp/codex /opt/codex; \
    cd /tmp/codex; \
    curl -fsSL -O "${base}/codex-package-${codextarget}.tar.gz"; \
    curl -fsSL -O "${base}/codex-package_SHA256SUMS"; \
    sha256sum -c --ignore-missing codex-package_SHA256SUMS; \
    tar -xzf "codex-package-${codextarget}.tar.gz" -C /opt/codex; \
    ln -s /opt/codex/bin/codex /usr/local/bin/codex; \
    cd /; \
    rm -rf /tmp/codex; \
    codex --version

# Volta + Node.js (the default node is a pinned LTS version)
#
# Volta is installed into ~/.volta as the container user. Adding / switching versions (`volta install node@<ver>`) and
# npm global installs work without root. The installer (volta-install.sh) is not used; the release tarball is checked with sha256
# and extracted to ~/.volta/bin (that is all the installer does; the shell profile rewrite was already disabled
# with --skip-setup). PATH is set via ENV (shims resolve from non-interactive shells too). In projects that pin a version
# with volta.node in package.json, the shim follows that. The aarch64 archive name is `linux-arm`.
FROM base AS node
# renovate: datasource=github-releases depName=volta-cli/volta extractVersion=^v(?<version>.+)$
ARG VOLTA_VERSION=2.0.2
# sha256: https://github.com/volta-cli/volta/releases/download/v${VOLTA_VERSION}/volta-${VOLTA_VERSION}-linux.tar.gz
ARG VOLTA_SHA256_X86_64=6cec054c911fb925b629a09455775af6e95dc0f5694a4c28b63979ab9ef18037
# sha256: https://github.com/volta-cli/volta/releases/download/v${VOLTA_VERSION}/volta-${VOLTA_VERSION}-linux-arm.tar.gz
ARG VOLTA_SHA256_AARCH64=1eb92f8b711753aa576352b2e580b2f3fdadeab8664929ca1da3d0de65448517
# renovate: datasource=node-version depName=node versioning=node
ARG NODE_VERSION=26.15.0
ENV VOLTA_HOME=/home/${USERNAME}/.volta
ENV PATH=${VOLTA_HOME}/bin:$PATH
RUN set -eux; \
    arch="$(uname -m)"; \
    case "${arch}" in \
      x86_64)  voltaos=linux; sha="${VOLTA_SHA256_X86_64}" ;; \
      aarch64) voltaos=linux-arm; sha="${VOLTA_SHA256_AARCH64}" ;; \
      *) echo "Unsupported architecture: ${arch}"; exit 1 ;; \
    esac; \
    curl -fsSL "https://github.com/volta-cli/volta/releases/download/v${VOLTA_VERSION}/volta-${VOLTA_VERSION}-${voltaos}.tar.gz" \
      -o /tmp/volta.tgz; \
    echo "${sha}  /tmp/volta.tgz" | sha256sum -c -; \
    install -d -o "${USERNAME}" -g "${USER_GID}" "${VOLTA_HOME}" "${VOLTA_HOME}/bin"; \
    tar -xz -C "${VOLTA_HOME}/bin" -f /tmp/volta.tgz; \
    chown -R "${USERNAME}:${USER_GID}" "${VOLTA_HOME}"; \
    rm -f /tmp/volta.tgz; \
    su - "${USERNAME}" -c "VOLTA_HOME=${VOLTA_HOME} PATH=${VOLTA_HOME}/bin:\$PATH volta install node@${NODE_VERSION}"; \
    test -x "${VOLTA_HOME}/bin/node"; \
    node --version; \
    npm --version

# D2 (CLI for the diagram description language)
#
# Use the distributed binary instead of building from source (keeps the bundled layout engines identical to the release).
FROM base AS d2
# renovate: datasource=github-releases depName=terrastruct/d2
ARG D2_VERSION=v0.11.0
# sha256: https://github.com/terrastruct/d2/releases/download/${D2_VERSION}/d2-${D2_VERSION}-linux-amd64.tar.gz
ARG D2_SHA256_AMD64=ea30b3d25ff70632f54f57d53970c8e782d50ae5448f3328897feea1fc280460
# sha256: https://github.com/terrastruct/d2/releases/download/${D2_VERSION}/d2-${D2_VERSION}-linux-arm64.tar.gz
ARG D2_SHA256_ARM64=8720aed8dde8b69508fb6d4dd860db1788bf22732cd2e08c127c1e7cdff59d8e
RUN set -eux; \
    arch="$(uname -m)"; \
    case "${arch}" in \
      x86_64)  d2arch=amd64; sha="${D2_SHA256_AMD64}" ;; \
      aarch64) d2arch=arm64; sha="${D2_SHA256_ARM64}" ;; \
      *) echo "Unsupported architecture: ${arch}"; exit 1 ;; \
    esac; \
    curl -fsSL "https://github.com/terrastruct/d2/releases/download/${D2_VERSION}/d2-${D2_VERSION}-linux-${d2arch}.tar.gz" \
      -o /tmp/d2.tgz; \
    echo "${sha}  /tmp/d2.tgz" | sha256sum -c -; \
    tar -xz -C /tmp -f /tmp/d2.tgz; \
    install -m 0755 "/tmp/d2-${D2_VERSION}/bin/d2" /usr/local/bin/d2; \
    rm -rf "/tmp/d2-${D2_VERSION}" /tmp/d2.tgz; \
    d2 --version

# Terraform CLI
#
# The release zip from releases.hashicorp.com, verified with terraform_<ver>_SHA256SUMS from the same release.
# With the aws module it picks up the sidecar's credentials endpoint by itself (docs/aws.md).
FROM base AS terraform
# renovate: datasource=github-releases depName=hashicorp/terraform extractVersion=^v(?<version>.+)$
ARG TERRAFORM_VERSION=1.17.3
RUN set -eux; \
    arch="$(uname -m)"; \
    case "${arch}" in \
      x86_64)  tfarch=amd64 ;; \
      aarch64) tfarch=arm64 ;; \
      *) echo "Unsupported architecture: ${arch}"; exit 1 ;; \
    esac; \
    base="https://releases.hashicorp.com/terraform/${TERRAFORM_VERSION}"; \
    zip="terraform_${TERRAFORM_VERSION}_linux_${tfarch}.zip"; \
    mkdir -p /tmp/terraform; \
    cd /tmp/terraform; \
    curl -fsSL -O "${base}/${zip}"; \
    curl -fsSL -O "${base}/terraform_${TERRAFORM_VERSION}_SHA256SUMS"; \
    grep -E "  ${zip}\$" "terraform_${TERRAFORM_VERSION}_SHA256SUMS" | sha256sum -c -; \
    unzip -q "${zip}" terraform; \
    install -m 0755 terraform /usr/local/bin/terraform; \
    cd /; \
    rm -rf /tmp/terraform; \
    terraform version

# The image itself
#
# Everything below runs on top of base while the stages above download.
FROM base

# Packages from apt: Docker CLI (+ buildx / compose plugin), GitHub CLI, Java, and what headless Chromium needs
#
# One RUN for all of them: apt runs one at a time anyway, and a single update / install is faster than four.
#
# Docker: dockerd does not run in this image. The compose sidecar (docker:dind-rootless) provides it with TLS on
# tcp/2376, and the agent container connects via the DOCKER_HOST / DOCKER_TLS_VERIFY / DOCKER_CERT_PATH env vars.
#
# Java: Amazon Corretto 21 LTS, for JVM-based tools such as TLC / Apalache.
#
# Chromium (shared libraries and fonts):
# The browser itself is not installed. Playwright and similar fetch a matching build per library version into ~/.cache,
# so baking one into the image would mismatch versions. Only the shared libraries that need root are installed up front (`playwright install-deps
# chromium`'s list for Debian 12, minus xvfb).
# Fonts affect rendering (glyph widths and overlaps). CJK is installed so Japanese does not render as tofu.
RUN set -eux; \
    curl -fsSL https://download.docker.com/linux/debian/gpg \
      | gpg --dearmor -o /usr/share/keyrings/docker-archive-keyring.gpg; \
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/docker-archive-keyring.gpg] \
      https://download.docker.com/linux/debian bookworm stable" \
      > /etc/apt/sources.list.d/docker.list; \
    curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
      -o /usr/share/keyrings/githubcli-archive-keyring.gpg; \
    chmod go+r /usr/share/keyrings/githubcli-archive-keyring.gpg; \
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] \
      https://cli.github.com/packages stable main" \
      > /etc/apt/sources.list.d/github-cli.list; \
    curl -fsSL https://apt.corretto.aws/corretto.key \
      | gpg --dearmor -o /usr/share/keyrings/corretto-keyring.gpg; \
    echo "deb [signed-by=/usr/share/keyrings/corretto-keyring.gpg] https://apt.corretto.aws stable main" \
      > /etc/apt/sources.list.d/corretto.list; \
    apt-get update; \
    apt-get install -y \
      docker-buildx-plugin \
      docker-ce-cli \
      docker-compose-plugin \
      fontconfig \
      fonts-liberation \
      fonts-noto-cjk \
      fonts-noto-color-emoji \
      gh \
      java-21-amazon-corretto-jdk \
      libasound2 \
      libatk-bridge2.0-0 \
      libatk1.0-0 \
      libatspi2.0-0 \
      libcairo2 \
      libcups2 \
      libdbus-1-3 \
      libdrm2 \
      libfontconfig1 \
      libfreetype6 \
      libgbm1 \
      libglib2.0-0 \
      libnspr4 \
      libnss3 \
      libpango-1.0-0 \
      libx11-6 \
      libxcb1 \
      libxcomposite1 \
      libxdamage1 \
      libxext6 \
      libxfixes3 \
      libxkbcommon0 \
      libxrandr2 \
    ; \
    rm -rf /var/lib/apt/lists/* /var/cache/apt/* /tmp/* /var/tmp/*; \
    fc-cache -f; \
    java -version

# The tools, from their stages. COPY --from keeps owner and mode, except that the target directory itself is created as
# root: what the container user writes to (go install, volta install, claude update) needs --chown. /usr/local/bin of a
# stage holds only its own tool (aws and codex are symlinks into the directory next to them)
COPY --from=go /usr/local/go /usr/local/go
COPY --from=go --chown=${USERNAME}:${USER_GID} /go /go
COPY --from=awscli /usr/local/aws-cli /usr/local/aws-cli
COPY --from=awscli /usr/local/bin/ /usr/local/bin/
COPY --from=codex /opt/codex /opt/codex
COPY --from=codex /usr/local/bin/ /usr/local/bin/
COPY --from=claude-code --chown=${USERNAME}:${USER_GID} /home/${USERNAME}/.local /home/${USERNAME}/.local
# Written by the installer (installMethod: native); without the claude module the container starts from it
COPY --from=claude-code --chown=${USERNAME}:${USER_GID} /home/${USERNAME}/.claude.json /home/${USERNAME}/.claude.json
COPY --from=node --chown=${USERNAME}:${USER_GID} /home/${USERNAME}/.volta /home/${USERNAME}/.volta
COPY --from=yq /usr/local/bin/ /usr/local/bin/
COPY --from=duckdb /usr/local/bin/ /usr/local/bin/
COPY --from=jsonnet /usr/local/bin/ /usr/local/bin/
COPY --from=uv /usr/local/bin/ /usr/local/bin/
COPY --from=d2 /usr/local/bin/ /usr/local/bin/
COPY --from=terraform /usr/local/bin/ /usr/local/bin/
ENV VOLTA_HOME=/home/${USERNAME}/.volta
ENV PATH=${VOLTA_HOME}/bin:$PATH

# where the credential modules plug into the image
#
# The modules bind directories of the repository (not single files, which would go stale when git or an editor
# replaces them; docs/boundaries.md). Without a module the directory is absent and both hooks are no-ops:
#   /usr/local/lib/dcc/gh  gh module: its gh wrapper must win over /usr/bin/gh, so the directory goes first on PATH
#   /etc/ssh/dcc           ssh module: github.conf (+ known_hosts it points at), included from ssh_config.d
ENV PATH=/usr/local/lib/dcc/gh:$PATH
RUN echo 'Include /etc/ssh/dcc/*.conf' >/etc/ssh/ssh_config.d/dcc.conf

USER ${USERNAME}
WORKDIR /workspaces
