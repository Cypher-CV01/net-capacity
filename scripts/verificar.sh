#!/bin/bash
# Verificação completa do ambiente, de ponta a ponta (rodar no CloudShell, na raiz do repositório).
#   1) Terraform: todos os recursos existem e batem com o código
#   2) AWS: banco, instâncias, Auto Scaling, Load Balancer, fila, agenda da Lambda
#   3) Aplicação: API respondendo, dados novos chegando, Grafana e Prometheus coletando
set -u
P=${PROJECT:-netcapacity}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TF="$ROOT/infra/terraform"
OK=0; FAIL=0
ok()   { echo "  [OK]    $1"; OK=$((OK + 1)); }
fail() { echo "  [FALHA] $1"; FAIL=$((FAIL + 1)); }
check() { if [ "$2" = "1" ]; then ok "$1"; else fail "$1"; fi; }

echo "== 1. Terraform (infra igual ao código) =="
cd "$TF"
terraform plan -detailed-exitcode -lock=false -input=false >/tmp/verificar-plan.txt 2>&1
case $? in
  0) ok "terraform plan: nenhuma diferença" ;;
  2) fail "terraform plan encontrou diferenças: $(grep -E '^Plan:' /tmp/verificar-plan.txt)  (detalhes: /tmp/verificar-plan.txt)" ;;
  *) fail "terraform plan deu erro (rode 'terraform init'?) — veja /tmp/verificar-plan.txt" ;;
esac
APP_URL=$(terraform output -raw app_url 2>/dev/null)
GRAFANA_URL=$(terraform output -raw grafana_url 2>/dev/null)
OPS_IP=$(terraform output -raw ops_ip 2>/dev/null)
cd "$ROOT"

echo "== 2. Serviços AWS =="
DB=$(aws rds describe-db-instances --db-instance-identifier "$P-db" --query "DBInstances[0].DBInstanceStatus" --output text 2>/dev/null)
check "RDS: $DB" "$([ "$DB" = "available" ] && echo 1)"

OPS=$(aws ec2 describe-instances --filters "Name=tag:Name,Values=$P-ops" "Name=instance-state-name,Values=pending,running,stopping,stopped" \
  --query "Reservations[0].Instances[0].State.Name" --output text 2>/dev/null)
check "Instância ops: $OPS" "$([ "$OPS" = "running" ] && echo 1)"

INSVC=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$P-app-asg" \
  --query "length(AutoScalingGroups[0].Instances[?LifecycleState=='InService'])" --output text 2>/dev/null)
check "Auto Scaling: ${INSVC:-0} instâncias em serviço (mínimo 2)" "$([ "${INSVC:-0}" -ge 2 ] 2>/dev/null && echo 1)"

TG=$(aws elbv2 describe-target-groups --names "$P-app-tg" --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null)
HEALTHY=$(aws elbv2 describe-target-health --target-group-arn "$TG" \
  --query "length(TargetHealthDescriptions[?TargetHealth.State=='healthy'])" --output text 2>/dev/null)
check "Load Balancer: ${HEALTHY:-0} alvos healthy (mínimo 2)" "$([ "${HEALTHY:-0}" -ge 2 ] 2>/dev/null && echo 1)"

Q=$(aws sqs get-queue-attributes --queue-url "$(aws sqs get-queue-url --queue-name "$P-samples" --query QueueUrl --output text)" \
  --attribute-names ApproximateNumberOfMessages --query 'Attributes.ApproximateNumberOfMessages' --output text 2>/dev/null)
check "Fila SQS: ${Q:-?} mensagens aguardando (normal: < 500)" "$([ "${Q:-99999}" -lt 500 ] 2>/dev/null && echo 1)"
DLQ=$(aws sqs get-queue-attributes --queue-url "$(aws sqs get-queue-url --queue-name "$P-samples-dlq" --query QueueUrl --output text)" \
  --attribute-names ApproximateNumberOfMessages --query 'Attributes.ApproximateNumberOfMessages' --output text 2>/dev/null)
check "DLQ: ${DLQ:-?} mensagens com falha (esperado: 0)" "$([ "${DLQ:-1}" = "0" ] && echo 1)"

RULE=$(aws events describe-rule --name "$P-agenda-relatorio" --query State --output text 2>/dev/null)
check "Agenda da Lambda: $RULE" "$([ "$RULE" = "ENABLED" ] && echo 1)"

SNS=$(aws sns list-subscriptions-by-topic --topic-arn "$(aws sns list-topics --query "Topics[?ends_with(TopicArn, ':$P-alertas-capacidade')].TopicArn | [0]" --output text)" \
  --query "Subscriptions[0].SubscriptionArn" --output text 2>/dev/null)
check "Assinatura de e-mail do SNS confirmada" "$([ -n "$SNS" ] && [ "$SNS" != "PendingConfirmation" ] && [ "$SNS" != "None" ] && echo 1)"

echo "== 3. Aplicação e observabilidade =="
HEALTH=$(curl -s -m 10 "$APP_URL/health")
check "API pelo ALB: $HEALTH" "$(echo "$HEALTH" | grep -q '"ok"' && echo 1)"

AGE=$(curl -s -m 15 "$APP_URL/api/interfaces" | python3 -c '
import json, sys
from datetime import datetime, timezone
rows = [r for r in json.load(sys.stdin) if r.get("observed_at")]
last = max(datetime.fromisoformat(r["observed_at"]) for r in rows)
print(int((datetime.now(timezone.utc) - last).total_seconds()))' 2>/dev/null)
check "Dados novos chegando (última amostra há ${AGE:-?} s; esperado < 300)" "$([ "${AGE:-99999}" -lt 300 ] 2>/dev/null && echo 1)"

GF=$(curl -s -m 10 -o /dev/null -w '%{http_code}' "$GRAFANA_URL/api/health")
check "Grafana respondendo (HTTP $GF)" "$([ "$GF" = "200" ] && echo 1)"

if [ -f ~/.ssh/labsuser.pem ] && [ -n "$OPS_IP" ]; then
  TARGETS=$(ssh -o StrictHostKeyChecking=no -o ConnectTimeout=10 -i ~/.ssh/labsuser.pem "ec2-user@$OPS_IP" \
    "curl -s localhost:9090/api/v1/targets" 2>/dev/null | python3 -c '
import json, sys
t = json.load(sys.stdin)["data"]["activeTargets"]
print(sum(x["health"] == "up" for x in t), len(t))' 2>/dev/null)
  UP=${TARGETS% *}; TOTAL=${TARGETS#* }
  check "Prometheus: ${UP:-?} de ${TOTAL:-?} alvos up" "$([ -n "$TARGETS" ] && [ "$UP" = "$TOTAL" ] && echo 1)"
else
  fail "Prometheus: sem ~/.ssh/labsuser.pem para checar os alvos"
fi

echo
echo "Resultado: $OK OK, $FAIL com falha."
[ "$FAIL" -eq 0 ] && echo "Tudo funcionando." || echo "Veja os itens [FALHA] acima. Logo após retomar, espere 15-20 min e rode de novo."
exit "$FAIL"
