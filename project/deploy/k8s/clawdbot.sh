#!/usr/bin/env bash
set -euo pipefail

# ===== CONFIG =====
REPO_URL="https://github.com/openclaw/openclaw.git"
REF="66e33abd7b3f898610347fc95a9dec7a34687ce4"                        # pin to tag/commit when stable
WORKDIR="${WORKDIR:-/srv/orion/src}"
REPO_DIR="${WORKDIR}/openclaw"
IMAGE_NAME="openclaw:local"       # image name referenced by 50-openclaw.yaml
NAMESPACE="${NAMESPACE:-${1:-llms}}"

RUN_UID="11001"
RUN_GID="11001"

# hostPath locations used by your k8s manifests
OPENCLAW_HOSTDIR="/srv/orion/openclaw"
OPENCODE_CFG="/srv/orion/opencode/config"
OPENCODE_WS="/srv/orion/opencode/workspace"

# secrets
OPENCLAW_SECRET_NAME="openclaw-secrets"

# containerd import namespace used by kubelet
CONTAINERD_NS="${CONTAINERD_NS:-k8s.io}"
# ==================

need_cmd() { command -v "$1" >/dev/null 2>&1; }

echo "[1/8] HostPath dirs + ownership (uid/gid ${RUN_UID}:${RUN_GID})"
mkdir -p "${OPENCLAW_HOSTDIR}" "${OPENCODE_CFG}" "${OPENCODE_WS}"
chown -R "${RUN_UID}:${RUN_GID}" "${OPENCLAW_HOSTDIR}" "/srv/orion/opencode"
chmod 750 "${OPENCLAW_HOSTDIR}" "/srv/orion/opencode"

echo "[2/8] Clone/update official OpenClaw repo"
mkdir -p "${WORKDIR}"
if [[ -d "${REPO_DIR}/.git" ]]; then
  git -C "${REPO_DIR}" fetch --all --tags
else
  git clone "${REPO_URL}" "${REPO_DIR}"
fi
git -C "${REPO_DIR}" checkout "${REF}"
git -C "${REPO_DIR}" pull --ff-only || true

echo "[3/8] Build OpenClaw image with Docker"
need_cmd docker || { echo "ERROR: docker not found"; exit 1; }

export OPENCLAW_CONTROL_UI_BASE_PATH=/openclaw/
docker build --build-arg OPENCLAW_CONTROL_UI_BASE_PATH=/openclaw/ -t "${IMAGE_NAME}" -f "${REPO_DIR}/Dockerfile" "${REPO_DIR}"

echo "[4/8] Port Docker-built image into containerd (namespace: ${CONTAINERD_NS})"
need_cmd ctr || { echo "ERROR: ctr (containerd) not found"; exit 1; }

# containerd socket requires root; keep it explicit
# This imports the Docker image tar stream into containerd image store.
docker save "${IMAGE_NAME}" | sudo ctr -n "${CONTAINERD_NS}" images import -

echo "[5/8] Verify image is visible to kubelet containerd store"
sudo ctr -n "${CONTAINERD_NS}" images ls | grep -F "${IMAGE_NAME}" >/dev/null \
  || { echo "ERROR: image not found in containerd namespace ${CONTAINERD_NS}"; exit 1; }

echo "[6/8] Ensure k8s namespace exists"
kubectl get ns "${NAMESPACE}" >/dev/null 2>&1 || kubectl create ns "${NAMESPACE}"

echo "[7/8] Ensure OpenClaw secrets exist (gateway_token)"
if ! kubectl -n "${NAMESPACE}" get secret "${OPENCLAW_SECRET_NAME}" >/dev/null 2>&1; then
  TOKEN="$(python3 - <<'PY'
import secrets
print(secrets.token_hex(32))
PY
)"
  kubectl -n "${NAMESPACE}" create secret generic "${OPENCLAW_SECRET_NAME}" \
    --from-literal=gateway_token="${TOKEN}"
fi


kubectl -n "${NAMESPACE}" delete secret smol-kitten-local-tls --ignore-not-found
kubectl -n "${NAMESPACE}" create secret tls smol-kitten-local-tls \
  --cert=/home/orion/smol-kitten.local.crt \
  --key=/home/orion/smol-kitten.local.key


echo "[8/8] Apply manifests + status"
kubectl apply -f 50-openclaw.yaml
kubectl apply -f 51-opencode.yaml
kubectl apply -f 52-llms-netpol-openclaw-opencode.yaml 2>/dev/null || true
kubectl apply -f  53-openclaw-egress-openai.yaml 2>/dev/null || true
kubectl apply -f 60-caddy-https.yaml
kubectl -n "${NAMESPACE}" get pods -o wide
kubectl -n "${NAMESPACE}" get svc -o wide
