#!/bin/bash
# Troca as instâncias da aplicação UMA POR VEZ, sem derrubar o site (rodar no CloudShell).
# Use depois de: git push de código novo, ou terraform apply que mudou o launch template.
# Cada instância nova clona o GitHub e usa o launch template mais recente.
# (O Learner Lab bloqueia o "instance refresh" nativo do Auto Scaling; este script faz o mesmo papel.)
set -u
P=${PROJECT:-netcapacity}
ASG="$P-app-asg"
TG=$(aws elbv2 describe-target-groups --names "$P-app-tg" --query 'TargetGroups[0].TargetGroupArn' --output text)
DESIRED=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
  --query 'AutoScalingGroups[0].DesiredCapacity' --output text)
ANTIGAS=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
  --query "AutoScalingGroups[0].Instances[?LifecycleState=='InService'].InstanceId" --output text)
echo "Instâncias a trocar: $ANTIGAS (capacidade desejada: $DESIRED)"

healthy() {
  aws elbv2 describe-target-health --target-group-arn "$TG" \
    --query "TargetHealthDescriptions[?TargetHealth.State=='healthy'].Target.Id" --output text
}

for ID in $ANTIGAS; do
  echo "$(date +%T) > Trocando $ID"
  if ! aws autoscaling terminate-instance-in-auto-scaling-group --instance-id "$ID" \
        --no-should-decrement-desired-capacity >/dev/null 2>&1; then
    echo "  (API do Auto Scaling negada; encerrando pela EC2 — o ASG repõe do mesmo jeito)"
    aws ec2 terminate-instances --instance-ids "$ID" >/dev/null
  fi
  echo "  Aguardando a substituta ficar healthy no ALB (~10 min)..."
  for i in $(seq 1 80); do
    sleep 15
    H=$(healthy)
    N=$(echo "$H" | wc -w)
    if [ "$N" -ge "$DESIRED" ] && ! echo "$H" | grep -q "$ID"; then
      echo "$(date +%T)   OK: $N alvos healthy ($H)"
      break
    fi
    [ $((i % 4)) -eq 0 ] && echo "$(date +%T)   ainda aguardando... healthy agora: ${H:-nenhum}"
  done
done
echo "Concluído. Confira com ./scripts/verificar.sh"
