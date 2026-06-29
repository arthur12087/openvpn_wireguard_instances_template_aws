**Português** | [English](README.en.md)

# WireGuard na AWS (EC2 + wg-easy + Docker)

Provisiona, com um único script, uma instância **EC2** rodando **WireGuard** via
**[wg-easy](https://github.com/wg-easy/wg-easy)** (v15), com **Elastic IP**,
**key pair SSH** (baixada localmente) e um **Security Group** mínimo. O admin da
UI é **pré-criado headless** (variáveis `INIT_*`) — você cai direto no login,
sem wizard.

> Diferente do OpenVPN, o `wg-easy` tem **login nativo** na UI e gerência de
> clientes com **QR code**. Por isso o 1º cliente você cria na própria interface
> (1 clique), em vez de baixar via script.

---

## Pré-requisitos

**Conta AWS** (recursos já existentes):
- Uma **VPC** e uma **subnet pública** (rota `0.0.0.0/0 → Internet Gateway`)
- Um par de **chaves de acesso** IAM (Access Key ID + Secret) com permissão de EC2

**Ferramentas na sua máquina** — `bash`, **AWS CLI v2** e **OpenSSH**. Veja as
instruções de instalação (Linux / macOS / Windows) no
[README do OpenVPN](../openvpn/README.md#pré-requisitos) — são as mesmas.

> 🔑 Autenticação do AWS CLI pelas **chaves de acesso** no `.env`. Não precisa de
> `aws configure`.

## Uso

> Rode os comandos a partir desta pasta (`wireguard/`).

```bash
cd wireguard

# 1) Configure as variáveis
cp .env.example .env
#    edite o .env: chaves de acesso AWS, VPC_ID, SUBNET_ID, ADMIN_CIDR...
#    Descubra seu IP:  curl -s https://checkip.amazonaws.com

# 2) Provisione
chmod +x deploy-wireguard.sh destroy-wireguard.sh
./deploy-wireguard.sh

# 3) Saída gerada em ./out:
#    - wireguard-key.pem   (chave SSH)
```

### Conectar na VPN
1. Acesse a UI: `http://<ELASTIC_IP>:51821` (login **admin / password1234**).
2. Clique em **"New Client"**, dê um nome.
3. **Baixe o `.conf`** ou **escaneie o QR code** no app WireGuard (Windows/macOS/
   Linux/iOS/Android). Pronto — conectou.

### SSH na instância
```bash
ssh -i out/wireguard-key.pem ubuntu@<ELASTIC_IP>
tail -f /var/log/wg-bootstrap.log     # log do provisionamento
cd /opt/wg-easy && docker compose logs -f   # logs do wg-easy
```

### Destruir tudo
```bash
./destroy-wireguard.sh                    # instância, EIP e SG
DELETE_KEY=true ./destroy-wireguard.sh    # apaga também a key pair
```

## Variáveis (`.env`)

| Variável | Obrigatória | Default | Descrição |
|---|:---:|---|---|
| `AWS_REGION` | ✅ | — | Região AWS |
| `AWS_ACCESS_KEY_ID` | ✅ | — | Chave de acesso IAM |
| `AWS_SECRET_ACCESS_KEY` | ✅ | — | Segredo da chave de acesso IAM |
| `AWS_SESSION_TOKEN` | | — | Só p/ credenciais temporárias |
| `AWS_PROFILE` | | — | Perfil nomeado (alternativa às chaves) |
| `VPC_ID` | ✅ | — | VPC existente |
| `SUBNET_ID` | ✅ | — | Subnet **pública** existente |
| `ADMIN_CIDR` | ✅ | — | Seu IP `/32` — libera SSH + UI |
| `INSTANCE_TYPE` | | `t3.small` | Tipo da EC2 |
| `ROOT_VOLUME_GB` | | `30` | Tamanho do disco (gp3) |
| `KEY_NAME` | | `wireguard-key` | Nome da key pair / arquivo `.pem` |
| `PROJECT_NAME` | | `wireguard-wgeasy` | Prefixo de nome e tag `Project` |
| `WG_EASY_IMAGE` | | `ghcr.io/wg-easy/wg-easy:15` | Imagem do wg-easy |
| `WG_PORT` | | `51820` | Porta UDP do túnel |
| `UI_PORT` | | `51821` | Porta TCP da UI |
| `WG_ADMIN_USER` | | `admin` | Login da UI |
| `WG_ADMIN_PASSWORD` | | `password1234` | Senha da UI (**mín. 12 caracteres**) |
| `WG_DEFAULT_DNS` | | `1.1.1.1` | DNS empurrado aos clientes |
| `WG_IPV4_CIDR` | | `10.8.0.0/24` | Faixa interna da VPN |
| `WG_FULL_TUNNEL` | | `true` | `true` = full-tunnel; `false` = split |
| `WG_DISABLE_IPV6` | | `true` | Desabilita IPv6 (subnets AWS IPv4-only) |
| `OUTPUT_DIR` | | `./out` | Pasta das saídas |

## Security Group (portas)

| Porta | Proto | Origem | Finalidade |
|---:|:---:|:---|:---|
| 22 | TCP | `ADMIN_CIDR` + `EIP/32` | SSH administrativo |
| 51821 | TCP | `ADMIN_CIDR` + `EIP/32` | UI wg-easy |
| 51820 | UDP | `0.0.0.0/0` | Túnel WireGuard |
| todas | all | egress | Saída |

## 🔒 Segurança

- A UI é servida em **HTTP** (`INSECURE=true`) e protegida pelo **Security
  Group** restrito ao `ADMIN_CIDR`. O wg-easy tem login nativo, mas **não**
  exponha a `51821` para `0.0.0.0/0`.
- **Senha ≥ 12 caracteres** é obrigatória (o wg-easy rejeita menores — o login
  nem funciona). `password1234` atende o mínimo, mas é fraca; troque na UI.
- **`out/` contém a chave `.pem`** e o **`.env` contém as chaves AWS** — ambos no
  `.gitignore` (raiz). Não commite nem compartilhe. Use credenciais IAM de
  acesso mínimo e rotacione após o uso.

## Notas técnicas

- **wg-easy é imagem pronta**: o script não clona/builda nada — só escreve um
  `docker-compose.yml` parametrizado por env e roda `docker compose up -d`.
- **Setup headless** via `INIT_*` (só aplica no **primeiro boot**, enquanto a
  config não está marcada como "done"): cria o admin, define host (= Elastic IP),
  porta, DNS, faixa IPv4 e allowed IPs.
- **Full-tunnel** (`WG_FULL_TUNNEL=true`): `INIT_ALLOWED_IPS=0.0.0.0/0`. O
  `ip_forward` é habilitado no container (sysctls do compose) e o wg-easy cuida
  do NAT/MASQUERADE. `source/dest check` é desabilitado na instância.
- **IPv6 desabilitado** por padrão (subnets AWS normalmente são IPv4-only). Para
  habilitar, ajuste `WG_DISABLE_IPV6=false` e inclua `::/0` nos allowed IPs.
- **Porta do túnel**: internamente o container escuta `51820/udp`; `WG_PORT`
  define a porta publicada/anunciada. Manter `51820` é o caminho mais simples.
- **Custo**: Elastic IP é grátis enquanto associado a uma instância em execução.
- Reexecutar o deploy cria **nova instância e novo EIP** — rode
  `./destroy-wireguard.sh` antes para evitar recursos órfãos.
