#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENVIRONMENT="${1:-}"
MODE="${2:-apply}"
KUBECTL="${KUBECTL:-kubectl}"
KUSTOMIZE="${KUSTOMIZE:-kustomize}"
MIGRATION_TIMEOUT="${MIGRATION_TIMEOUT:-15m}"
ROLLOUT_TIMEOUT="${ROLLOUT_TIMEOUT:-5m}"
RELEASE_MANIFEST="${RELEASE_MANIFEST:-}"
RELEASE_MANIFEST_TOOL="$SCRIPT_DIR/../../scripts/release_manifest.sh"

case "$ENVIRONMENT" in
  staging)
    NAMESPACE="${NAMESPACE:-ghcp-staging}"
    ;;
  production)
    NAMESPACE="${NAMESPACE:-ghcp-system}"
    ;;
  test)
    NAMESPACE="${NAMESPACE:-ghcp-test}"
    ;;
  *)
    printf 'Usage: %s staging|production|test [--render]\n' "$0" >&2
    exit 2
    ;;
esac

[[ "$MODE" == "apply" || "$MODE" == "--render" ]] || { printf 'unsupported mode: %s\n' "$MODE" >&2; exit 2; }
if [[ "$MODE" == "apply" ]]; then
  command -v "$KUBECTL" >/dev/null 2>&1 || { printf '%s is required\n' "$KUBECTL" >&2; exit 1; }
fi
command -v "$KUSTOMIZE" >/dev/null 2>&1 || { printf '%s is required\n' "$KUSTOMIZE" >&2; exit 1; }
[[ -x "$RELEASE_MANIFEST_TOOL" ]] || { printf 'release manifest tool is missing: %s\n' "$RELEASE_MANIFEST_TOOL" >&2; exit 1; }
[[ -n "$RELEASE_MANIFEST" && -r "$RELEASE_MANIFEST" ]] || { printf 'RELEASE_MANIFEST must reference a readable release-manifest.env\n' >&2; exit 1; }

KUBE_ARGS=()
if [[ -n "${KUBE_CONTEXT:-}" ]]; then
  KUBE_ARGS+=(--context "$KUBE_CONTEXT")
fi

kube() {
  "$KUBECTL" "${KUBE_ARGS[@]}" "$@"
}

validate_images() {
  local manifest="$1"
  local require_digest="$2"
  local image
  local count=0
  while read -r image; do
    [[ -n "$image" ]] || continue
    count=$((count + 1))
    if [[ "$image" == registry.invalid/* ]]; then
      printf 'Image must be configured before deployment: %s\n' "$image" >&2
      return 1
    fi
    if [[ "$ENVIRONMENT" == "test" && ( "$image" == "postgres:16-alpine" || "$image" == "redis:7-alpine" ) ]]; then
      continue
    fi
    if [[ "$require_digest" == "true" && ! "$image" =~ @sha256:[0-9a-f]{64}$ ]]; then
      printf 'Production images must use immutable digests: %s\n' "$image" >&2
      return 1
    fi
  done < <(awk '$1 == "image:" { print $2 }' "$manifest")
  ((count > 0)) || { printf 'No images found in rendered manifest\n' >&2; return 1; }
}

release_image_ref() {
  "$RELEASE_MANIFEST_TOOL" image-ref "$RELEASE_MANIFEST" "$1"
}

# Every overlay renders the same per-role placeholders, so the release manifest
# alone decides the repository and digest of each role.
rewrite_release_images() {
  local role expressions=()
  for role in gateway admin worker migration; do
    expressions+=(-e "s|registry.invalid/ghcp-pool-proxy/$role:replace-me|$(release_image_ref "$role")|g")
  done
  sed "${expressions[@]}"
}

validate_release_schema() {
  local expected_schema actual_schema
  expected_schema="$(tr -d '[:space:]' < "$SCRIPT_DIR/../../migrations/schema_version")"
  "$RELEASE_MANIFEST_TOOL" validate "$RELEASE_MANIFEST" "$expected_schema"
  actual_schema="$(awk '
    $0 ~ /^[[:space:]]*-[[:space:]]name: MIGRATION_TARGET_VERSION$/ { expecting=1; next }
    expecting && $0 ~ /^[[:space:]]*value:/ { gsub(/"/, "", $2); print $2; exit }
  ' "$MIGRATION_MANIFEST")"
  [[ "$actual_schema" == "$expected_schema" ]] || {
    printf 'migration manifest schema %s does not match release schema %s\n' "$actual_schema" "$expected_schema" >&2
    return 1
  }
  TARGET_SCHEMA="$expected_schema"
}

# The schema this namespace last rolled out is recorded on the Namespace; a
# live writer with a different or unknown schema must be drained first.
require_drained_writers_for_upgrade() {
  local deployment replicas running="" previous
  for deployment in ghcp-gateway ghcp-admin ghcp-worker ghcp-org-sync-worker; do
    replicas="$(kube -n "$NAMESPACE" get deployment "$deployment" --ignore-not-found -o 'jsonpath={.status.replicas}')"
    [[ -z "$replicas" || "$replicas" == "0" ]] || running="$running $deployment"
  done
  [[ -n "$running" ]] || return 0
  previous="$(kube get namespace "$NAMESPACE" -o 'jsonpath={.metadata.annotations.ghcp-pool-proxy\.io/schema-version}')"
  [[ "$previous" != "$TARGET_SCHEMA" ]] || return 0
  [[ "${GHCP_DRAIN_CONFIRM:-}" != "drained" ]] || {
    printf 'GHCP_DRAIN_CONFIRM=drained: migrating to schema %s with live writers:%s\n' "$TARGET_SCHEMA" "$running" >&2
    return 0
  }
  cat >&2 <<EOF
Refusing to migrate to schema $TARGET_SCHEMA: the previous release (schema ${previous:-unknown}) still has live writers:$running
Mixed-version writers are not supported. Drain first:
  1. Stop sending new requests to the Gateway and wait for in-flight and streaming requests to finish.
  2. Let the Worker finish pending request/usage reconciliation.
  3. Scale the writers to zero:  kubectl -n $NAMESPACE scale deployment$running --replicas=0
  4. Run this deployment again.
If the writers are already drained, confirm with GHCP_DRAIN_CONFIRM=drained.
EOF
  return 1
}

OVERLAY_DIR="$SCRIPT_DIR/overlays/$ENVIRONMENT"
APP_OVERLAY_DIR="${APP_OVERLAY_DIR:-$OVERLAY_DIR}"
APP_MANIFEST="$(mktemp)"
MIGRATION_MANIFEST="$(mktemp)"
TEST_DATA_MANIFEST=""
trap 'rm -f "$APP_MANIFEST" "$MIGRATION_MANIFEST" "$TEST_DATA_MANIFEST"' EXIT

KUSTOMIZE_BUILD_ARGS=()
if [[ "${KUSTOMIZE_LOAD_RESTRICTOR_NONE:-false}" == "true" ]]; then
  KUSTOMIZE_BUILD_ARGS+=(--load-restrictor LoadRestrictionsNone)
fi

"$KUSTOMIZE" build "${KUSTOMIZE_BUILD_ARGS[@]}" "$APP_OVERLAY_DIR" | rewrite_release_images > "$APP_MANIFEST"
"$KUSTOMIZE" build "$OVERLAY_DIR/migration" | rewrite_release_images > "$MIGRATION_MANIFEST"
if [[ "$ENVIRONMENT" == "test" ]]; then
  TEST_DATA_MANIFEST="$(mktemp)"
  "$KUSTOMIZE" build "$OVERLAY_DIR/data" > "$TEST_DATA_MANIFEST"
fi
validate_release_schema
validate_images "$APP_MANIFEST" true
validate_images "$MIGRATION_MANIFEST" true

if [[ "$MODE" == "--render" ]]; then
  if [[ "$ENVIRONMENT" == "test" ]]; then
    cat "$TEST_DATA_MANIFEST"
    printf '%s\n' '---'
  fi
  cat "$MIGRATION_MANIFEST"
  printf '%s\n' '---'
  cat "$APP_MANIFEST"
  exit 0
fi

kube apply -f "$OVERLAY_DIR/namespace.yaml"
if [[ "$ENVIRONMENT" == "test" ]]; then
  kube apply -f "$TEST_DATA_MANIFEST"
  for deployment in ghcp-test-postgres ghcp-test-redis; do
    kube -n "$NAMESPACE" rollout status "deployment/$deployment" --timeout="$ROLLOUT_TIMEOUT"
  done
fi
kube -n "$NAMESPACE" get secret ghcp-runtime-secrets ghcp-migration-postgres-dsn >/dev/null

# Pods read these Secrets once at startup. The Secret's resourceVersion changes
# on every rotation, so stamping it on the pod templates restarts the
# Deployments without exposing any Secret value.
secret_revision="$(kube -n "$NAMESPACE" get secret ghcp-runtime-secrets -o 'jsonpath={.metadata.resourceVersion}')"
[[ "$secret_revision" =~ ^[A-Za-z0-9._-]+$ ]] || {
  printf 'could not read a usable resourceVersion from Secret ghcp-runtime-secrets\n' >&2
  exit 1
}
sed "s|\\(ghcp-pool-proxy.io/runtime-secret-revision:\\) unset\$|\\1 \"$secret_revision\"|" "$APP_MANIFEST" > "$APP_MANIFEST.stamped"
mv "$APP_MANIFEST.stamped" "$APP_MANIFEST"

require_drained_writers_for_upgrade || exit 1
kube -n "$NAMESPACE" delete job ghcp-migrate --ignore-not-found --wait=true
kube apply -f "$MIGRATION_MANIFEST"
if ! kube -n "$NAMESPACE" wait --for=condition=complete job/ghcp-migrate --timeout="$MIGRATION_TIMEOUT"; then
  kube -n "$NAMESPACE" logs job/ghcp-migrate --all-containers=true || true
  exit 1
fi

if [[ "${APPLY_MONITORING:-auto}" != "false" ]] &&
  kube get customresourcedefinition servicemonitors.monitoring.coreos.com >/dev/null 2>&1; then
  kube -n "$NAMESPACE" apply -k "$SCRIPT_DIR/components/monitoring"
fi

kube apply -f "$APP_MANIFEST" -l '!app.kubernetes.io/component'
for component in gateway admin worker; do
  kube apply -f "$APP_MANIFEST" -l "app.kubernetes.io/component=$component"
done
for deployment in ghcp-gateway ghcp-admin ghcp-worker ghcp-org-sync-worker; do
  kube -n "$NAMESPACE" rollout status "deployment/$deployment" --timeout="$ROLLOUT_TIMEOUT"
done
kube annotate namespace "$NAMESPACE" "ghcp-pool-proxy.io/schema-version=$TARGET_SCHEMA" --overwrite >/dev/null ||
  printf 'warning: could not record schema %s on namespace %s; the next upgrade will ask for a drain confirmation\n' "$TARGET_SCHEMA" "$NAMESPACE" >&2

printf 'GHCP Pool Proxy %s rollout completed in namespace %s\n' "$ENVIRONMENT" "$NAMESPACE"
