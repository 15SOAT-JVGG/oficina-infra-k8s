#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
sonarqube_dir="$(cd -- "$script_dir/.." && pwd)"
source "$sonarqube_dir/helm/versions.env"

: "${AWS_REGION:?AWS_REGION is required}"
: "${TF_STATE_BUCKET:?TF_STATE_BUCKET is required}"
: "${SONAR_DB_PASSWORD:?Set the protected SONAR_DB_PASSWORD secret}"
: "${SONAR_ADMIN_PASSWORD:?Set the protected SONAR_ADMIN_PASSWORD secret}"
: "${SONAR_MONITORING_PASSCODE:?Set the protected SONAR_MONITORING_PASSCODE secret}"
cluster_name="${EKS_CLUSTER_NAME:-oficina}"
environment="homolog"
db_identifier="oficina-${environment}-sonarqube"

diagnose_sonarqube_failure() {
  local exit_code=$?
  trap - ERR
  echo "SonarQube deployment failed; collecting sanitized workload status." >&2
  helm list --namespace sonarqube --output table || true
  helm history sonarqube --namespace sonarqube --max 10 || true
  helm status sonarqube --namespace sonarqube || true
  kubectl get nodes -o json | jq -r '.items[] | [
    .metadata.name,
    (.metadata.labels.workload // "-"),
    ((.spec.taints // []) | map(.key + "=" + (.value // "") + ":" + .effect) | join(",")),
    .status.capacity.cpu,
    .status.allocatable.cpu,
    .status.capacity.memory,
    .status.allocatable.memory
  ] | @tsv' || true
  kubectl get pod sonarqube-sonarqube-0 --namespace sonarqube -o json | jq '{
    nodeName: .spec.nodeName,
    nodeSelector: .spec.nodeSelector,
    tolerations: .spec.tolerations,
    requests: [.spec.containers[] | {name, resources: .resources}],
    phase: .status.phase,
    conditions: .status.conditions,
    containerStatuses: [.status.containerStatuses[]? | {name, ready, restartCount, state}]
  }' || true
  kubectl get pods,deployments,statefulsets,services,persistentvolumeclaims \
    --namespace sonarqube --output wide || true
  kubectl get events --namespace sonarqube --sort-by=.lastTimestamp | tail -30 || true
  exit "$exit_code"
}
trap diagnose_sonarqube_failure ERR

aws rds wait db-instance-available --db-instance-identifier "$db_identifier"
db_host="$(aws rds describe-db-instances --db-instance-identifier "$db_identifier" \
  --query 'DBInstances[0].Endpoint.Address' --output text)"
[[ "$db_host" == *.rds.amazonaws.com ]] || { echo "RDS SonarQube endpoint inválido." >&2; exit 1; }

kubectl create namespace sonarqube --dry-run=client -o yaml | kubectl apply -f -
kubectl create secret generic sonarqube-jdbc --namespace sonarqube \
  --from-literal=jdbc-password="$SONAR_DB_PASSWORD" --dry-run=client -o yaml | kubectl apply -f -
if kubectl get secret sonarqube-admin-password --namespace sonarqube >/dev/null 2>&1; then
  python3 - <<'PYTHON'
import base64, json, os
path = os.path.join(os.environ['RUNNER_TEMP'], 'sonarqube-admin-password-patch.json')
value = base64.b64encode(os.environ['SONAR_ADMIN_PASSWORD'].encode()).decode()
with open(path, 'w', encoding='utf-8') as patch:
    json.dump({'data': {'password': value}}, patch)
os.chmod(path, 0o600)
PYTHON
  kubectl patch secret sonarqube-admin-password --namespace sonarqube \
    --type merge --patch-file "$RUNNER_TEMP/sonarqube-admin-password-patch.json"
else
  kubectl create secret generic sonarqube-admin-password --namespace sonarqube \
    --from-literal=password="$SONAR_ADMIN_PASSWORD" \
    --from-literal=currentPassword=admin --dry-run=client -o yaml | kubectl apply -f -
fi
kubectl create secret generic sonarqube-monitoring --namespace sonarqube \
  --from-literal=monitoring-passcode="$SONAR_MONITORING_PASSCODE" --dry-run=client -o yaml | kubectl apply -f -

helm repo add sonarqube https://SonarSource.github.io/helm-chart-sonarqube --force-update
helm repo update sonarqube

# A cancelled Helm upgrade can leave an old pending revision that blocks all retries.
# Remove only that stale Helm metadata record after verifying its type, labels and age;
# Kubernetes workloads and PVCs are deliberately left untouched.
if release_status="$(helm status sonarqube --namespace sonarqube --output json 2>/dev/null \
  | jq -r '.info.status // empty')" && [[ "$release_status" == pending-upgrade ]]; then
  revision="$(helm status sonarqube --namespace sonarqube --output json | jq -er '.version')"
  release_secret="sh.helm.release.v1.sonarqube.v${revision}"
  created_at="$(kubectl get secret "$release_secret" --namespace sonarqube -o json | jq -er \
    --arg revision "$revision" '
      select(
        .type == "helm.sh/release.v1" and
        .metadata.labels.owner == "helm" and
        .metadata.labels.name == "sonarqube" and
        .metadata.labels.status == "pending-upgrade" and
        .metadata.labels.version == $revision
      ) | .metadata.creationTimestamp')"
  age_seconds="$(( $(date -u +%s) - $(date -u -d "$created_at" +%s) ))"
  if (( age_seconds < 1800 )); then
    echo "SonarQube Helm upgrade is pending but only ${age_seconds}s old; refusing to clear a possibly active operation." >&2
    exit 1
  fi
  echo "Clearing stale Helm metadata for SonarQube revision $revision (${age_seconds}s old); workload and PVCs remain intact."
  kubectl delete secret "$release_secret" --namespace sonarqube --wait
fi

helm upgrade --install sonarqube sonarqube/sonarqube \
  --version "$SONARQUBE_CHART_VERSION" \
  --namespace sonarqube \
  --values "$sonarqube_dir/helm/values.yaml" \
  --set-string "jdbcOverwrite.jdbcUrl=jdbc:postgresql://${db_host}:5432/sonarqube" \
  --wait --timeout 30m --history-max 10

python3 - <<'PYTHON'
import base64, json, os
path = os.path.join(os.environ['RUNNER_TEMP'], 'sonarqube-admin-current-password-patch.json')
value = base64.b64encode(os.environ['SONAR_ADMIN_PASSWORD'].encode()).decode()
with open(path, 'w', encoding='utf-8') as patch:
    json.dump({'data': {'currentPassword': value}}, patch)
os.chmod(path, 0o600)
PYTHON
kubectl patch secret sonarqube-admin-password --namespace sonarqube \
  --type merge --patch-file "$RUNNER_TEMP/sonarqube-admin-current-password-patch.json"

hostname=""
for attempt in $(seq 1 60); do
  hostname="$(kubectl get svc sonarqube-sonarqube --namespace sonarqube \
    -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)"
  [[ -n "$hostname" ]] && break
  sleep 10
done
[[ -n "$hostname" ]] || { echo "NLB interno do SonarQube não recebeu hostname." >&2; exit 1; }

listener_arn=""
healthy_targets=0
for attempt in $(seq 1 60); do
  load_balancer_arn="$(aws elbv2 describe-load-balancers \
    --query "LoadBalancers[?DNSName=='${hostname}'].LoadBalancerArn | [0]" --output text 2>/dev/null || true)"
  if [[ "$load_balancer_arn" =~ ^arn: ]]; then
    listener_arn="$(aws elbv2 describe-listeners --load-balancer-arn "$load_balancer_arn" \
      --query 'Listeners[?Port==`9000`].ListenerArn | [0]' --output text 2>/dev/null || true)"
    if [[ "$listener_arn" =~ ^arn: ]]; then
      target_group_arn="$(aws elbv2 describe-target-groups --load-balancer-arn "$load_balancer_arn" \
        --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null || true)"
      healthy_targets="$(aws elbv2 describe-target-health --target-group-arn "$target_group_arn" \
        --query 'length(TargetHealthDescriptions[?TargetHealth.State==`healthy`])' --output text 2>/dev/null || true)"
      [[ "$healthy_targets" =~ ^[1-9][0-9]*$ ]] && break
    fi
  fi
  sleep 10
done
[[ "$listener_arn" =~ ^arn: ]] && [[ "$healthy_targets" =~ ^[1-9][0-9]*$ ]] || {
  echo "Listener do SonarQube sem target NLB saudável após 10 minutos." >&2
  exit 1
}

account_id="$(aws sts get-caller-identity --query Account --output text)"
contract="$(jq -n --arg account_id "$account_id" --arg region "$AWS_REGION" \
  --arg environment "$environment" --arg cluster_name "$cluster_name" \
  --arg listener_arn "$listener_arn" --arg source_sha "$GITHUB_SHA" \
  '{contract_version:1,account_id:$account_id,region:$region,environment:$environment,cluster_name:$cluster_name,listener_arn:$listener_arn,source_sha:$source_sha}')"
printf '%s\n' "$contract" > "$RUNNER_TEMP/sonarqube.json"
aws s3 cp "$RUNNER_TEMP/sonarqube.json" \
  "s3://${TF_STATE_BUCKET}/oficina/config/v1/${environment}/sonarqube.json" \
  --content-type application/json --only-show-errors

echo "SonarQube is ready in the cluster; internal NLB is healthy and its protected HTTPS Gateway route contract is published."
