#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"

echo "[llms-up] Applying namespace and core resources..."
kubectl apply -f 00-namespace-llms.yaml

#Airflow Secrets
./llms-secrets-airflow.sh

echo "[llms-up] Applying LLM deployment and service..."
kubectl apply -f 20-coder-30b-q4km-deploy.yaml
kubectl apply -f 21-coder-30b-q4km-svc.yaml

kubectl -n llms create secret generic pr-agent-settings   --from-file=.secrets.toml=.secrets.toml
echo "[llms-up] Applying PR-Agent config, deployment, and service..."
kubectl apply -f 30-pr-agent-configmap.yaml
kubectl apply -f 31-pr-agent-github-app-deploy.yaml
kubectl apply -f 32-pr-agent-github-app-svc.yaml

kubectl apply -f 40-searxng.yaml
kubectl apply -f 41-local-deep-research.yaml


kubectl apply -f 42-airflow-rbac.yaml
kubectl apply -f 43-airflow-postgres.yaml
kubectl apply -f 44-airflow-config.yaml
kubectl apply -f 45-airflow-web-scheduler.yaml
kubectl apply -f 46-pod_template.yaml
kubectl apply -f 47-airflow-dag-processor.yaml

./clawdbot.sh


echo "[llms-up] Current llms pods:"
kubectl -n llms get pods -o wide
