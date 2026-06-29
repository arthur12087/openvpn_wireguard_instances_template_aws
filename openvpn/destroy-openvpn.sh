#!/usr/bin/env bash
# ============================================================================
#  destroy-openvpn.sh
#  Remove TODOS os recursos criados pelo deploy-openvpn.sh:
#  instância EC2, Elastic IP, Security Group e (opcionalmente) a key pair.
#
#  Usa o arquivo de estado ${OUTPUT_DIR}/state.env gerado no deploy.
#  Fallback: localiza recursos pela tag Project=${PROJECT_NAME}.
# ============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${SCRIPT_DIR}/.env"

c_info='\033[0;36m'; c_ok='\033[0;32m'; c_warn='\033[0;33m'; c_err='\033[0;31m'; c_off='\033[0m'
log()  { echo -e "${c_info}[*]${c_off} $*"; }
ok()   { echo -e "${c_ok}[+]${c_off} $*"; }
warn() { echo -e "${c_warn}[!]${c_off} $*"; }
die()  { echo -e "${c_err}[x]${c_off} $*" >&2; exit 1; }

# Carrega .env (para região/perfil/output) e o state.env (IDs)
[ -f "$ENV_FILE" ] && { set -a; source "$ENV_FILE"; set +a; }
OUTPUT_DIR="${OUTPUT_DIR:-./out}"
KEY_NAME="${KEY_NAME:-openvpn-key}"
PROJECT_NAME="${PROJECT_NAME:-openvpn-ovpnadmin}"
STATE_FILE="${OUTPUT_DIR}/state.env"
[ -f "$STATE_FILE" ] && { set -a; source "$STATE_FILE"; set +a; }

# Variáveis AWS_* vazias (exportadas pelo `set -a`) confundem o AWS CLI —
# ex.: AWS_PROFILE="" causa "The config profile () could not be found".
[ -n "${AWS_PROFILE:-}" ]           || unset AWS_PROFILE
[ -n "${AWS_SESSION_TOKEN:-}" ]     || unset AWS_SESSION_TOKEN
[ -n "${AWS_ACCESS_KEY_ID:-}" ]     || unset AWS_ACCESS_KEY_ID
[ -n "${AWS_SECRET_ACCESS_KEY:-}" ] || unset AWS_SECRET_ACCESS_KEY

: "${AWS_REGION:?defina AWS_REGION no .env}"
# Autenticação: chaves de acesso do .env > profile > cadeia padrão
AWS_ARGS=(--region "$AWS_REGION")
if [ -n "${AWS_ACCESS_KEY_ID:-}" ] && [ -n "${AWS_SECRET_ACCESS_KEY:-}" ]; then
  export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
  [ -n "${AWS_SESSION_TOKEN:-}" ] && export AWS_SESSION_TOKEN
elif [ -n "${AWS_PROFILE:-}" ]; then
  AWS_ARGS+=(--profile "$AWS_PROFILE")
fi
aws() { command aws "${AWS_ARGS[@]}" "$@"; }

# Fallback por tag, caso o state.env não tenha os IDs
find_by_tag() {  # $1 = ec2 describe-* resource
  case "$1" in
    instance)
      aws ec2 describe-instances \
        --filters "Name=tag:Project,Values=${PROJECT_NAME}" "Name=instance-state-name,Values=pending,running,stopping,stopped" \
        --query 'Reservations[].Instances[].InstanceId' --output text ;;
    sg)
      aws ec2 describe-security-groups \
        --filters "Name=tag:Project,Values=${PROJECT_NAME}" \
        --query 'SecurityGroups[].GroupId' --output text ;;
    eip)
      aws ec2 describe-addresses \
        --filters "Name=tag:Project,Values=${PROJECT_NAME}" \
        --query 'Addresses[].AllocationId' --output text ;;
  esac
}

INSTANCE_ID="${INSTANCE_ID:-$(find_by_tag instance)}"
SG_ID="${SG_ID:-$(find_by_tag sg)}"
ALLOC_ID="${ALLOC_ID:-$(find_by_tag eip)}"

echo "Recursos a remover (projeto '${PROJECT_NAME}', região ${AWS_REGION}):"
echo "  Instância .....: ${INSTANCE_ID:-<nenhuma>}"
echo "  Elastic IP ....: ${ALLOC_ID:-<nenhum>}"
echo "  Security Group : ${SG_ID:-<nenhum>}"
echo "  Key pair ......: ${KEY_NAME} (use DELETE_KEY=true para apagar também)"
echo
read -r -p "Confirmar destruição? (digite 'yes'): " CONFIRM
[ "$CONFIRM" = "yes" ] || die "Cancelado."

# 1) Termina a(s) instância(s)
if [ -n "${INSTANCE_ID:-}" ] && [ "$INSTANCE_ID" != "None" ]; then
  log "Terminando instância(s) ${INSTANCE_ID}..."
  aws ec2 terminate-instances --instance-ids $INSTANCE_ID >/dev/null
  aws ec2 wait instance-terminated --instance-ids $INSTANCE_ID
  ok "Instância(s) terminada(s)."
fi

# 2) Libera o Elastic IP (após terminar, já se desassocia sozinho)
if [ -n "${ALLOC_ID:-}" ] && [ "$ALLOC_ID" != "None" ]; then
  log "Liberando Elastic IP ${ALLOC_ID}..."
  for a in $ALLOC_ID; do aws ec2 release-address --allocation-id "$a" || warn "Falha ao liberar ${a}"; done
  ok "Elastic IP liberado."
fi

# 3) Apaga o Security Group (precisa não estar mais em uso)
if [ -n "${SG_ID:-}" ] && [ "$SG_ID" != "None" ]; then
  log "Removendo Security Group ${SG_ID}..."
  for s in $SG_ID; do
    for try in 1 2 3 4 5; do
      if aws ec2 delete-security-group --group-id "$s" 2>/dev/null; then break; fi
      warn "SG ainda em uso, aguardando... ($try/5)"; sleep 10
    done
  done
  ok "Security Group removido."
fi

# 4) Key pair (opcional)
if [ "${DELETE_KEY:-false}" = "true" ]; then
  log "Removendo key pair ${KEY_NAME} (AWS + .pem local)..."
  aws ec2 delete-key-pair --key-name "$KEY_NAME" || warn "Falha ao apagar key pair na AWS."
  rm -f "${OUTPUT_DIR}/${KEY_NAME}.pem"
  ok "Key pair removida."
else
  warn "Key pair '${KEY_NAME}' mantida. Para apagar: DELETE_KEY=true ./destroy-openvpn.sh"
fi

rm -f "$STATE_FILE"
ok "Destruição concluída."
