# DCJewelry Kubernetes Platform

Kubernetes manifests for the DCJewelry Next.js storefront and Laravel API on Amazon EKS:

`Internet -> Network Load Balancer -> Traefik -> frontend/backend Pods on 2 private nodes -> private RDS MySQL`

The cluster and load balancer come from the `eks/` stack of the Terraform repository, images from Amazon ECR, and releases from Jenkins. The earlier K3s version is in the Git history.

The EKS API is private. Run every command below **on the Control Node**.

## Prepare a new cluster

1. Install the StorageClass and Traefik. This also writes the kubeconfig:

   ```bash
   bash scripts/bootstrap-cluster.sh
   ```

2. Create the namespace, then copy the Secret template, fill in real values, and apply it. `secret.yaml` is ignored by Git; never commit it.

   ```bash
   kubectl apply -f k8s/base/namespace.yaml
   cp k8s/base/secret.example.yaml k8s/base/secret.yaml
   nano k8s/base/secret.yaml
   kubectl apply -f k8s/base/secret.yaml
   ```

   `DB_HOST` is the `rds_endpoint` output of the Terraform foundation stack.

   To load demo data after the first deploy, also add `ADMIN_EMAIL` and `ADMIN_PASSWORD` to the Secret, deploy, then run `kubectl -n dcjewelry exec deploy/dcjewelry-backend -- php artisan db:seed --force` once.

3. Point the DuckDNS record at the `ingress_public_ip` output of the `eks/` stack. This IP changes whenever that stack is recreated.

## Deploy

Jenkins publishes `dc-jewelry-backend:sha-<commit>` and `dc-jewelry-frontend:sha-<commit>` to ECR. After approval it clones this repository and runs the same script you can run by hand:

```bash
IMAGE_TAG=sha-<full-commit> bash scripts/deploy.sh aws-domain
```

The script:

1. Checks that both images exist in ECR.
2. Applies configuration, then runs the migration Job.
3. Updates the application only if the migration succeeded, and waits for both rollouts.

A failed migration leaves the running version unchanged. New migrations must still work with the previous version of the code, because it keeps serving during the release.

To **roll back**, set `ROLLBACK_TAG` in Jenkins, or run the same command with an older tag. Migrations are not reverted.

| Overlay | Use |
| --- | --- |
| `aws-domain` | `http://dcjewelry.duckdns.org` |
| `aws-ip` | Testing by IP. Copy `configmap-patch.example.yaml` to `configmap-patch.yaml` first |

Image names in the manifests are placeholders (`ecr.invalid`, `sha-unset`) that only `deploy.sh` fills in. Do not use `kubectl apply -k` for the application.

## Scheduling across two nodes

Both the backend and frontend Deployments start with two replicas. Their Pods
are selected for private nodes and use a hostname topology spread constraint:
`maxSkew: 1` with `whenUnsatisfiable: DoNotSchedule`. Kubernetes therefore
keeps each application's replicas as evenly distributed as possible across the
two workers and will not place a Pod in a way that violates that balance.

The HPA can raise a Deployment above two replicas when capacity permits; extra
Pods are still balanced across the same two workers. Check actual placement
after each release:

```bash
kubectl -n dcjewelry get pods -o wide
```

## Prometheus and Grafana monitoring

The optional `k8s/monitoring` package runs exactly one Prometheus Pod and one
Grafana Pod on the private nodes. It is deliberately separate from
`scripts/deploy.sh`, so an application release does not create, upgrade, or
remove the monitoring stack.

Prometheus collects its own metrics, Kubernetes API server metrics, kubelet node
metrics, cAdvisor container metrics, and Pods explicitly annotated with
`prometheus.io/scrape: "true"`. Grafana is provisioned with Prometheus as its
default data source. This cluster monitoring complements PMM; PMM remains
responsible for RDS/MySQL monitoring.

Both Services are `ClusterIP`. There is no monitoring Ingress, NodePort, or
LoadBalancer, so neither web UI is exposed to the Internet. The default storage
uses encrypted EBS volumes through the `gp3` StorageClass:

- Prometheus: 10 GiB PVC, up to 8 GB of metrics, 7-day retention.
- Grafana: 5 GiB PVC for its users, settings, and dashboards.

Verify the node label and StorageClass, then deploy from the Control
Node. Create the Grafana password without writing it to Git or a command-line
argument stored in the repository:

```bash
kubectl get nodes -L dcjewelry.io/workload
kubectl get storageclass gp3

kubectl apply -f k8s/monitoring/namespace.yaml
read -rsp "Grafana admin password: " GRAFANA_ADMIN_PASSWORD && echo
kubectl -n monitoring create secret generic grafana-admin \
  --from-literal=admin-user=admin \
  --from-literal=admin-password="$GRAFANA_ADMIN_PASSWORD" \
  --dry-run=client -o yaml | kubectl apply -f -
unset GRAFANA_ADMIN_PASSWORD

kubectl apply -k k8s/monitoring
kubectl -n monitoring rollout status deployment/prometheus --timeout=5m
kubectl -n monitoring rollout status deployment/grafana --timeout=5m
kubectl -n monitoring get pods,services,pvc -o wide
```

The committed manifests use `prom/prometheus:v3.14.0` and
`grafana/grafana:13.2.0`; upgrades are explicit repository changes rather than
an untracked pull of `latest`.

### Access Grafana through the Control Node

Keep this command running in an SSH session on the Control Node. Port-forwarding
the Service selects its Grafana Pod while keeping a stable command if the Pod is
recreated:

```bash
kubectl -n monitoring port-forward service/grafana 3000:3000 \
  --address=127.0.0.1
```

In a separate terminal on the user's workstation, create the SSH tunnel to the
Control Node (replace its public address):

```bash
ssh -N -L 3000:127.0.0.1:3000 ubuntu@<CONTROL_NODE_PUBLIC_IP>
```

Open `http://127.0.0.1:3000` and sign in with user `admin` and the password used
when creating `grafana-admin`. Both commands intentionally stay in the
foreground; `Ctrl+C` closes the access path without changing the Kubernetes
workloads.

Prometheus normally needs no direct user access because Grafana queries it
inside the cluster. For target diagnosis, use the same two-stage flow with
`service/prometheus`, port `9090`, and open `http://127.0.0.1:9090/targets`.
Application-specific Laravel or Next.js metrics will appear only after that
application exposes a Prometheus endpoint and its Pod template receives the
matching scrape annotations.

## Notes

- Both overlays serve plain HTTP. The load balancer already forwards port 443, but no certificate is configured.
- Nodes pull from ECR with their IAM role, so no image pull Secret is needed.
- The HPA uses the Metrics Server add-on installed by Terraform. Check it with `kubectl top nodes`.
- Before destroying the `eks/` stack, run `kubectl delete -k k8s/monitoring`; otherwise the EBS volumes remain and keep billing.
- This repository contains no real credentials.
