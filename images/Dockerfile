# Builds the images in ./flake.nix with Nix, and keeps only the result.
#   IMAGE  the package to build
#   STORE  where its Nix paths go: /nix/store, or /system/nix/store when /nix is
#          a volume that the image fills at start (devbox/init.sh)
FROM nixos/nix:2.35.6@sha256:b49cb33f3a7e5cf3933ad8774529de0e3807ec5cf54987aa7ccdfb49f2fc55ed AS build
ARG IMAGE STORE=/nix/store
WORKDIR /src
COPY . .
# The cache keeps what Nix downloaded and built from one build to the next:
# /nix itself starts over whenever a file here changes.
RUN --mount=type=cache,id=nix,target=/root/.cache,sharing=locked \
    export NIX_CONFIG="extra-experimental-features = nix-command flakes" cache="file:///root/.cache/nix-binary" \
 && nix --option filter-syscalls false --option extra-substituters "$cache?trusted=1&priority=10" \
      build --no-update-lock-file --out-link /result ".#$IMAGE" \
 && nix copy --all --to "$cache?compression=zstd&parallel-compression=true" \
 && mkdir -p "/image$STORE" /empty \
 && nix-store --query --requisites /result | xargs cp -a -t "/image$STORE" \
 && cp -dR /result/. /image/

FROM scratch
COPY --from=build --chown=1000:1000 /empty /nix
COPY --from=build --chown=1000:1000 /empty /home/vscode
COPY --from=build --chown=1000:1000 /empty /workspaces
COPY --from=build --chown=1000:1000 /image /
USER 1000:1000
CMD ["/busybox", "sh", "/init"]
