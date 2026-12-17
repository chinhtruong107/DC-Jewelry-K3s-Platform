#!/usr/bin/env bash
# Prepares a new EKS cluster: kubeconfig, default StorageClass, and Traefik.
# Run on the Control Node after "terraform apply" in eks/. Safe to run again.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLUSTER_NAME="${CLUSTER_NAME:-dcjewelry-eks}"
AWS_REGION="${AWS_REGION:-ap-southeast-1}"
TRAEFIK_CHART_VERSION=43.3.0

aws eks update-kubeconfig --region "$AWS_REGION" --name "$CLUSTER_NAME"
kubectl wait --for=condition=Ready nodes --all --timeout=5m
kubectl apply -f "$ROOT_DIR/k8s/cluster/storageclass-gp3.yaml"
helm upgrade --install traefik traefik \
  --repo https://traefik.github.io/charts \
  --version "$TRAEFIK_CHART_VERSION" \
  --namespace traefik --create-namespace \
  --values "$ROOT_DIR/k8s/cluster/traefik-values.yaml" \
  --wait --timeout 5m
kubectl get nodes,storageclass
kubectl -n traefik get pods,services
