# Ephemeral opencode "machines" worker image — v1 (manual, no lib.sh wiring).
#
# provision.sh rebuilds on worker-source fingerprint changes; the image persists otherwise. Containers
# run --rm (no volumes, no mounts): the only state is the identity seed,
# injected via stdin at run time — it never enters the image.
#
# Build context MUST be setup/opencode/ (machine-worker.mjs lives there,
# one level up from this file):
#
#   cd setup/opencode
#   podman build -t oc-worker-base:latest -f container-worker/Dockerfile .
#
# Run (seed on stdin, home identity via env — see docs/opencode-machines.md
# "cashew-ctr"):
#
#   podman run -di --rm --name oc-worker-<name> \
#     -e HOME_URL=ws://192.168.0.2:4096/api/experimental/machine/link \
#     -e HOME_KEY=<home ed25519 pub, base64url> \
#     oc-worker-base < <seed-file>
#
# Runtime: node >= 22 (global WebSocket) — machine-worker.mjs needs nothing
# else (node:crypto/fs + a WebSocket global).
FROM node:22-slim

WORKDIR /worker

COPY machine-worker.mjs /worker/machine-worker.mjs
COPY container-worker/entrypoint.sh /worker/entrypoint.sh

RUN chmod 755 /worker/entrypoint.sh

ENTRYPOINT ["/worker/entrypoint.sh"]