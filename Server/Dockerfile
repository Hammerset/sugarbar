# syntax=docker/dockerfile:1
# The digest pins the compiler: cached dependency builds only link against the exact same one.
ARG SWIFT_IMAGE=swift:6.4-noble@sha256:2bc2056cd84d930f86b8a292858f7696b0e469e95d06cd74f4a542666dd32222
ARG DEPS_IMAGE=deps

FROM ${SWIFT_IMAGE} AS deps-build
WORKDIR /build
COPY Package.swift ./
COPY Server/Package.swift Server/Package.resolved Server/
RUN for d in Sources/SugarbarCore Sources/SugarbarUI Server/Sources/SugarbarServer Server/Tests/SugarbarServerTests; do \
      mkdir -p "$d" && touch "$d/Stub.swift"; done \
    && mkdir -p Server/Sources/sugarbar-server && touch Server/Sources/sugarbar-server/main.swift
WORKDIR /build/Server
RUN swift build -c release --product sugarbar-server --static-swift-stdlib \
    && rm -rf .build/repositories .build/out/Products/*/sugarbar-server \
    && tar --format=posix -cf /deps.tar .build

# A tarball because image layers keep only whole-second mtimes, which makes SwiftPM rebuild everything.
FROM scratch AS deps
COPY --from=deps-build /deps.tar /deps.tar

FROM ${DEPS_IMAGE} AS cached-deps

FROM ${SWIFT_IMAGE} AS build
WORKDIR /build
COPY Package.swift ./
COPY Sources ./Sources
COPY Tests ./Tests
WORKDIR /build/Server
COPY Server/Package.swift Server/Package.resolved ./
RUN --mount=type=bind,from=cached-deps,source=/deps.tar,target=/tmp/deps.tar tar -xf /tmp/deps.tar
COPY Server/Sources ./Sources
COPY Server/Tests ./Tests
RUN swift build -c release --product sugarbar-server --static-swift-stdlib \
    && cp "$(swift build -c release --show-bin-path)/sugarbar-server" /sugarbar-server

FROM ubuntu:noble
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates tzdata libcurl4 \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --system --uid 10001 --no-create-home sugarbar \
    && install -d -o sugarbar -g sugarbar -m 700 /var/lib/sugarbar
COPY --from=build /sugarbar-server /usr/local/bin/sugarbar-server
COPY Server/certs /etc/sugarbar/certs
USER sugarbar
ENV HOST=0.0.0.0 PORT=8080 GLOOKO_CREDENTIALS_FILE=/var/lib/sugarbar/glooko-credentials.json
EXPOSE 8080
ENTRYPOINT ["sugarbar-server"]
CMD ["serve"]
