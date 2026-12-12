#!/usr/bin/env bash
# Mount the process image (Dockerfile target `process`) as a Kubernetes image volume in an ephemeral
# kind cluster and read every file back through the mount — the way agent worker pods consume it
# (homelab agents/agent-session.sh: `volumes[].image: {reference, pullPolicy}`, mounted read-only
# at /mnt/snippets, so the files sit at /mnt/snippets/process/...).
#
# The rootfs diff in docker-publish.yml (job `process`) proves the tar listing; only this proves the
# kubelet + containerd accept the image as a volume source and that a non-root container can read
# every file as mounted, with the bytes of the source tree and VERSION == the pyproject version.
#
# Same command locally and in CI (process-mount.yml):  scripts/kind-imagevolume-test.sh
# Needs: docker, kind (KIND, default `kind` on PATH), python3 >= 3.11. No kubectl: the node's own
# kubectl is used, so client and server never skew.
# Knobs: KEEP=1 keeps the cluster for poking; KIND_NODE_IMAGE overrides the node image;
#        EXPECT_VERSION overrides the expected VERSION (default: pyproject's);
#        REGISTRY_MIRROR_DOCKER_IO=http://host:port points the node's docker.io pulls at a mirror.
#
# ImageVolume: alpha 1.31, beta (off by default) 1.33, beta on by default 1.35, GA and locked on in
# 1.36 (gate removed in 1.39). containerd needs >= 2.1 for image volumes; kind v0.33.0 node images
# ship containerd v2.3.4. The node image is the homelab fleet's minor (1.36, tofu/variables.tf
# `kubernetes_version`) — at or ahead of prod, never behind. A node image older than 1.35 gets
# `featureGates: {ImageVolume: true}`; 1.36+ must NOT set it once the gate is removed (1.39), so
# the gate is never written there.
#
# kind pattern (homelab docs/patterns/kind-ci.md): run-scoped cluster name, stale own-prefix sweep
# with `docker rm -f -v`, teardown trap.
set -euo pipefail

cd "$(dirname "$0")/.."

KIND="${KIND:-kind}"
# kind v0.33.0's pre-built 1.36 node image — the digest is from the release notes; tag alone is not
# enough (kind: "You *must* use the @sha256 digest").
KIND_NODE_IMAGE="${KIND_NODE_IMAGE:-kindest/node:v1.36.4@sha256:099e049362a1526b2db71494e1947aae99bd16290d7c895f2b7ea312e3cbfaed}"
# The reader container: any shell with cat/find/sha256sum. busybox 1.38.0, pinned by index digest.
READER_IMAGE="busybox:1.38.0@sha256:a46257e06c82ad85242d0d38077d0a52d9896389ca60a1a59d3463db586e5fa4"

PREFIX="abs-iv-"
RUN_TAG="${GITHUB_RUN_ID:-$$}${GITHUB_RUN_ATTEMPT:+-$GITHUB_RUN_ATTEMPT}"
CLUSTER="${PREFIX}${RUN_TAG}"
NODE="${CLUSTER}-control-plane"
# The prod repository name with a run-scoped tag that is never pushed: with pullPolicy Never the
# kubelet can only mount the image this run loaded, never something pulled from ghcr.
IMAGE="ghcr.io/teststuffstash/allure-behavior-snippets-process:ci-${RUN_TAG}"
MOUNT=/mnt/snippets
WORK="$(mktemp -d)"

log() { printf '\n== %s\n' "$*"; }

cleanup() {
  rc=$?
  if [ "${KEEP:-0}" = 1 ]; then
    echo "KEEP=1: cluster ${CLUSTER} left running (kind delete cluster --name ${CLUSTER})"
  else
    "$KIND" delete cluster --name "$CLUSTER" >/dev/null 2>&1 || true
    docker image rm "$IMAGE" >/dev/null 2>&1 || true
  fi
  rm -rf "$WORK"
  exit "$rc"
}
trap cleanup EXIT

k() { docker exec -i "$NODE" kubectl --kubeconfig=/etc/kubernetes/admin.conf "$@"; }

# --- 1. sweep stale clusters of THIS prefix (cancelled runs skip the trap); never a live one -----
log "sweep stale ${PREFIX}* containers (> 3h old)"
now=$(date +%s)
docker ps -a --filter "name=^${PREFIX}" --format '{{.Names}}' | while read -r c; do
  created=$(docker inspect -f '{{.Created}}' "$c" 2>/dev/null) || continue
  age=$(( now - $(date -d "$created" +%s) ))
  if [ "$age" -gt 10800 ]; then
    echo "removing stale $c (age ${age}s)"
    docker rm -f -v "$c" >/dev/null || true
  fi
done

# --- 2. build the process image (retry the build — registry HEADs flake; never the cluster) ------
log "build ${IMAGE} (target process)"
for attempt in 1 2 3; do
  if docker build --target process -t "$IMAGE" .; then break; fi
  [ "$attempt" = 3 ] && { echo "docker build failed 3 times" >&2; exit 1; }
  sleep $(( attempt * 10 ))
done

# --- 3. the expectation, from the source tree -----------------------------------------------------
EXPECT_VERSION="${EXPECT_VERSION:-$(python3 -c 'import tomllib; print(tomllib.load(open("pyproject.toml", "rb"))["tool"]["poetry"]["version"])')}"
( cd allure_behavior_snippets && find process -type f | LC_ALL=C sort | xargs sha256sum ) > "$WORK/expected.txt"
printf '%s\n' "$EXPECT_VERSION" > "$WORK/VERSION"
( cd "$WORK" && sha256sum VERSION | sed 's#  VERSION#  process/VERSION#' ) >> "$WORK/expected.txt"
LC_ALL=C sort -k2 -o "$WORK/expected.txt" "$WORK/expected.txt"

# --- 4. the cluster -------------------------------------------------------------------------------
minor=$(printf '%s' "$KIND_NODE_IMAGE" | sed -n 's#.*:v1\.\([0-9]*\)\..*#\1#p')
{
  echo "kind: Cluster"
  echo "apiVersion: kind.x-k8s.io/v1alpha4"
  if [ -n "$minor" ] && [ "$minor" -lt 35 ]; then
    echo "featureGates:"
    echo "  ImageVolume: true"
  fi
  echo "nodes:"
  echo "  - role: control-plane"
} > "$WORK/kind.yaml"
log "create ${CLUSTER} on ${KIND_NODE_IMAGE}"
cat "$WORK/kind.yaml"
"$KIND" create cluster --name "$CLUSTER" --image "$KIND_NODE_IMAGE" --config "$WORK/kind.yaml" --wait 120s

if [ -n "${REGISTRY_MIRROR_DOCKER_IO:-}" ]; then
  docker exec "$NODE" sh -c "mkdir -p /etc/containerd/certs.d/docker.io && printf '%s\n' \
    'server = \"https://registry-1.docker.io\"' '[host.\"${REGISTRY_MIRROR_DOCKER_IO}\"]' \
    '  capabilities = [\"pull\", \"resolve\"]' > /etc/containerd/certs.d/docker.io/hosts.toml"
fi

docker exec "$NODE" sh -c 'kubelet --version; containerd --version'

log "load ${IMAGE} into the node"
"$KIND" load docker-image --name "$CLUSTER" "$IMAGE"

# --- 5. the pod: mount it the way agent-session.sh does, read it as a non-root user ---------------
log "run the reader pod"
k apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: process-reader
spec:
  restartPolicy: Never
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
  containers:
    - name: reader
      image: ${READER_IMAGE}
      imagePullPolicy: IfNotPresent
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: { drop: [ALL] }
      command: ["sh", "-c"]
      args:
        - |
          set -eo pipefail
          cd ${MOUNT}
          v=\$(cat process/VERSION)
          echo "VERSION=\$v"
          # cat each file first: an unreadable file fails here with its name, before sha256sum
          find process -type f | LC_ALL=C sort | while read -r f; do cat "\$f" > /dev/null; done
          find process -type f | LC_ALL=C sort | xargs sha256sum | sed 's/^/SUM /'
          # the mount is read-only, as in prod
          if touch process/.w 2>/dev/null; then echo "mount is writable" >&2; exit 1; fi
          echo READER-DONE
      volumeMounts:
        - { name: process, mountPath: ${MOUNT}, readOnly: true }
  volumes:
    - name: process
      image: { reference: "${IMAGE}", pullPolicy: Never }
EOF

phase=""
for _ in $(seq 1 90); do
  phase=$(k get pod process-reader -o jsonpath='{.status.phase}')
  case "$phase" in Succeeded|Failed) break;; esac
  sleep 2
done
echo "pod phase: ${phase:-<none>}"
if [ "$phase" != Succeeded ]; then
  k describe pod process-reader || true
  k logs process-reader 2>/dev/null || true
  echo "FAIL: the reader pod did not succeed — the image is not mountable or not readable as an image volume" >&2
  exit 1
fi

# --- 6. assert ------------------------------------------------------------------------------------
k logs process-reader > "$WORK/pod.log"
cat "$WORK/pod.log"
grep -qx READER-DONE "$WORK/pod.log" || { echo "FAIL: reader did not finish" >&2; exit 1; }
got_version=$(sed -n 's/^VERSION=//p' "$WORK/pod.log")
sed -n 's/^SUM //p' "$WORK/pod.log" | LC_ALL=C sort -k2 > "$WORK/actual.txt"

log "assert"
echo "VERSION at the mount: ${got_version}   expected (pyproject): ${EXPECT_VERSION}"
fail=0
[ "$got_version" = "$EXPECT_VERSION" ] || { echo "FAIL: VERSION mismatch" >&2; fail=1; }
if ! diff -u "$WORK/expected.txt" "$WORK/actual.txt"; then
  echo "FAIL: files at ${MOUNT}/process differ from allure_behavior_snippets/process/ (+ VERSION)" >&2
  fail=1
fi
[ "$fail" = 0 ] || exit 1
echo "OK: $(wc -l < "$WORK/actual.txt") files readable at ${MOUNT}/process, byte-identical to the source, VERSION ${got_version}"
