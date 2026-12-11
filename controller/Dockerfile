# Unraid 8 controller image for the ci-runner-farm Core plugin.
#
# The Core plugin declares this image as a container workload with the
# docker_session_broker runtime-ownership grant. The controller runs the same
# portable engine (runner-farm.sh) that the Unraid 7 package runs, and creates
# the runner containers as children labelled with
# net.unraid.plugin.workload.parent. See controller/README.md.
FROM golang:1.26.12-bookworm@sha256:3b99e9aac875be108f84977411858dff8155b1ee26f154a4c025139f7b3353ff AS auth
WORKDIR /src
COPY go.mod go.sum ./
COPY cmd ./cmd
COPY internal ./internal
COPY pkg ./pkg
RUN CGO_ENABLED=0 GOOS=linux GOARCH=amd64 \
    go build -trimpath -buildvcs=false -ldflags='-s -w -buildid=' \
      -o /out/ci-runner-auth ./cmd/ci-runner-auth

FROM docker:29-cli@sha256:f65e9c50deb9606383e317aabf6ea5336a5e81721ff038de7ec988b998a6336c AS docker-cli

# php-cli, sqlite3 and psmisc (fuser) are for the engine's pnpm store recovery
# checks (pnpm-recovery.sh); the Unraid 7 host provides them.
FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0
RUN apt-get update \
 && apt-get install --yes --no-install-recommends \
      bash ca-certificates coreutils curl findutils gawk grep iproute2 iptables \
      perl php-cli procps psmisc sed sqlite3 tini util-linux \
 && rm -rf /var/lib/apt/lists/*
COPY --from=docker-cli /usr/local/bin/docker /usr/local/libexec/ci-runner-farm/docker
# buildx makes `docker build` use the daemon's BuildKit. Without it the CLI
# falls back to the legacy builder, which runs each RUN step in a container
# the docker wrapper cannot label for Core.
COPY --from=docker-cli /usr/local/libexec/docker/cli-plugins/docker-buildx /usr/local/libexec/docker/cli-plugins/docker-buildx
COPY controller/docker-wrapper.sh /usr/local/bin/docker
COPY src/usr/local/emhttp/plugins/ci-runner-farm/include /usr/local/emhttp/plugins/ci-runner-farm/include
COPY src/usr/local/emhttp/plugins/ci-runner-farm/default.cfg \
     src/usr/local/emhttp/plugins/ci-runner-farm/default.Dockerfile \
     src/usr/local/emhttp/plugins/ci-runner-farm/default.github.Dockerfile \
     src/usr/local/emhttp/plugins/ci-runner-farm/default.gitlab.Dockerfile \
     /usr/local/emhttp/plugins/ci-runner-farm/
COPY --from=auth /out/ci-runner-auth /usr/local/emhttp/plugins/ci-runner-farm/bin/ci-runner-auth
COPY controller/entrypoint.sh /usr/local/bin/ci-runner-farm-controller
RUN chmod 0755 /usr/local/bin/ci-runner-farm-controller /usr/local/bin/docker \
      /usr/local/emhttp/plugins/ci-runner-farm/include/*.sh \
      /usr/local/emhttp/plugins/ci-runner-farm/include/providers/*.sh \
      /usr/local/emhttp/plugins/ci-runner-farm/bin/ci-runner-auth
# -s: the broker shares the host PID namespace, so tini is not PID 1.
ENTRYPOINT ["/usr/bin/tini", "-s", "--", "/usr/local/bin/ci-runner-farm-controller"]
