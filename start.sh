#!/usr/bin/env bash
set -euo pipefail

# Brings up the llms2 stack in a single-node lab cluster.
#
# What it does:
# - Ensures hostPath directories exist (for static PVs)
# - Creates required Kubernetes Secrets (unless using External Secrets)
# - Installs/upgrades the Helm release with the right values
# - Prints status and useful logs (searxng)

die() {
  echo "ERROR: $*" >&2
  exit 1
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"
}

need_file() {
  [[ -f "$1" ]] || die "Missing required file: $1"
}

ns_exists() {
  kubectl get namespace "$1" >/dev/null 2>&1
}

create_or_update_secret_from_file() {
  local ns="$1" name="$2" key="$3" file="$4"
  kubectl -n "$ns" create secret generic "$name" \
    --from-file="${key}=${file}" \
    --dry-run=client -o yaml \
  | kubectl apply -f -
}

create_or_update_secret_literal() {
  local ns="$1" name="$2" key="$3" value="$4"
  kubectl -n "$ns" create secret generic "$name" \
    --from-literal="${key}=${value}" \
    --dry-run=client -o yaml \
  | kubectl apply -f -
}

ensure_hostpath_dir() {
  local path="$1" uid_gid="$2"

  if [[ -d "$path" ]]; then
    return 0
  fi

  if [[ "$(id -u)" -eq 0 ]]; then
    mkdir -p "$path"
    chown -R "$uid_gid" "$(dirname "$path")"
    return 0
  fi

  if command -v sudo >/dev/null 2>&1; then
    sudo mkdir -p "$path"
    sudo chown -R "$uid_gid" "$(dirname "$path")"
    return 0
  fi

  die "HostPath directory '$path' is missing and sudo is not available. Create it manually."
}

rollout_restart_if_present() {
  local ns="$1" kind="$2" name="$3"
  if kubectl -n "$ns" get "$kind" "$name" >/dev/null 2>&1; then
    kubectl -n "$ns" rollout restart "$kind" "$name"
  fi
}

need_cmd kubectl
need_cmd helm

RELEASE_NAME="${RELEASE_NAME:-llms2}"
NAMESPACE="${NAMESPACE:-llms2}"
CHART_DIR="${CHART_DIR:-./project/deploy/helm/llms}"

# Storage: hostPath base (single node)
HOST_BASE="${HOST_BASE:-/srv/orion/llms2}"
CODER_MODELS_DIR="${CODER_MODELS_DIR:-${HOST_BASE}/coder-models}"
LDR_DATA_DIR="${LDR_DATA_DIR:-${HOST_BASE}/local-deep-research-data}"

CODER_MODELS_SIZE="${CODER_MODELS_SIZE:-200Gi}"
LDR_DATA_SIZE="${LDR_DATA_SIZE:-50Gi}"

# These match the chart's default fsGroup usage.
VOLUME_UID_GID="${VOLUME_UID_GID:-11001:11001}"

# Secrets
USE_EXTERNAL_SECRETS="${USE_EXTERNAL_SECRETS:-0}"

PR_AGENT_SECRETS_TOML="${PR_AGENT_SECRETS_TOML:-./.secrets.toml}"
LDR_API_KEY="${LDR_API_KEY:-}"

EXTERNAL_SECRETS_STORE_KIND="${EXTERNAL_SECRETS_STORE_KIND:-ClusterSecretStore}"
EXTERNAL_SECRETS_STORE_NAME="${EXTERNAL_SECRETS_STORE_NAME:-llms-secret-store}"

[[ -d "$CHART_DIR" ]] || die "CHART_DIR not found: $CHART_DIR"

echo "Using namespace: $NAMESPACE"
echo "Using release:   $RELEASE_NAME"

if ! ns_exists "$NAMESPACE"; then
  kubectl create namespace "$NAMESPACE"
fi

echo "Ensuring hostPath directories exist"
ensure_hostpath_dir "$CODER_MODELS_DIR" "$VOLUME_UID_GID"
ensure_hostpath_dir "$LDR_DATA_DIR" "$VOLUME_UID_GID"

if [[ "$USE_EXTERNAL_SECRETS" == "1" ]]; then
  echo "Using External Secrets (no manual Secret creation)"

  # Validate the referenced store exists, otherwise you'll get UpdateFailed events.
  if [[ "$EXTERNAL_SECRETS_STORE_KIND" == "ClusterSecretStore" ]]; then
    kubectl get clustersecretstore "$EXTERNAL_SECRETS_STORE_NAME" >/dev/null 2>&1 \
      || die "ClusterSecretStore '$EXTERNAL_SECRETS_STORE_NAME' not found. Create it or set EXTERNAL_SECRETS_STORE_* env vars."
  elif [[ "$EXTERNAL_SECRETS_STORE_KIND" == "SecretStore" ]]; then
    kubectl -n "$NAMESPACE" get secretstore "$EXTERNAL_SECRETS_STORE_NAME" >/dev/null 2>&1 \
      || die "SecretStore '$EXTERNAL_SECRETS_STORE_NAME' not found in namespace '$NAMESPACE'. Create it or set EXTERNAL_SECRETS_STORE_* env vars."
  else
    die "Unsupported EXTERNAL_SECRETS_STORE_KIND: $EXTERNAL_SECRETS_STORE_KIND"
  fi

  HELM_SECRETS_ARGS=(
    --set externalSecrets.enabled=true
    --set "externalSecrets.secretStoreRef.kind=${EXTERNAL_SECRETS_STORE_KIND}"
    --set "externalSecrets.secretStoreRef.name=${EXTERNAL_SECRETS_STORE_NAME}"
  )
else
  echo "Creating/updating Kubernetes Secrets (disabling External Secrets)"

  need_file "$PR_AGENT_SECRETS_TOML"
  create_or_update_secret_from_file "$NAMESPACE" pr-agent-settings .secrets.toml "$PR_AGENT_SECRETS_TOML"

  [[ -n "$LDR_API_KEY" ]] || die "LDR_API_KEY is required when USE_EXTERNAL_SECRETS=0"
  create_or_update_secret_literal "$NAMESPACE" local-deep-research-secrets LDR_LLM_OPENAI_ENDPOINT_API_KEY "$LDR_API_KEY"

  # Airflow secrets are required for the pods to start.
  # Keep the logic close to the original non-Helm setup: generate/apply them via script.
  if [[ -f "./project/deploy/k8s/llms-secrets-airflow.sh" ]]; then
    bash ./project/deploy/k8s/llms-secrets-airflow.sh "$NAMESPACE"
  else
    die "Missing ./project/deploy/k8s/llms-secrets-airflow.sh (required when USE_EXTERNAL_SECRETS=0)"
  fi

  HELM_SECRETS_ARGS=(
    --set externalSecrets.enabled=false
    # Secrets are created by the script above; don't have Helm try to create/adopt them.
    --set airflow.secrets.create=false
    --set airflow.secrets.bootstrapJob.enabled=false
  )
fi

echo "Installing/upgrading Helm release"
helm upgrade --install "$RELEASE_NAME" "$CHART_DIR" \
  -n "$NAMESPACE" \
  --create-namespace \
  "${HELM_SECRETS_ARGS[@]}" \
  --set "coder.persistence.hostPath=${CODER_MODELS_DIR}" \
  --set "coder.persistence.size=${CODER_MODELS_SIZE}" \
  --set "localDeepResearch.persistence.hostPath=${LDR_DATA_DIR}" \
  --set "localDeepResearch.persistence.size=${LDR_DATA_SIZE}"

echo "Current PV/PVC state"
kubectl get pv
kubectl get pvc -n "$NAMESPACE"

echo "Restarting deployments to pick up secrets and mounts"
rollout_restart_if_present "$NAMESPACE" deployment pr-agent-github-app
rollout_restart_if_present "$NAMESPACE" deployment coder-30b-q4km
rollout_restart_if_present "$NAMESPACE" deployment local-deep-research
rollout_restart_if_present "$NAMESPACE" deployment searxng

echo "Pods"
kubectl get pods -n "$NAMESPACE" -o wide

echo "Recent events"
kubectl get events -n "$NAMESPACE" --sort-by=.lastTimestamp | tail -n 60 || true

echo "Searxng logs (current)"
kubectl logs -n "$NAMESPACE" deploy/searxng --tail=200 || true

echo "Searxng logs (previous)"
kubectl logs -n "$NAMESPACE" deploy/searxng --previous --tail=200 || true

echo "Done"
