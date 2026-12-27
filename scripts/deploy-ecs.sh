#!/bin/bash
# Deploy, rollback e listagem de versões da BIA no ECS, usando o short hash do Git como tag.
#
# Uso:
#   ./scripts/deploy-ecs.sh deploy [--force]   # build + push no ECR + nova revisão + update-service
#   ./scripts/deploy-ecs.sh list               # lista as revisões da task definition
#   ./scripts/deploy-ecs.sh rollback [revisão] # volta para uma revisão (pergunta se não informar)
#
# Para trocar de ambiente, edite as variáveis abaixo ou sobrescreva na chamada:
#   CLUSTER=cluster-bia-alb SERVICE=service-bia-alb TASK_FAMILY=task-def-bia-alb ./scripts/deploy-ecs.sh list

set -euo pipefail

# ---------- Configuração do ambiente ----------
REGION="${REGION:-us-east-1}"
CLUSTER="${CLUSTER:-cluster-ecs-bia}"      # ou cluster-bia-alb
SERVICE="${SERVICE:-task-ecs-bia-service-q4oazi83}"      # ou service-bia-alb
TASK_FAMILY="${TASK_FAMILY:-task-ecs-bia}" # ou task-def-bia-alb
ECR_REPO="${ECR_REPO:-bia}"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-600}"        # segundos esperando o service estabilizar
# ----------------------------------------------

export AWS_DEFAULT_REGION="$REGION"
ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
ECR_URI="${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com/${ECR_REPO}"

log() { echo "[$(date +%H:%M:%S)] $*"; }
die() { echo "ERRO: $*" >&2; exit 1; }

usage() {
  sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'
  echo
  echo "Ambiente atual: cluster=$CLUSTER service=$SERVICE family=$TASK_FAMILY ecr=$ECR_URI"
  exit 1
}

# Task definition que o service está usando agora (ARN)
current_task_def() {
  aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" \
    --query 'services[0].taskDefinition' --output text 2>/dev/null
}

check_service() {
  local status
  status="$(aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" \
    --query 'services[0].status' --output text 2>/dev/null || true)"
  [ "$status" = "ACTIVE" ] || die "service '$SERVICE' não encontrado/ativo no cluster '$CLUSTER'."
}

wait_stable() {
  log "Aguardando o service estabilizar (timeout ${WAIT_TIMEOUT}s)..."
  local waited=0
  while [ "$waited" -lt "$WAIT_TIMEOUT" ]; do
    local out
    out="$(aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" \
      --query 'services[0].{d:deployments[].rolloutState,run:runningCount,des:desiredCount,n:length(deployments)}' \
      --output json)"
    local n run des state
    n="$(jq -r .n <<<"$out")"; run="$(jq -r .run <<<"$out")"; des="$(jq -r .des <<<"$out")"
    state="$(jq -r '.d | join(",")' <<<"$out")"
    log "deployments=$n rollout=[$state] running=$run/$des"
    if [ "$n" = "1" ] && [ "$state" = "COMPLETED" ] && [ "$run" = "$des" ]; then
      log "Service estável."
      return 0
    fi
    if jq -e '.d | index("FAILED")' <<<"$out" >/dev/null; then
      die "deployment FAILED. Verifique os eventos do service."
    fi
    sleep 15; waited=$((waited + 15))
  done
  die "timeout após ${WAIT_TIMEOUT}s sem estabilizar. Verifique: aws ecs describe-services --cluster $CLUSTER --services $SERVICE"
}

# Imprime: revisão <TAB> tag da imagem <TAB> data de registro, da mais nova para a mais antiga
revisions() {
  local arns
  arns="$(aws ecs list-task-definitions --family-prefix "$TASK_FAMILY" --sort DESC \
    --query 'taskDefinitionArns' --output json | jq -r --arg f "$TASK_FAMILY" '.[] | select(test("/" + $f + ":[0-9]+$"))')"
  [ -n "$arns" ] || die "nenhuma task definition encontrada para a família '$TASK_FAMILY'."
  local arn
  for arn in $arns; do
    aws ecs describe-task-definition --task-definition "$arn" \
      --query 'taskDefinition.[revision, containerDefinitions[0].image, registeredAt]' --output json |
      jq -r '[.[0], (.[1] | split(":") | last), (.[2] | if type == "number" then todate else . end)] | @tsv'
  done
}

cmd_list() {
  check_service
  local current_rev
  current_rev="$(current_task_def | sed 's/.*://')"
  echo "Cluster: $CLUSTER | Service: $SERVICE | Família: $TASK_FAMILY"
  printf "%-4s %-9s %-20s %s\n" "" "REVISÃO" "IMAGEM (TAG)" "REGISTRADA EM"
  revisions | while IFS=$'\t' read -r rev tag date; do
    local mark=""
    [ "$rev" = "$current_rev" ] && mark="*"
    printf "%-4s %-9s %-20s %s\n" "$mark" "$rev" "$tag" "$date"
  done
  echo "(* = em uso pelo service)"
}

cmd_deploy() {
  local force="${1:-}"
  check_service
  command -v docker >/dev/null || die "docker não encontrado."
  git rev-parse --git-dir >/dev/null 2>&1 || die "execute dentro do repositório git."

  if [ -n "$(git status --porcelain)" ] && [ "$force" != "--force" ]; then
    die "há alterações não commitadas; o hash não representaria o que será buildado. Faça commit ou use --force."
  fi

  local hash image
  hash="$(git rev-parse --short HEAD)"
  image="${ECR_URI}:${hash}"
  log "Deploy da versão $hash -> $image"

  log "Login no ECR..."
  aws ecr get-login-password | docker login --username AWS --password-stdin "${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com" >/dev/null

  log "Build da imagem..."
  docker build -t "$image" "$(git rev-parse --show-toplevel)"

  log "Push da imagem..."
  docker push "$image"

  log "Registrando nova revisão da task definition '$TASK_FAMILY'..."
  local new_def new_arn
  new_def="$(aws ecs describe-task-definition --task-definition "$TASK_FAMILY" --include TAGS \
    --query 'taskDefinition' --output json |
    jq --arg img "$image" '
      .containerDefinitions[0].image = $img
      | del(.taskDefinitionArn, .revision, .status, .requiresAttributes, .compatibilities, .registeredAt, .registeredBy)
      | if (.tags | length) == 0 then del(.tags) else . end')"
  new_arn="$(aws ecs register-task-definition --cli-input-json "$new_def" \
    --query 'taskDefinition.taskDefinitionArn' --output text)"
  log "Nova revisão: $new_arn"

  log "Atualizando o service..."
  aws ecs update-service --cluster "$CLUSTER" --service "$SERVICE" --task-definition "$new_arn" >/dev/null
  wait_stable
  log "Deploy concluído: versão $hash (${new_arn##*/})."
}

cmd_rollback() {
  local target="${1:-}"
  check_service
  local current_rev
  current_rev="$(current_task_def | sed 's/.*://')"

  if [ -z "$target" ]; then
    cmd_list
    echo
    read -r -p "Informe a REVISÃO para o rollback: " target
  fi
  [[ "$target" =~ ^[0-9]+$ ]] || die "revisão inválida: '$target'."
  [ "$target" != "$current_rev" ] || die "a revisão $target já está em uso."

  aws ecs describe-task-definition --task-definition "${TASK_FAMILY}:${target}" >/dev/null 2>&1 ||
    die "revisão ${TASK_FAMILY}:${target} não existe."

  log "Rollback: ${TASK_FAMILY}:${current_rev} -> ${TASK_FAMILY}:${target}"
  aws ecs update-service --cluster "$CLUSTER" --service "$SERVICE" \
    --task-definition "${TASK_FAMILY}:${target}" >/dev/null
  wait_stable
  log "Rollback concluído para ${TASK_FAMILY}:${target}."
}

case "${1:-}" in
  deploy)   cmd_deploy "${2:-}" ;;
  list)     cmd_list ;;
  rollback) cmd_rollback "${2:-}" ;;
  *)        usage ;;
esac
