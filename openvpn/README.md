**Português** | [English](README.en.md)

# OpenVPN + ovpn-admin na AWS (EC2 + Docker Compose)

Provisiona, com um único script, uma instância **EC2** rodando **OpenVPN** e a
UI **[palark/ovpn-admin](https://github.com/palark/ovpn-admin)** via
`docker-compose`, com **Elastic IP**, **key pair SSH** (baixada localmente) e um
**Security Group** mínimo. Ao final, cria o usuário VPN inicial e **baixa o
arquivo `.ovpn`** pronto para conectar.

> ⚠️ **Leia a seção [Segurança](#-segurança) antes de usar.** O `ovpn-admin`
> **não tem autenticação de tela** — a proteção da UI depende inteiramente do
> Security Group restrito ao seu IP.

---

## Arquitetura

```
   Você (ADMIN_CIDR)                          Clientes VPN (qualquer lugar)
        │  SSH 22 / UI 8080  (restrito)            │  UDP 1194 (aberto)
        ▼                                          ▼
┌──────────────────────────── EC2 (Ubuntu 24.04) ───────────────────────────┐
│  Elastic IP                                                                 │
│  ┌───────────────────────────── docker compose ──────────────────────────┐ │
│  │  openvpn (NET_ADMIN)  ── porta 1194/udp, mgmt 127.0.0.1:8989           │ │
│  │  ovpn-admin (UI 8080) ── network_mode: service:openvpn                 │ │
│  │  volumes: easyrsa (PKI), ccd                                           │ │
│  └────────────────────────────────────────────────────────────────────────┘
└─────────────────────────────────────────────────────────────────────────────┘
```

## Pré-requisitos

**Conta AWS** (recursos já existentes):
- Uma **VPC** e uma **subnet pública** (com rota `0.0.0.0/0 → Internet Gateway`)
- Um par de **chaves de acesso** IAM (Access Key ID + Secret) com permissão de EC2

**Ferramentas na sua máquina** — `bash`, **AWS CLI v2** e **OpenSSH** (`ssh`/`scp`):

<details><summary><b>Linux</b> (Debian/Ubuntu — para Fedora/RHEL use <code>dnf</code>)</summary>

```bash
sudo apt update && sudo apt install -y openssh-client curl unzip
# AWS CLI v2 (instalador oficial):
curl "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o awscliv2.zip
unzip awscliv2.zip && sudo ./aws/install
aws --version
```
</details>

<details><summary><b>macOS</b></summary>

```bash
# Via Homebrew (https://brew.sh) — OpenSSH já vem no macOS:
brew install awscli
# Alternativa: instalador oficial
curl "https://awscli.amazonaws.com/AWSCLIV2.pkg" -o AWSCLIV2.pkg
sudo installer -pkg AWSCLIV2.pkg -target /
aws --version
```
</details>

<details><summary><b>Windows</b></summary>

Rode num shell `bash`: **WSL** (recomendado), **Git Bash** ou **AWS CloudShell**.
```powershell
wsl --install          # depois siga os passos de Linux acima dentro do WSL
# AWS CLI v2 (nativo Windows): https://awscli.amazonaws.com/AWSCLIV2.msi
```
</details>

> 🔑 A autenticação do AWS CLI usa as **chaves de acesso** do `.env`
> (`AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY`). Não é preciso rodar
> `aws configure`.

## Uso

> Rode os comandos a partir desta pasta (`openvpn/`).

```bash
cd openvpn

# 1) Configure as variáveis
cp .env.example .env
#    edite o .env: chaves de acesso AWS, VPC_ID, SUBNET_ID, ADMIN_CIDR, região...
#    Descubra seu IP:  curl -s https://checkip.amazonaws.com

# 2) Provisione
chmod +x deploy-openvpn.sh destroy-openvpn.sh
./deploy-openvpn.sh

# 3) Saídas geradas em ./out:
#    - openvpn-key.pem   (chave SSH)
#    - admin.ovpn        (config do cliente VPN)
```

### Conectar na VPN
1. Importe `out/admin.ovpn` no seu cliente OpenVPN (OpenVPN Connect, Tunnelblick, `openvpn --config`).
2. Quando pedir usuário/senha, use **`admin` / `password123`** (valores do `.env`).

### Acessar a UI do ovpn-admin
- `http://<ELASTIC_IP>:8080` — acessível **somente** do `ADMIN_CIDR` configurado.
- Crie/revogue usuários e baixe novos `.ovpn` pela interface.

### SSH na instância
```bash
ssh -i out/openvpn-key.pem ubuntu@<ELASTIC_IP>
tail -f /var/log/ovpn-bootstrap.log    # log do provisionamento
```

### Destruir tudo
```bash
./destroy-openvpn.sh                    # instância, EIP e SG
DELETE_KEY=true ./destroy-openvpn.sh    # apaga também a key pair
```

## Variáveis (`.env`)

| Variável | Obrigatória | Default | Descrição |
|---|:---:|---|---|
| `AWS_REGION` | ✅ | — | Região AWS |
| `AWS_ACCESS_KEY_ID` | ✅ | — | Chave de acesso IAM |
| `AWS_SECRET_ACCESS_KEY` | ✅ | — | Segredo da chave de acesso IAM |
| `AWS_SESSION_TOKEN` | | — | Só p/ credenciais temporárias (STS/SSO) |
| `AWS_PROFILE` | | — | Perfil nomeado (alternativa às chaves) |
| `VPC_ID` | ✅ | — | VPC existente |
| `SUBNET_ID` | ✅ | — | Subnet **pública** existente |
| `ADMIN_CIDR` | ✅ | — | Seu IP `/32` — libera SSH + UI |
| `INSTANCE_TYPE` | | `t3.small` | Tipo da EC2 |
| `ROOT_VOLUME_GB` | | `30` | Tamanho do disco (gp3) |
| `KEY_NAME` | | `openvpn-key` | Nome da key pair / arquivo `.pem` |
| `PROJECT_NAME` | | `openvpn-ovpnadmin` | Prefixo de nome e tag `Project` |
| `VPN_PROTO` | | `udp` | `udp` ou `tcp` |
| `VPN_PORT` | | `1194` | Porta externa do túnel |
| `VPN_FULL_TUNNEL` | | `true` | `true` = full-tunnel; `false` = split-tunnel |
| `VPN_USER` | | `admin` | Usuário VPN inicial |
| `VPN_PASSWORD` | | `password123` | Senha VPN inicial |
| `OVPN_ADMIN_PORT` | | `8080` | Porta da UI |
| `OVPN_ADMIN_REPO` | | repo palark | Repositório clonado |
| `OUTPUT_DIR` | | `./out` | Pasta das saídas |

## Security Group (portas)

| Porta | Proto | Origem | Finalidade |
|---:|:---:|:---|:---|
| 22 | TCP | `ADMIN_CIDR` + `EIP/32` | SSH administrativo |
| 8080 | TCP | `ADMIN_CIDR` + `EIP/32` | UI ovpn-admin |
| 1194 | UDP | `0.0.0.0/0` | Túnel OpenVPN |
| todas | all | egress | Saída |

O **Elastic IP** é liberado em SSH/UI porque, em full-tunnel, o tráfego de um
cliente conectado sai mascarado pelo próprio EIP — assim você acessa a UI/SSH
mesmo estando dentro da VPN.

## 🔒 Segurança

- **A UI do ovpn-admin não tem login.** O próprio projeto declara que *"is not
  implemented with security in mind"* e deve rodar apenas em redes confiáveis.
  Aqui ela é protegida **só** pelo Security Group restrito ao `ADMIN_CIDR`.
  **Nunca** libere a porta `8080` para `0.0.0.0/0`.
- **`password123` é fraca** — troque assim que possível (na UI ou recriando o
  usuário). A senha trafega no `user-data` e fica no `users.db` da instância.
- **`out/` contém segredos** (`.pem` e `.ovpn`). Já está no `.gitignore`; não
  faça commit nem compartilhe.
- **O `.env` contém suas chaves de acesso AWS** — também está no `.gitignore`.
  Use uma chave de **acesso mínimo** (apenas EC2/SSM necessários) e rotacione/
  revogue após o uso. Nunca commite nem compartilhe o `.env`.
- Seu IP público mudou? Atualize a regra do SG (a do `ADMIN_CIDR`) ou rode o
  deploy novamente após `destroy`.

## Notas técnicas

- **Full-tunnel** (padrão, `VPN_FULL_TUNNEL=true`): todo o tráfego do cliente
  sai pela VPN (`push "redirect-gateway def1 bypass-dhcp"`) + DNS `1.1.1.1`.
  Para isso, o script habilita `ip_forward` **dentro do container** (via
  `docker-compose.override.yaml`), e o `MASQUERADE` do projeto faz o NAT.
  Use `VPN_FULL_TUNNEL=false` para split-tunnel (só a rede `192.168.100.0/24`).
- **`source/dest check` desabilitado** na instância (boa prática para um host
  que roteia tráfego de VPN).
- O `.ovpn` aponta para o **Elastic IP** (definido via `OVPN_SERVER` =
  `<EIP>:<porta>:<proto>`), então sobrevive a stop/start da instância.
- **Custo**: o Elastic IP é grátis enquanto associado a uma instância **em
  execução**; se você parar a instância, a AWS cobra o EIP ocioso.
- Reexecutar o deploy cria **nova instância e novo EIP** — rode
  `./destroy-openvpn.sh` antes para evitar recursos órfãos.
