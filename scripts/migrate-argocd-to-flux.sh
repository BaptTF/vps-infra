#!/usr/bin/env bash
# Safe, zero-PVC-loss cutover from ArgoCD to FluxCD.
#
# Run AFTER merging the Flux migration PR to `main` (so Flux reconciles `main`).
# Nothing in this script deletes PVCs, PVs, CNPG Clusters, or the argocd
# namespace automatically; final argocd namespace removal is printed at the end
# for manual confirmation once all Flux resources are Ready.
set -euo pipefail

echo "=== Step 1: Snapshot all existing PVC UIDs before cutover ==="
PVC_BEFORE=$(mktemp)
trap 'rm -f "$PVC_BEFORE" "${PVC_AFTER:-}"' EXIT
kubectl get pvc -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}={.metadata.uid}{"\n"}{end}' | sort > "$PVC_BEFORE"
echo "Recorded $(wc -l < "$PVC_BEFORE") PVCs:"
cat "$PVC_BEFORE"

echo ""
echo "=== Step 2: Freeze ArgoCD (scale application-controller & image-updater to 0) ==="
kubectl -n argocd scale statefulset argocd-application-controller --replicas=0 || true
kubectl -n argocd scale deployment argocd-image-updater-controller --replicas=0 || true
kubectl -n argocd rollout status statefulset argocd-application-controller --timeout=60s || true

echo ""
echo "=== Step 3: Strip finalizers from all ArgoCD Applications (prevents cascade delete!) ==="
for app in $(kubectl -n argocd get applications.argoproj.io -o name 2>/dev/null || true); do
  kubectl -n argocd patch "$app" --type=merge -p '{"metadata":{"finalizers":null}}'
done

echo "Verifying no ArgoCD Application still has finalizers..."
REMAINING=$(kubectl -n argocd get applications.argoproj.io -o jsonpath='{range .items[?(@.metadata.finalizers)]}{.metadata.name}{"\n"}{end}' 2>/dev/null || true)
if [ -n "$REMAINING" ]; then
  echo "ABORT: Applications still have finalizers: $REMAINING" >&2
  exit 1
fi

echo ""
echo "=== Step 4: Delete ArgoCD Application CRs (resources & PVCs stay untouched) ==="
kubectl -n argocd delete applications.argoproj.io --all --wait=false || true

echo ""
echo "=== Step 5: Install Flux controllers & root sync ==="
kubectl apply --server-side --force-conflicts -f clusters/k3s/flux-system/gotk-components.yaml
kubectl -n flux-system wait --for=condition=Available deployment \
  source-controller kustomize-controller helm-controller notification-controller \
  image-reflector-controller image-automation-controller --timeout=180s
kubectl apply --server-side --force-conflicts -f clusters/k3s/flux-system/gotk-sync.yaml

echo ""
echo "=== Step 6: Wait for Flux reconciliation ==="
for ks in flux-system infra-sources infra-controllers infra-configs apps k8up-schedules image-automation; do
  echo "Waiting for Kustomization/$ks..."
  kubectl -n flux-system wait --for=condition=Ready "kustomization/$ks" --timeout=600s
done

echo ""
echo "=== Step 7: Verify every PVC UID is unchanged ==="
PVC_AFTER=$(mktemp)
kubectl get pvc -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}={.metadata.uid}{"\n"}{end}' | sort > "$PVC_AFTER"
if diff -u "$PVC_BEFORE" "$PVC_AFTER"; then
  echo "OK: All $(wc -l < "$PVC_AFTER") PVCs have identical UIDs (zero PVCs touched)."
else
  echo "WARNING: PVC diff detected above! Inspect immediately before removing argocd." >&2
  exit 1
fi

echo ""
echo "=== Cutover complete! Inspect Flux status before cleaning up ArgoCD ==="
echo "  kubectl get kustomizations -A"
echo "  kubectl get helmreleases -A"
echo "  kubectl get imagerepositories,imagepolicies,imageupdateautomations -n flux-system"
echo ""
echo "Once everything looks healthy, remove ArgoCD with:"
echo "  kubectl delete namespace argocd"
echo "  kubectl delete crd applications.argoproj.io applicationsets.argoproj.io appprojects.argoproj.io imageupdaters.argocd-image-updater.argoproj.io"
