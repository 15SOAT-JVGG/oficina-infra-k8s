#!/usr/bin/env bash
# Prepara uma conta AWS própria para receber a infraestrutura feita para o Learner Lab:
# bucket de state, LabRole (cluster, nós, pods e Lambda), role de deploy e alerta de custo.
# Pode ser repetido. Uso: ALERT_EMAIL=voce@exemplo.com scripts/conta-propria/preparar.sh
set -euo pipefail
export AWS_REGION="${AWS_REGION:-us-east-1}" AWS_PAGER=""

caller="$(aws sts get-caller-identity --query Arn --output text)"
account="$(aws sts get-caller-identity --query Account --output text)"
[[ "$account" =~ ^[0-9]{12}$ ]] || { echo 'Conta AWS inválida.' >&2; exit 1; }
[[ "$caller" != *:root ]] || { echo 'Use um usuário IAM, não a conta root.' >&2; exit 1; }
bucket="oficina-tfstate-$account"

if ! aws s3api head-bucket --bucket "$bucket" >/dev/null 2>&1; then
  location=()
  [[ "$AWS_REGION" == us-east-1 ]] || location=(--create-bucket-configuration "LocationConstraint=$AWS_REGION")
  aws s3api create-bucket --bucket "$bucket" --region "$AWS_REGION" "${location[@]}" >/dev/null
fi
aws s3api put-bucket-versioning --bucket "$bucket" --versioning-configuration Status=Enabled
aws s3api put-public-access-block --bucket "$bucket" --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true

ensure_role() { # nome, trust policy, policies gerenciadas...
  local role="$1" trust="$2" policy
  shift 2
  if aws iam get-role --role-name "$role" >/dev/null 2>&1; then
    aws iam update-assume-role-policy --role-name "$role" --policy-document "$trust"
  else
    aws iam create-role --role-name "$role" --assume-role-policy-document "$trust" >/dev/null
  fi
  for policy in "$@"; do
    aws iam attach-role-policy --role-name "$role" --policy-arn "arn:aws:iam::aws:policy/$policy"
  done
}

ensure_role LabRole '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":["eks.amazonaws.com","ec2.amazonaws.com","lambda.amazonaws.com"]},"Action":"sts:AssumeRole"}]}' \
  AmazonEKSClusterPolicy AmazonEKSWorkerNodePolicy AmazonEKS_CNI_Policy AmazonEC2ContainerRegistryReadOnly \
  service-role/AmazonEBSCSIDriverPolicy service-role/AWSLambdaVPCAccessExecutionRole
# Os pods usam a identidade do nó; o acesso fica restrito às filas, tópicos e tabelas do projeto.
aws iam put-role-policy --role-name LabRole --policy-name oficina-runtime --policy-document '{
  "Version":"2012-10-17","Statement":[
    {"Effect":"Allow","Action":"sns:Publish","Resource":"arn:aws:sns:*:'"$account"':oficina-*"},
    {"Effect":"Allow","Action":["sqs:ReceiveMessage","sqs:DeleteMessage","sqs:ChangeMessageVisibility","sqs:GetQueueAttributes","sqs:GetQueueUrl"],
     "Resource":["arn:aws:sqs:*:'"$account"':os-events-*","arn:aws:sqs:*:'"$account"':billing-*","arn:aws:sqs:*:'"$account"':execution-events-*"]},
    {"Effect":"Allow","Action":["dynamodb:GetItem","dynamodb:PutItem","dynamodb:UpdateItem","dynamodb:DeleteItem","dynamodb:Query","dynamodb:Scan","dynamodb:BatchGetItem","dynamodb:BatchWriteItem","dynamodb:ConditionCheckItem","dynamodb:DescribeTable"],
     "Resource":"arn:aws:dynamodb:*:'"$account"':table/oficina-execution-*"}]}'

# Os workflows exigem AWS_SESSION_TOKEN; assumir esta role gera credenciais temporárias.
ensure_role oficina-deploy '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"AWS":"arn:aws:iam::'"$account"':root"},"Action":"sts:AssumeRole"}]}' \
  AdministratorAccess
aws iam update-role --role-name oficina-deploy --max-session-duration 43200

if [[ -n "${ALERT_EMAIL:-}" ]]; then
  if ! aws budgets describe-budget --account-id "$account" --budget-name oficina >/dev/null 2>&1; then
    aws budgets create-budget --account-id "$account" \
      --budget '{"BudgetName":"oficina","BudgetLimit":{"Amount":"50","Unit":"USD"},"TimeUnit":"MONTHLY","BudgetType":"COST","CostTypes":{"IncludeCredit":false}}' \
      --notifications-with-subscribers "$(printf '[{"Notification":{"NotificationType":"ACTUAL","ComparisonOperator":"GREATER_THAN","Threshold":%s},"Subscribers":[{"SubscriptionType":"EMAIL","Address":"%s"}]},{"Notification":{"NotificationType":"ACTUAL","ComparisonOperator":"GREATER_THAN","Threshold":%s},"Subscribers":[{"SubscriptionType":"EMAIL","Address":"%s"}]}]' 20 "$ALERT_EMAIL" 80 "$ALERT_EMAIL")"
  fi
else
  echo 'Sem ALERT_EMAIL: nenhum alerta de custo foi criado.' >&2
fi
echo "Conta pronta. TF_STATE_BUCKET=$bucket"
