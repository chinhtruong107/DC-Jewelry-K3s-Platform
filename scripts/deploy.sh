#!/usr/bin/env bash
# Releases one pair of ECR images to the EKS cluster selected in kubeconfig.
# Run by Jenkins, or by hand on the Control Node. To roll back, run it again
# with an older tag; database migrations are not reverted.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OVERLAY="${1:?Usage: IMAGE_TAG=sha-<commit> $0 <aws-ip|aws-domain>}"
BACKEND_IMAGE_TAG="${BACKEND_IMAGE_TAG:-${IMAGE_TAG:?IMAGE_TAG is required}}"
FRONTEND_IMAGE_TAG="${FRONTEND_IMAGE_TAG:-${IMAGE_TAG:?IMAGE_TAG is required}}"
AWS_REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-ap-southeast-1}}"
NAMESPACE=dcjewelry
MIGRATION_TIMEOUT_SECONDS=600

case "$OVERLAY" in aws-ip|aws-domain) ;; *) echo "Overlay must be aws-ip or aws-domain." >&2; exit 2 ;; esac
for tag in "$BACKEND_IMAGE_TAG" "$FRONTEND_IMAGE_TAG"; do
  [[ "$tag" =~ ^sha-[0-9a-f]{7,64}$ ]] || { echo "Image tags must be immutable sha-<lowercase-commit> values." >&2; exit 2; }
done
for tool in aws kubectl; do
  command -v "$tool" >/dev/null || { echo "$tool is required." >&2; exit 127; }
done

ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
REGISTRY="$ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com"

# Fail before touching the cluster when an image was never published.
for image in "dc-jewelry-backend:$BACKEND_IMAGE_TAG" "dc-jewelry-frontend:$FRONTEND_IMAGE_TAG"; do
  aws ecr describe-images --region "$AWS_REGION" --repository-name "${image%%:*}" \
    --image-ids imageTag="${image#*:}" >/dev/null \
    || { echo "$image was not found in ECR." >&2; exit 1; }
done

WORK_DIR="$(mktemp -d)"
trap 'rm -rf -- "$WORK_DIR"' EXIT

render() {
  kubectl kustomize "$ROOT_DIR/$1" | sed \
    -e "s#ecr.invalid/dc-jewelry-backend:sha-unset#$REGISTRY/dc-jewelry-backend:$BACKEND_IMAGE_TAG#" \
    -e "s#ecr.invalid/dc-jewelry-frontend:sha-unset#$REGISTRY/dc-jewelry-frontend:$FRONTEND_IMAGE_TAG#" > "$2"
  if grep -qE 'ecr\.invalid|sha-unset' "$2"; then
    echo "$1 still contains a placeholder image." >&2
    exit 1
  fi
}

render "k8s/overlays/$OVERLAY" "$WORK_DIR/app.yaml"
render k8s/jobs/migration "$WORK_DIR/migration.yaml"

echo "==> Applying configuration"
kubectl apply -f "$WORK_DIR/app.yaml" -l dcjewelry.io/release-phase=config
kubectl -n "$NAMESPACE" get secret dcjewelry-backend-secrets >/dev/null \
  || { echo "Create the dcjewelry-backend-secrets Secret first; see README.md." >&2; exit 1; }

echo "==> Migrating the database"
# A finished Job is immutable, so the previous one is removed first.
kubectl -n "$NAMESPACE" delete job dcjewelry-migrate --ignore-not-found --wait=true
kubectl apply -f "$WORK_DIR/migration.yaml"

deadline=$((SECONDS + MIGRATION_TIMEOUT_SECONDS))
while true; do
  conditions="$(kubectl -n "$NAMESPACE" get job dcjewelry-migrate \
    -o jsonpath='{range .status.conditions[?(@.status=="True")]}{.type}{"\n"}{end}')"
  if grep -qx Complete <<<"$conditions"; then
    break
  fi
  if grep -qx Failed <<<"$conditions" || ((SECONDS >= deadline)); then
    echo "Migration failed or timed out. The running application was not changed." >&2
    kubectl -n "$NAMESPACE" describe job dcjewelry-migrate >&2 || true
    kubectl -n "$NAMESPACE" logs job/dcjewelry-migrate --tail=100 >&2 || true
    exit 1
  fi
  sleep 5
done

echo "==> Releasing the application"
kubectl apply -f "$WORK_DIR/app.yaml"
kubectl -n "$NAMESPACE" rollout status deployment/dcjewelry-backend --timeout=5m
kubectl -n "$NAMESPACE" rollout status deployment/dcjewelry-frontend --timeout=5m
echo "==> Released $BACKEND_IMAGE_TAG / $FRONTEND_IMAGE_TAG"
