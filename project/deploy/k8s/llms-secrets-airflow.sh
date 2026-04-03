#!/usr/bin/env bash
set -euo pipefail

NAMESPACE="${NAMESPACE:-${1:-llms}}"

echo "[llms-secrets] Creating/updating Airflow secrets in namespace ${NAMESPACE}..."

# Fernet key (preferred)
FERNET_KEY="$(
  python3 - <<'PY' 2>/dev/null || true
from cryptography.fernet import Fernet
print(Fernet.generate_key().decode())
PY
)"
if [[ -z "${FERNET_KEY}" ]]; then
  FERNET_KEY="$(openssl rand -base64 32 | tr -d '\n')"
fi

WEBSERVER_SECRET_KEY="$(openssl rand -hex 32)"
PG_PASSWORD="$(openssl rand -base64 24 | tr -d '\n' | tr -d '+/' | tr 'a-z' 'A-Z')"

kubectl -n "${NAMESPACE}" create secret generic airflow-postgres \
  --from-literal=POSTGRES_DB=airflow \
  --from-literal=POSTGRES_USER=airflow \
  --from-literal=AIRFLOW__API__SECRET_KEY="${WEBSERVER_SECRET_KEY}" \
  --from-literal=POSTGRES_PASSWORD="${PG_PASSWORD}" \
  --dry-run=client -o yaml | kubectl apply -f -

kubectl -n "${NAMESPACE}" create secret generic airflow-jwt \
  --from-literal=JWT_SECRET="$(openssl rand -hex 64)" \
  --dry-run=client -o yaml | kubectl apply -f -



PG_HOST="airflow-postgres.${NAMESPACE}.svc.cluster.local"

kubectl -n "${NAMESPACE}" create secret generic airflow-secrets \
  --from-literal=AIRFLOW__CORE__FERNET_KEY="${FERNET_KEY}" \
  --from-literal=AIRFLOW__WEBSERVER__SECRET_KEY="${WEBSERVER_SECRET_KEY}" \
  --from-literal=AIRFLOW__DATABASE__SQL_ALCHEMY_CONN="postgresql+psycopg2://airflow:${PG_PASSWORD}@${PG_HOST}:5432/airflow" \
  --dry-run=client -o yaml | kubectl apply -f -

echo "[llms-secrets] Airflow secrets ready."
