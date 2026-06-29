**Português** | [English](README.en.md)

# VPN Instances Template (AWS)

Templates para provisionar instâncias VPN na **AWS** com um único script `bash`
+ AWS CLI (sem Terraform). Cada solução vive em sua própria pasta, com o mesmo
padrão: EC2 Ubuntu 24.04 + Elastic IP + Docker, key pair SSH baixada localmente,
Security Group mínimo e todas as variáveis vindas de um `.env`.

## Módulos

| Pasta | Stack | UI / Login | Cliente |
|---|---|---|---|
| **[openvpn/](openvpn/)** | OpenVPN + [ovpn-admin](https://github.com/palark/ovpn-admin) | UI **sem** auth nativa (protegida só pelo Security Group) | `.ovpn` baixado pelo script |
| **[wireguard/](wireguard/)** | WireGuard + [wg-easy](https://github.com/wg-easy/wg-easy) | login **nativo** (admin/senha) | criado na UI (QR code / `.conf`) |

Cada pasta tem seu próprio `README.md`, `.env.example`, `deploy-*.sh` e
`destroy-*.sh`.

## Pré-requisitos (comuns)

- **Conta AWS** com uma **VPC** e uma **subnet pública** já existentes.
- **Chaves de acesso** IAM (Access Key ID + Secret) com permissão de EC2.
- Na máquina: `bash`, **AWS CLI v2** e **OpenSSH** (rode no WSL/Git Bash/CloudShell no Windows).

## Início rápido

```bash
cd openvpn      # ou: cd wireguard
cp .env.example .env
# preencha o .env (chaves AWS, VPC_ID, SUBNET_ID, ADMIN_CIDR...)
./deploy-openvpn.sh      # ou ./deploy-wireguard.sh
```

## Segurança

- O `.gitignore` da raiz já protege `.env`, `out/`, `*.pem`, `*.ovpn` e
  `state.env` (padrões recursivos, cobrem as subpastas). **Não** commite segredos.
- Em ambos os módulos a UI fica **restrita ao seu IP** via Security Group. Não
  exponha as portas de UI para `0.0.0.0/0`.
- Use credenciais IAM de **acesso mínimo** e rotacione após o uso.

## Qual escolher?

- **WireGuard (wg-easy)**: mais rápido, mais simples, login nativo na UI, ótimo
  para uso pessoal/equipe. Recomendado na maioria dos casos.
- **OpenVPN (ovpn-admin)**: útil quando você precisa de TCP/443 para atravessar
  redes restritivas, ou já tem um ecossistema OpenVPN.
