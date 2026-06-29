[Português](README.md) | **English**

# OpenVPN + ovpn-admin on AWS (EC2 + Docker Compose)

Provisions, with a single script, an **EC2** instance running **OpenVPN** and the
**[palark/ovpn-admin](https://github.com/palark/ovpn-admin)** UI via
`docker-compose`, with an **Elastic IP**, an **SSH key pair** (downloaded locally)
and a **minimal Security Group**. At the end, it creates the initial VPN user and
**downloads the `.ovpn` file** ready to connect.

> ⚠️ **Read the [Security](#-security) section before using.** `ovpn-admin` has
> **no login screen** — the UI's protection relies entirely on the Security Group
> being restricted to your IP.

---

## Architecture

```
   You (ADMIN_CIDR)                           VPN clients (anywhere)
        │  SSH 22 / UI 8080  (restricted)          │  UDP 1194 (open)
        ▼                                          ▼
┌──────────────────────────── EC2 (Ubuntu 24.04) ───────────────────────────┐
│  Elastic IP                                                                 │
│  ┌───────────────────────────── docker compose ──────────────────────────┐ │
│  │  openvpn (NET_ADMIN)  ── port 1194/udp, mgmt 127.0.0.1:8989            │ │
│  │  ovpn-admin (UI 8080) ── network_mode: service:openvpn                 │ │
│  │  volumes: easyrsa (PKI), ccd                                           │ │
│  └────────────────────────────────────────────────────────────────────────┘
└─────────────────────────────────────────────────────────────────────────────┘
```

## Prerequisites

**AWS account** (existing resources):
- A **VPC** and a **public subnet** (with a `0.0.0.0/0 → Internet Gateway` route)
- IAM **access keys** (Access Key ID + Secret) with EC2 permissions

**Tools on your machine** — `bash`, **AWS CLI v2** and **OpenSSH** (`ssh`/`scp`):

<details><summary><b>Linux</b> (Debian/Ubuntu — for Fedora/RHEL use <code>dnf</code>)</summary>

```bash
sudo apt update && sudo apt install -y openssh-client curl unzip
# AWS CLI v2 (official installer):
curl "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o awscliv2.zip
unzip awscliv2.zip && sudo ./aws/install
aws --version
```
</details>

<details><summary><b>macOS</b></summary>

```bash
# Via Homebrew (https://brew.sh) — OpenSSH ships with macOS:
brew install awscli
# Alternative: official installer
curl "https://awscli.amazonaws.com/AWSCLIV2.pkg" -o AWSCLIV2.pkg
sudo installer -pkg AWSCLIV2.pkg -target /
aws --version
```
</details>

<details><summary><b>Windows</b></summary>

Run in a `bash` shell: **WSL** (recommended), **Git Bash** or **AWS CloudShell**.
```powershell
wsl --install          # then follow the Linux steps above inside WSL
# AWS CLI v2 (native Windows): https://awscli.amazonaws.com/AWSCLIV2.msi
```
</details>

> 🔑 AWS CLI authentication uses the **access keys** from `.env`
> (`AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY`). No need to run `aws configure`.

## Usage

> Run the commands from this folder (`openvpn/`).

```bash
cd openvpn

# 1) Configure the variables
cp .env.example .env
#    edit the .env: AWS access keys, VPC_ID, SUBNET_ID, ADMIN_CIDR, region...
#    Find your IP:  curl -s https://checkip.amazonaws.com

# 2) Provision
chmod +x deploy-openvpn.sh destroy-openvpn.sh
./deploy-openvpn.sh

# 3) Outputs generated in ./out:
#    - openvpn-key.pem   (SSH key)
#    - admin.ovpn        (VPN client config)
```

### Connect to the VPN
1. Import `out/admin.ovpn` into your OpenVPN client (OpenVPN Connect, Tunnelblick, `openvpn --config`).
2. When prompted for username/password, use **`admin` / `password123`** (the `.env` values).

### Access the ovpn-admin UI
- `http://<ELASTIC_IP>:8080` — reachable **only** from the configured `ADMIN_CIDR`.
- Create/revoke users and download new `.ovpn` files from the interface.

### SSH into the instance
```bash
ssh -i out/openvpn-key.pem ubuntu@<ELASTIC_IP>
tail -f /var/log/ovpn-bootstrap.log    # provisioning log
```

### Destroy everything
```bash
./destroy-openvpn.sh                    # instance, EIP and SG
DELETE_KEY=true ./destroy-openvpn.sh    # also deletes the key pair
```

## Variables (`.env`)

| Variable | Required | Default | Description |
|---|:---:|---|---|
| `AWS_REGION` | ✅ | — | AWS region |
| `AWS_ACCESS_KEY_ID` | ✅ | — | IAM access key |
| `AWS_SECRET_ACCESS_KEY` | ✅ | — | IAM access key secret |
| `AWS_SESSION_TOKEN` | | — | Only for temporary credentials (STS/SSO) |
| `AWS_PROFILE` | | — | Named profile (alternative to keys) |
| `VPC_ID` | ✅ | — | Existing VPC |
| `SUBNET_ID` | ✅ | — | Existing **public** subnet |
| `ADMIN_CIDR` | ✅ | — | Your IP `/32` — opens SSH + UI |
| `INSTANCE_TYPE` | | `t3.small` | EC2 type |
| `ROOT_VOLUME_GB` | | `30` | Disk size (gp3) |
| `KEY_NAME` | | `openvpn-key` | Key pair name / `.pem` file |
| `PROJECT_NAME` | | `openvpn-ovpnadmin` | Name prefix and `Project` tag |
| `VPN_PROTO` | | `udp` | `udp` or `tcp` |
| `VPN_PORT` | | `1194` | External tunnel port |
| `VPN_FULL_TUNNEL` | | `true` | `true` = full-tunnel; `false` = split-tunnel |
| `VPN_USER` | | `admin` | Initial VPN user |
| `VPN_PASSWORD` | | `password123` | Initial VPN password |
| `OVPN_ADMIN_PORT` | | `8080` | UI port |
| `OVPN_ADMIN_REPO` | | palark repo | Cloned repository |
| `OUTPUT_DIR` | | `./out` | Outputs folder |

## Security Group (ports)

| Port | Proto | Source | Purpose |
|---:|:---:|:---|:---|
| 22 | TCP | `ADMIN_CIDR` + `EIP/32` | Admin SSH |
| 8080 | TCP | `ADMIN_CIDR` + `EIP/32` | ovpn-admin UI |
| 1194 | UDP | `0.0.0.0/0` | OpenVPN tunnel |
| all | all | egress | Outbound |

The **Elastic IP** is allowed on SSH/UI because, in full-tunnel, a connected
client's traffic egresses masqueraded behind the EIP itself — so you can reach
the UI/SSH even while inside the VPN.

## 🔒 Security

- **The ovpn-admin UI has no login.** The project itself states it *"is not
  implemented with security in mind"* and should run only on trusted networks.
  Here it is protected **solely** by the Security Group restricted to `ADMIN_CIDR`.
  **Never** open port `8080` to `0.0.0.0/0`.
- **`password123` is weak** — change it as soon as possible (in the UI or by
  recreating the user). The password travels in `user-data` and lives in the
  instance's `users.db`.
- **`out/` holds secrets** (`.pem` and `.ovpn`). It is in `.gitignore`; do not
  commit or share it.
- **The `.env` holds your AWS access keys** — also in `.gitignore`. Use a
  **least-privilege** key (only the required EC2/SSM) and rotate/revoke it after
  use. Never commit or share the `.env`.
- Did your public IP change? Update the SG rule (the `ADMIN_CIDR` one) or run the
  deploy again after `destroy`.

## Technical notes

- **Full-tunnel** (default, `VPN_FULL_TUNNEL=true`): all client traffic exits
  through the VPN (`push "redirect-gateway def1 bypass-dhcp"`) + DNS `1.1.1.1`.
  For this, the script enables `ip_forward` **inside the container** (via
  `docker-compose.override.yaml`), and the project's `MASQUERADE` does the NAT.
  Use `VPN_FULL_TUNNEL=false` for split-tunnel (only the `192.168.100.0/24` network).
- **`source/dest check` disabled** on the instance (best practice for a host that
  routes VPN traffic).
- The `.ovpn` points to the **Elastic IP** (set via `OVPN_SERVER` =
  `<EIP>:<port>:<proto>`), so it survives instance stop/start.
- **Cost**: the Elastic IP is free while associated with a **running** instance;
  if you stop the instance, AWS charges for the idle EIP.
- Re-running the deploy creates a **new instance and a new EIP** — run
  `./destroy-openvpn.sh` first to avoid orphaned resources.
