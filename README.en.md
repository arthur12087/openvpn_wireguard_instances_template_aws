[Português](README.md) | **English**

# VPN Instances Template (AWS)

Templates to provision VPN instances on **AWS** with a single `bash` script + AWS
CLI (no Terraform). Each solution lives in its own folder, following the same
pattern: EC2 Ubuntu 24.04 + Elastic IP + Docker, SSH key pair downloaded locally,
a minimal Security Group, and all variables coming from a `.env`.

## Modules

| Folder | Stack | UI / Login | Client |
|---|---|---|---|
| **[openvpn/](openvpn/README.en.md)** | OpenVPN + [ovpn-admin](https://github.com/palark/ovpn-admin) | UI with **no** native auth (protected by the Security Group only) | `.ovpn` downloaded by the script |
| **[wireguard/](wireguard/README.en.md)** | WireGuard + [wg-easy](https://github.com/wg-easy/wg-easy) | **native** login (admin/password) | created in the UI (QR code / `.conf`) |

Each folder has its own `README.md`, `.env.example`, `deploy-*.sh` and
`destroy-*.sh`.

## Prerequisites (common)

- An **AWS account** with an existing **VPC** and **public subnet**.
- IAM **access keys** (Access Key ID + Secret) with EC2 permissions.
- On your machine: `bash`, **AWS CLI v2** and **OpenSSH** (use WSL/Git Bash/CloudShell on Windows).

## Quick start

```bash
cd openvpn      # or: cd wireguard
cp .env.example .env
# fill in the .env (AWS keys, VPC_ID, SUBNET_ID, ADMIN_CIDR...)
./deploy-openvpn.sh      # or ./deploy-wireguard.sh
```

## Security

- The root `.gitignore` already protects `.env`, `out/`, `*.pem`, `*.ovpn` and
  `state.env` (recursive patterns, covering the subfolders). **Do not** commit secrets.
- In both modules the UI is **restricted to your IP** via the Security Group.
  Do not expose the UI ports to `0.0.0.0/0`.
- Use **least-privilege** IAM credentials and rotate them after use.

## Which one to choose?

- **WireGuard (wg-easy)**: faster, simpler, native UI login, great for personal/
  team use. Recommended in most cases.
- **OpenVPN (ovpn-admin)**: useful when you need TCP/443 to traverse restrictive
  networks, or you already have an OpenVPN ecosystem.
