#!/usr/bin/env bash
# ============================================================================
#  deploy-wireguard.sh
#  Provisiona uma EC2 na AWS rodando WireGuard via wg-easy (docker-compose),
#  com IP elástico, key pair (.pem baixada localmente) e Security Group mínimo.
#  O admin da UI é pré-criado headless (INIT_*); o 1º cliente você cria na UI.
#
#  Pré-requisitos locais: AWS CLI v2, openssh client. (WSL, Git Bash ou CloudShell.)
#  Pré-requisitos na conta: VPC + subnet pública já existentes.
#
#  Uso:
#     cp .env.example .env   # e preencha
#     ./deploy-wireguard.sh
# ============================================================================
set -euo pipefail

# ----------------------------------------------------------------------------
# 0) Helpers
# ----------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${SCRIPT_DIR}/.env"

c_info='\033[0;36m'; c_ok='\033[0;32m'; c_warn='\033[0;33m'; c_err='\033[0;31m'; c_off='\033[0m'
log()  { echo -e "${c_info}[*]${c_off} $*"; }
ok()   { echo -e "${c_ok}[+]${c_off} $*"; }
warn() { echo -e "${c_warn}[!]${c_off} $*"; }
die()  { echo -e "${c_err}[x]${c_off} $*" >&2; exit 1; }

# ----------------------------------------------------------------------------
# 1) Carrega .env
# ----------------------------------------------------------------------------
[ -f "$ENV_FILE" ] || die "Arquivo .env não encontrado. Rode: cp .env.example .env  e preencha."
set -a; # shellcheck disable=SC1090
source "$ENV_FILE"; set +a

# Variáveis AWS_* vazias (exportadas pelo `set -a` ao ler o .env) confundem o
# AWS CLI — ex.: AWS_PROFILE="" causa "The config profile () could not be found".
# Removemos as que estiverem vazias.
[ -n "${AWS_PROFILE:-}" ]           || unset AWS_PROFILE
[ -n "${AWS_SESSION_TOKEN:-}" ]     || unset AWS_SESSION_TOKEN
[ -n "${AWS_ACCESS_KEY_ID:-}" ]     || unset AWS_ACCESS_KEY_ID
[ -n "${AWS_SECRET_ACCESS_KEY:-}" ] || unset AWS_SECRET_ACCESS_KEY

# Defaults para opcionais
INSTANCE_TYPE="${INSTANCE_TYPE:-t3.small}"
ROOT_VOLUME_GB="${ROOT_VOLUME_GB:-30}"
KEY_NAME="${KEY_NAME:-wireguard-key}"
PROJECT_NAME="${PROJECT_NAME:-wireguard-wgeasy}"
WG_EASY_IMAGE="${WG_EASY_IMAGE:-ghcr.io/wg-easy/wg-easy:15}"
WG_PORT="${WG_PORT:-51820}"
UI_PORT="${UI_PORT:-51821}"
WG_ADMIN_USER="${WG_ADMIN_USER:-admin}"
WG_ADMIN_PASSWORD="${WG_ADMIN_PASSWORD:-password1234}"
WG_DEFAULT_DNS="${WG_DEFAULT_DNS:-1.1.1.1}"
WG_IPV4_CIDR="${WG_IPV4_CIDR:-10.8.0.0/24}"
WG_FULL_TUNNEL="${WG_FULL_TUNNEL:-true}"
WG_DISABLE_IPV6="${WG_DISABLE_IPV6:-true}"
OUTPUT_DIR="${OUTPUT_DIR:-./out}"

# Validações obrigatórias
: "${AWS_REGION:?defina AWS_REGION no .env}"
: "${VPC_ID:?defina VPC_ID no .env}"
: "${SUBNET_ID:?defina SUBNET_ID no .env}"
: "${ADMIN_CIDR:?defina ADMIN_CIDR no .env}"
[[ "$ADMIN_CIDR" == *"/"* ]] || { warn "ADMIN_CIDR sem máscara; assumindo /32"; ADMIN_CIDR="${ADMIN_CIDR}/32"; }
# wg-easy exige senha >= 12 caracteres (senão não loga)
[ "${#WG_ADMIN_PASSWORD}" -ge 12 ] || die "WG_ADMIN_PASSWORD precisa ter >= 12 caracteres (atual: ${#WG_ADMIN_PASSWORD})."

# Allowed IPs do cliente conforme o modo de túnel (IPv6 desabilitado por padrão)
if [ "$WG_FULL_TUNNEL" = "true" ]; then INIT_ALLOWED_IPS="0.0.0.0/0"; else INIT_ALLOWED_IPS="$WG_IPV4_CIDR"; fi

# ----------------------------------------------------------------------------
# 2) Autenticação AWS + wrapper do AWS CLI + caminhos
#    Prioridade: chaves de acesso do .env > profile nomeado > cadeia padrão.
# ----------------------------------------------------------------------------
AWS_ARGS=(--region "$AWS_REGION")
if [ -n "${AWS_ACCESS_KEY_ID:-}" ] && [ -n "${AWS_SECRET_ACCESS_KEY:-}" ]; then
  export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
  [ -n "${AWS_SESSION_TOKEN:-}" ] && export AWS_SESSION_TOKEN
  AWS_AUTH_MODE="chaves de acesso (.env)"
elif [ -n "${AWS_PROFILE:-}" ]; then
  AWS_ARGS+=(--profile "$AWS_PROFILE")
  AWS_AUTH_MODE="profile '${AWS_PROFILE}'"
else
  AWS_AUTH_MODE="cadeia de credenciais padrão do AWS CLI"
fi
aws() { command aws "${AWS_ARGS[@]}" "$@"; }

mkdir -p "$OUTPUT_DIR"
PEM_FILE="${OUTPUT_DIR}/${KEY_NAME}.pem"
UD_FILE="${OUTPUT_DIR}/userdata.sh"
STATE_FILE="${OUTPUT_DIR}/state.env"
TS_TAG="ResourceType=%s,Tags=[{Key=Project,Value=${PROJECT_NAME}},{Key=Name,Value=${PROJECT_NAME}}]"

: > "$STATE_FILE"
state() { echo "$1=$2" >> "$STATE_FILE"; }
state PROJECT_NAME "$PROJECT_NAME"
state AWS_REGION   "$AWS_REGION"
[ -n "${AWS_PROFILE:-}" ] && state AWS_PROFILE "$AWS_PROFILE"

# ----------------------------------------------------------------------------
# 3) Pré-flight checks
# ----------------------------------------------------------------------------
log "Verificando dependências e credenciais (${AWS_AUTH_MODE})..."
command -v aws >/dev/null || die "AWS CLI não encontrado no PATH."
command -v ssh >/dev/null || die "ssh não encontrado no PATH."
ACCOUNT="$(aws sts get-caller-identity --query Account --output text)" \
  || die "Credenciais AWS inválidas. Confira AWS_ACCESS_KEY_ID/AWS_SECRET_ACCESS_KEY no .env."
ok "Autenticado na conta AWS ${ACCOUNT} (região ${AWS_REGION})."

log "Validando VPC e subnet..."
aws ec2 describe-vpcs --vpc-ids "$VPC_ID" >/dev/null 2>&1 \
  || die "VPC ${VPC_ID} não encontrada na região ${AWS_REGION}."
SUBNET_VPC="$(aws ec2 describe-subnets --subnet-ids "$SUBNET_ID" \
  --query 'Subnets[0].VpcId' --output text 2>/dev/null)" \
  || die "Subnet ${SUBNET_ID} não encontrada."
[ "$SUBNET_VPC" = "$VPC_ID" ] || die "Subnet ${SUBNET_ID} não pertence à VPC ${VPC_ID}."

# Best-effort: a subnet é pública? (tem rota para um IGW?)
RT_ID="$(aws ec2 describe-route-tables \
  --filters "Name=association.subnet-id,Values=${SUBNET_ID}" \
  --query 'RouteTables[0].RouteTableId' --output text 2>/dev/null || echo None)"
if [ "$RT_ID" = "None" ] || [ -z "$RT_ID" ]; then
  RT_ID="$(aws ec2 describe-route-tables \
    --filters "Name=vpc-id,Values=${VPC_ID}" "Name=association.main,Values=true" \
    --query 'RouteTables[0].RouteTableId' --output text 2>/dev/null || echo None)"
fi
if [ "$RT_ID" != "None" ] && [ -n "$RT_ID" ]; then
  HAS_IGW="$(aws ec2 describe-route-tables --route-table-ids "$RT_ID" \
    --query "RouteTables[0].Routes[?starts_with(GatewayId || '', 'igw-')] | [0].GatewayId" \
    --output text 2>/dev/null || echo None)"
  [ "$HAS_IGW" != "None" ] && [ -n "$HAS_IGW" ] \
    && ok "Subnet parece pública (rota via ${HAS_IGW})." \
    || warn "Não encontrei rota para IGW na subnet — confirme que ela é PÚBLICA."
else
  warn "Não consegui localizar a route table da subnet — confirme que ela é PÚBLICA."
fi

# ----------------------------------------------------------------------------
# 4) Key pair  (baixa o .pem localmente)
# ----------------------------------------------------------------------------
if aws ec2 describe-key-pairs --key-names "$KEY_NAME" >/dev/null 2>&1; then
  warn "Key pair '${KEY_NAME}' já existe na AWS."
  [ -f "$PEM_FILE" ] || die "Key pair existe na AWS mas o arquivo ${PEM_FILE} não está aqui. \
Apague a key na AWS ou traga o .pem para continuar."
  state KEY_REUSED "true"
else
  log "Criando key pair '${KEY_NAME}' e salvando ${PEM_FILE}..."
  aws ec2 create-key-pair --key-name "$KEY_NAME" \
    --tag-specifications "$(printf "$TS_TAG" key-pair)" \
    --query 'KeyMaterial' --output text > "$PEM_FILE"
  chmod 400 "$PEM_FILE"
  ok "Chave privada salva em ${PEM_FILE} (permissão 400)."
fi
state KEY_NAME "$KEY_NAME"

# ----------------------------------------------------------------------------
# 5) Elastic IP  (alocado ANTES do SG para liberar o próprio EIP nas regras,
#    e antes do boot para já entrar no INIT_HOST do wg-easy)
# ----------------------------------------------------------------------------
log "Alocando Elastic IP..."
ALLOC_ID="$(aws ec2 allocate-address --domain vpc \
  --tag-specifications "$(printf "$TS_TAG" elastic-ip)" \
  --query 'AllocationId' --output text)"
ELASTIC_IP="$(aws ec2 describe-addresses --allocation-ids "$ALLOC_ID" \
  --query 'Addresses[0].PublicIp' --output text)"
state ALLOC_ID "$ALLOC_ID"
state ELASTIC_IP "$ELASTIC_IP"
ok "Elastic IP ${ELASTIC_IP} (${ALLOC_ID})."

# ----------------------------------------------------------------------------
# 6) Security Group
# ----------------------------------------------------------------------------
SG_NAME="${PROJECT_NAME}-sg"
SG_ID="$(aws ec2 describe-security-groups \
  --filters "Name=group-name,Values=${SG_NAME}" "Name=vpc-id,Values=${VPC_ID}" \
  --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null || echo None)"
if [ "$SG_ID" = "None" ] || [ -z "$SG_ID" ]; then
  log "Criando Security Group '${SG_NAME}'..."
  SG_ID="$(aws ec2 create-security-group \
    --group-name "$SG_NAME" \
    --description "WireGuard + wg-easy (${PROJECT_NAME})" \
    --vpc-id "$VPC_ID" \
    --tag-specifications "$(printf "$TS_TAG" security-group)" \
    --query 'GroupId' --output text)"
  log "Adicionando regras de ingress (SSH+UI liberados p/ ${ADMIN_CIDR} e ${ELASTIC_IP}/32)..."
  aws ec2 authorize-security-group-ingress --group-id "$SG_ID" --ip-permissions \
    "IpProtocol=tcp,FromPort=22,ToPort=22,IpRanges=[{CidrIp=${ADMIN_CIDR},Description='SSH admin'},{CidrIp=${ELASTIC_IP}/32,Description='SSH via Elastic IP'}]" \
    "IpProtocol=tcp,FromPort=${UI_PORT},ToPort=${UI_PORT},IpRanges=[{CidrIp=${ADMIN_CIDR},Description='wg-easy UI'},{CidrIp=${ELASTIC_IP}/32,Description='UI via Elastic IP'}]" \
    "IpProtocol=udp,FromPort=${WG_PORT},ToPort=${WG_PORT},IpRanges=[{CidrIp=0.0.0.0/0,Description='WireGuard'}]" \
    >/dev/null
  ok "Security Group ${SG_ID} criado (SSH+UI -> ${ADMIN_CIDR} + ${ELASTIC_IP}/32; WireGuard udp/${WG_PORT} -> 0.0.0.0/0)."
else
  warn "Security Group '${SG_NAME}' já existe (${SG_ID}) — reutilizando."
fi
state SG_ID "$SG_ID"

# ----------------------------------------------------------------------------
# 7) AMI Ubuntu 24.04 LTS (parâmetro público da Canonical via SSM)
# ----------------------------------------------------------------------------
log "Resolvendo AMI do Ubuntu 24.04 LTS..."
AMI_ID="$(aws ssm get-parameters \
  --names /aws/service/canonical/ubuntu/server/24.04/stable/current/amd64/hvm/ebs-gp3/ami-id \
  --query 'Parameters[0].Value' --output text)"
[ -n "$AMI_ID" ] && [ "$AMI_ID" != "None" ] || die "Falha ao resolver a AMI do Ubuntu."
ok "AMI: ${AMI_ID}"

# ----------------------------------------------------------------------------
# 8) Gera o user-data (bootstrap docker + wg-easy)
#    Config entra como variáveis (com aspas escapadas) no topo; o corpo
#    (heredoc com aspas simples) as referencia em runtime na instância.
# ----------------------------------------------------------------------------
log "Gerando user-data (bootstrap docker + wg-easy)..."
sq() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }  # single-quote seguro
{
  echo "#!/usr/bin/env bash"
  echo "WG_EASY_IMAGE=$(sq "$WG_EASY_IMAGE")"
  echo "WG_PORT=$(sq "$WG_PORT")"
  echo "UI_PORT=$(sq "$UI_PORT")"
  echo "WG_ADMIN_USER=$(sq "$WG_ADMIN_USER")"
  echo "WG_ADMIN_PASSWORD=$(sq "$WG_ADMIN_PASSWORD")"
  echo "WG_DEFAULT_DNS=$(sq "$WG_DEFAULT_DNS")"
  echo "WG_IPV4_CIDR=$(sq "$WG_IPV4_CIDR")"
  echo "INIT_ALLOWED_IPS=$(sq "$INIT_ALLOWED_IPS")"
  echo "WG_DISABLE_IPV6=$(sq "$WG_DISABLE_IPV6")"
  echo "ELASTIC_IP=$(sq "$ELASTIC_IP")"
} > "$UD_FILE"

cat >> "$UD_FILE" <<'USERDATA'
set -euxo pipefail
exec > /var/log/wg-bootstrap.log 2>&1
export DEBIAN_FRONTEND=noninteractive

apt-get update -y
apt-get install -y ca-certificates curl

# --- Docker Engine + plugin compose ---
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "$VERSION_CODENAME") stable" \
  > /etc/apt/sources.list.d/docker.list
apt-get update -y
apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
systemctl enable --now docker

# --- IP forwarding no host (wg-easy também seta no container) ---
echo "net.ipv4.ip_forward=1" > /etc/sysctl.d/99-wg.conf
sysctl -p /etc/sysctl.d/99-wg.conf

# --- docker-compose do wg-easy (config 100% via env / INIT_*) ---
mkdir -p /opt/wg-easy && cd /opt/wg-easy
{ set +x; } 2>/dev/null   # não ecoar a senha no log
cat > docker-compose.yml <<EOF2
services:
  wg-easy:
    image: ${WG_EASY_IMAGE}
    container_name: wg-easy
    environment:
      - INIT_ENABLED=true
      - INIT_USERNAME=${WG_ADMIN_USER}
      - INIT_PASSWORD=${WG_ADMIN_PASSWORD}
      - INIT_HOST=${ELASTIC_IP}
      - INIT_PORT=${WG_PORT}
      - INIT_DNS=${WG_DEFAULT_DNS}
      - INIT_IPV4_CIDR=${WG_IPV4_CIDR}
      - INIT_ALLOWED_IPS=${INIT_ALLOWED_IPS}
      - INSECURE=true
      - DISABLE_IPV6=${WG_DISABLE_IPV6}
    volumes:
      - etc_wireguard:/etc/wireguard
      - /lib/modules:/lib/modules:ro
    ports:
      - "${WG_PORT}:51820/udp"
      - "${UI_PORT}:51821/tcp"
    cap_add:
      - NET_ADMIN
      - SYS_MODULE
    sysctls:
      - net.ipv4.ip_forward=1
      - net.ipv4.conf.all.src_valid_mark=1
    restart: unless-stopped
volumes:
  etc_wireguard:
EOF2
set -x

docker compose up -d

# --- Aguarda a UI responder (pull da imagem + INIT) ---
for i in $(seq 1 60); do
  code=$(curl -s -o /dev/null -w '%{http_code}' "http://localhost:${UI_PORT}/" || true)
  if [ -n "$code" ] && [ "$code" != "000" ]; then break; fi
  sleep 5
done
touch /opt/wg-easy/.bootstrap-done
USERDATA

# ----------------------------------------------------------------------------
# 9) Sobe a EC2
# ----------------------------------------------------------------------------
log "Lançando a instância EC2 (${INSTANCE_TYPE})..."
INSTANCE_ID="$(aws ec2 run-instances \
  --image-id "$AMI_ID" \
  --instance-type "$INSTANCE_TYPE" \
  --key-name "$KEY_NAME" \
  --security-group-ids "$SG_ID" \
  --subnet-id "$SUBNET_ID" \
  --block-device-mappings "DeviceName=/dev/sda1,Ebs={VolumeSize=${ROOT_VOLUME_GB},VolumeType=gp3,DeleteOnTermination=true}" \
  --user-data "file://${UD_FILE}" \
  --tag-specifications "$(printf "$TS_TAG" instance)" "$(printf "$TS_TAG" volume)" \
  --query 'Instances[0].InstanceId' --output text)"
state INSTANCE_ID "$INSTANCE_ID"
ok "Instância ${INSTANCE_ID} criada. Aguardando estado 'running'..."
aws ec2 wait instance-running --instance-ids "$INSTANCE_ID"

# ----------------------------------------------------------------------------
# 10) Associa o Elastic IP + desabilita source/dest check (roteamento da VPN)
# ----------------------------------------------------------------------------
log "Associando Elastic IP e desabilitando source/dest check..."
aws ec2 associate-address --instance-id "$INSTANCE_ID" --allocation-id "$ALLOC_ID" >/dev/null
aws ec2 modify-instance-attribute --instance-id "$INSTANCE_ID" --no-source-dest-check
ok "Elastic IP ${ELASTIC_IP} associado a ${INSTANCE_ID}."

# ----------------------------------------------------------------------------
# 11) Aguarda SSH + bootstrap concluir
# ----------------------------------------------------------------------------
SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
          -o ConnectTimeout=10 -o LogLevel=ERROR -i "$PEM_FILE")

log "Aguardando SSH em ${ELASTIC_IP} (boot da instância)..."
for i in $(seq 1 60); do
  if ssh "${SSH_OPTS[@]}" "ubuntu@${ELASTIC_IP}" true 2>/dev/null; then break; fi
  sleep 10
  [ "$i" -eq 60 ] && die "Timeout aguardando SSH."
done
ok "SSH disponível."

log "Aguardando o bootstrap (instalar docker + subir wg-easy)..."
log "  Acompanhe se quiser:"
log "  ssh -i ${PEM_FILE} ubuntu@${ELASTIC_IP} 'tail -f /var/log/wg-bootstrap.log'"
BOOT_OK=false
for i in $(seq 1 90); do  # ~15 min
  if ssh "${SSH_OPTS[@]}" "ubuntu@${ELASTIC_IP}" "test -f /opt/wg-easy/.bootstrap-done" 2>/dev/null; then
    BOOT_OK=true; break
  fi
  sleep 10
done
[ "$BOOT_OK" = true ] || die "Timeout aguardando o bootstrap. Veja /var/log/wg-bootstrap.log na instância."
ok "wg-easy no ar."

# ----------------------------------------------------------------------------
# 12) Resumo
# ----------------------------------------------------------------------------
echo
echo "============================================================"
ok   "Deploy concluído!"
echo "============================================================"
echo "  Instância .....: ${INSTANCE_ID} (${INSTANCE_TYPE})"
echo "  Elastic IP ....: ${ELASTIC_IP}"
echo "  Security Group : ${SG_ID}"
echo
echo "  Chave SSH .....: ${PEM_FILE}"
echo "  SSH ...........: ssh -i ${PEM_FILE} ubuntu@${ELASTIC_IP}"
echo
echo "  UI wg-easy ....: http://${ELASTIC_IP}:${UI_PORT}   (somente de ${ADMIN_CIDR} e do próprio EIP)"
echo "  Login UI ......: ${WG_ADMIN_USER} / ${WG_ADMIN_PASSWORD}"
echo "  WireGuard .....: udp/${WG_PORT}  (aberto a 0.0.0.0/0)"
echo "  Tunnel ........: $([ "$WG_FULL_TUNNEL" = true ] && echo 'full-tunnel (allowed IPs 0.0.0.0/0)' || echo 'split-tunnel')"
echo
echo "  Próximo passo: acesse a UI, faça login, clique em 'New Client',"
echo "  dê um nome e baixe o .conf ou escaneie o QR code no app WireGuard."
echo
echo "  State (p/ destroy): ${STATE_FILE}"
echo "  Para destruir tudo: ./destroy-wireguard.sh"
echo "============================================================"
