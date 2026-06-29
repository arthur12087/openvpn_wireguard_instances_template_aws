#!/usr/bin/env bash
# ============================================================================
#  deploy-openvpn.sh
#  Provisiona uma EC2 na AWS rodando OpenVPN + ovpn-admin (via docker-compose),
#  com IP elástico, key pair (.pem baixada localmente) e Security Group mínimo.
#  Ao final, cria o usuário VPN inicial e baixa o arquivo .ovpn do cliente.
#
#  Pré-requisitos locais: AWS CLI v2 configurado, openssh client. (Rode no
#  WSL, Git Bash ou AWS CloudShell.)
#  Pré-requisitos na conta: VPC + subnet pública já existentes.
#
#  Uso:
#     cp .env.example .env   # e preencha
#     ./deploy-openvpn.sh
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
KEY_NAME="${KEY_NAME:-openvpn-key}"
PROJECT_NAME="${PROJECT_NAME:-openvpn-ovpnadmin}"
VPN_PROTO="${VPN_PROTO:-udp}"
VPN_PORT="${VPN_PORT:-1194}"
VPN_USER="${VPN_USER:-admin}"
VPN_PASSWORD="${VPN_PASSWORD:-password123}"
VPN_FULL_TUNNEL="${VPN_FULL_TUNNEL:-true}"
OVPN_ADMIN_PORT="${OVPN_ADMIN_PORT:-8080}"
OVPN_ADMIN_REPO="${OVPN_ADMIN_REPO:-https://github.com/palark/ovpn-admin.git}"
OUTPUT_DIR="${OUTPUT_DIR:-./out}"

# Validações obrigatórias
: "${AWS_REGION:?defina AWS_REGION no .env}"
: "${VPC_ID:?defina VPC_ID no .env}"
: "${SUBNET_ID:?defina SUBNET_ID no .env}"
: "${ADMIN_CIDR:?defina ADMIN_CIDR no .env}"
[[ "$VPN_PROTO" == "udp" || "$VPN_PROTO" == "tcp" ]] || die "VPN_PROTO deve ser 'udp' ou 'tcp' (atual: $VPN_PROTO)"
[[ "$ADMIN_CIDR" == *"/"* ]] || { warn "ADMIN_CIDR sem máscara; assumindo /32"; ADMIN_CIDR="${ADMIN_CIDR}/32"; }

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
OVPN_FILE="${OUTPUT_DIR}/${VPN_USER}.ovpn"
TS_TAG="ResourceType=%s,Tags=[{Key=Project,Value=${PROJECT_NAME}},{Key=Name,Value=${PROJECT_NAME}}]"

# Reinicia o state file deste deploy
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
#    e antes do boot para já entrar no .ovpn do cliente)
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
    --description "OpenVPN + ovpn-admin (${PROJECT_NAME})" \
    --vpc-id "$VPC_ID" \
    --tag-specifications "$(printf "$TS_TAG" security-group)" \
    --query 'GroupId' --output text)"
  log "Adicionando regras de ingress (SSH+UI liberados p/ ${ADMIN_CIDR} e ${ELASTIC_IP}/32)..."
  aws ec2 authorize-security-group-ingress --group-id "$SG_ID" --ip-permissions \
    "IpProtocol=tcp,FromPort=22,ToPort=22,IpRanges=[{CidrIp=${ADMIN_CIDR},Description='SSH admin'},{CidrIp=${ELASTIC_IP}/32,Description='SSH via Elastic IP'}]" \
    "IpProtocol=tcp,FromPort=${OVPN_ADMIN_PORT},ToPort=${OVPN_ADMIN_PORT},IpRanges=[{CidrIp=${ADMIN_CIDR},Description='ovpn-admin UI'},{CidrIp=${ELASTIC_IP}/32,Description='UI via Elastic IP'}]" \
    "IpProtocol=${VPN_PROTO},FromPort=${VPN_PORT},ToPort=${VPN_PORT},IpRanges=[{CidrIp=0.0.0.0/0,Description='OpenVPN'}]" \
    >/dev/null
  ok "Security Group ${SG_ID} criado (SSH+UI -> ${ADMIN_CIDR} + ${ELASTIC_IP}/32; VPN ${VPN_PROTO}/${VPN_PORT} -> 0.0.0.0/0)."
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
# 8) Gera o user-data (bootstrap da instância)
#    As configs entram como variáveis (com aspas escapadas) no topo do script;
#    o corpo (heredoc com aspas simples) as referencia em runtime na instância.
#    Isso evita problemas de escaping de sed com caracteres especiais.
# ----------------------------------------------------------------------------
log "Gerando user-data (bootstrap docker + ovpn-admin)..."
sq() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }  # single-quote seguro
{
  echo "#!/usr/bin/env bash"
  echo "OVPN_ADMIN_REPO=$(sq "$OVPN_ADMIN_REPO")"
  echo "VPN_PORT=$(sq "$VPN_PORT")"
  echo "VPN_PROTO=$(sq "$VPN_PROTO")"
  echo "OVPN_ADMIN_PORT=$(sq "$OVPN_ADMIN_PORT")"
  echo "ELASTIC_IP=$(sq "$ELASTIC_IP")"
  echo "VPN_USER=$(sq "$VPN_USER")"
  echo "VPN_PASSWORD=$(sq "$VPN_PASSWORD")"
  echo "VPN_FULL_TUNNEL=$(sq "$VPN_FULL_TUNNEL")"
} > "$UD_FILE"

cat >> "$UD_FILE" <<'USERDATA'
set -euxo pipefail
exec > /var/log/ovpn-bootstrap.log 2>&1
export DEBIAN_FRONTEND=noninteractive

apt-get update -y
apt-get install -y ca-certificates curl git iptables

# --- Docker Engine + plugin compose ---
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "$VERSION_CODENAME") stable" \
  > /etc/apt/sources.list.d/docker.list
apt-get update -y
apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
systemctl enable --now docker

# --- IP forwarding (roteamento da VPN) ---
echo "net.ipv4.ip_forward=1" > /etc/sysctl.d/99-ovpn.conf
sysctl -p /etc/sysctl.d/99-ovpn.conf

# --- Clona e ajusta o ovpn-admin ---
cd /opt
git clone "${OVPN_ADMIN_REPO}" ovpn-admin
cd ovpn-admin

# Mapeamento de porta do host: 7777:1194 -> <VPN_PORT>:1194/<proto>
sed -i "s|7777:1194|${VPN_PORT}:1194/${VPN_PROTO}|" docker-compose.yaml
# Porta da UI (caso difira de 8080)
sed -i "s|8080:8080|${OVPN_ADMIN_PORT}:8080|" docker-compose.yaml
# 'remote' do cliente: aponta para o Elastic IP / porta / proto
sed -i "s|OVPN_SERVER: \".*\"|OVPN_SERVER: \"${ELASTIC_IP}:${VPN_PORT}:${VPN_PROTO}\"|" docker-compose.yaml
# Protocolo do servidor OpenVPN (configure.sh hardcoda --proto tcp)
sed -i "s|--proto tcp|--proto ${VPN_PROTO}|" setup/configure.sh

# Habilita IP forwarding DENTRO do container openvpn (necessário p/ rotear o
# tráfego da VPN). Usa override file p/ não mexer no compose principal.
cat > docker-compose.override.yaml <<'OVERRIDE'
services:
  openvpn:
    sysctls:
      - net.ipv4.ip_forward=1
OVERRIDE

# Full-tunnel: empurra a rota default para o cliente (todo o tráfego sai pela
# VPN). Em split-tunnel, só a rede da VPN é roteada.
if [ "${VPN_FULL_TUNNEL}" = "true" ]; then
  echo 'push "redirect-gateway def1 bypass-dhcp"' >> setup/openvpn.conf
fi

# Sobe a stack
docker compose -p openvpn-master up -d --build

# --- Aguarda a API do ovpn-admin ficar pronta (build pode demorar) ---
for i in $(seq 1 90); do
  if curl -sf "http://localhost:${OVPN_ADMIN_PORT}/api/users/list" >/dev/null 2>&1; then
    break
  fi
  sleep 10
done

# --- Cria o usuário VPN inicial (sem ecoar a senha no log) ---
{ set +x; } 2>/dev/null
curl -s -X POST "http://localhost:${OVPN_ADMIN_PORT}/api/user/create" \
  --data-urlencode "username=${VPN_USER}" \
  --data-urlencode "password=${VPN_PASSWORD}" || true
# --- Exporta o .ovpn do cliente ---
curl -s -X POST "http://localhost:${OVPN_ADMIN_PORT}/api/user/config/show" \
  --data-urlencode "username=${VPN_USER}" > "/opt/ovpn-admin/${VPN_USER}.ovpn"
set -x

chown ubuntu:ubuntu "/opt/ovpn-admin/${VPN_USER}.ovpn" || true
touch /opt/ovpn-admin/.bootstrap-done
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
# 10) Associa o Elastic IP + desabilita source/dest check (boa prática p/ VPN)
# ----------------------------------------------------------------------------
log "Associando Elastic IP e desabilitando source/dest check..."
aws ec2 associate-address --instance-id "$INSTANCE_ID" --allocation-id "$ALLOC_ID" >/dev/null
aws ec2 modify-instance-attribute --instance-id "$INSTANCE_ID" --no-source-dest-check
ok "Elastic IP ${ELASTIC_IP} associado a ${INSTANCE_ID}."

# ----------------------------------------------------------------------------
# 11) Aguarda SSH + bootstrap concluir, e baixa o .ovpn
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

log "Aguardando o bootstrap (docker build + subir stack + criar usuário)..."
log "  Isso costuma levar de 3 a 8 minutos. Acompanhe se quiser:"
log "  ssh -i ${PEM_FILE} ubuntu@${ELASTIC_IP} 'tail -f /var/log/ovpn-bootstrap.log'"
BOOT_OK=false
for i in $(seq 1 120); do  # ~20 min
  if ssh "${SSH_OPTS[@]}" "ubuntu@${ELASTIC_IP}" "test -f /opt/ovpn-admin/.bootstrap-done" 2>/dev/null; then
    BOOT_OK=true; break
  fi
  sleep 10
done
[ "$BOOT_OK" = true ] || die "Timeout aguardando o bootstrap. Veja /var/log/ovpn-bootstrap.log na instância."
ok "Bootstrap concluído."

log "Baixando o arquivo .ovpn do usuário '${VPN_USER}'..."
scp "${SSH_OPTS[@]}" "ubuntu@${ELASTIC_IP}:/opt/ovpn-admin/${VPN_USER}.ovpn" "$OVPN_FILE" \
  || die "Falha ao baixar o .ovpn."
if [ ! -s "$OVPN_FILE" ] || ! grep -q "remote " "$OVPN_FILE"; then
  warn "O arquivo ${OVPN_FILE} parece vazio/incompleto. Verifique a UI e o log do bootstrap."
else
  ok "Config do cliente salva em ${OVPN_FILE}."
fi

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
echo "  UI ovpn-admin .: http://${ELASTIC_IP}:${OVPN_ADMIN_PORT}   (somente de ${ADMIN_CIDR} e do próprio EIP)"
echo "  VPN ...........: ${VPN_PROTO}/${VPN_PORT}  (aberto a 0.0.0.0/0)"
echo "  Tunnel ........: $([ "$VPN_FULL_TUNNEL" = true ] && echo 'full-tunnel (todo tráfego pela VPN)' || echo 'split-tunnel')"
echo
echo "  Cliente VPN ...: ${OVPN_FILE}"
echo "  Usuário/Senha .: ${VPN_USER} / ${VPN_PASSWORD}"
echo
echo "  State (p/ destroy): ${STATE_FILE}"
echo "  Para destruir tudo: ./destroy-openvpn.sh"
echo "============================================================"
