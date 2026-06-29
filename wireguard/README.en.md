[Português](README.md) | **English**

# WireGuard on AWS (EC2 + wg-easy + Docker)

Provisions, with a single script, an **EC2** instance running **WireGuard** via
**[wg-easy](https://github.com/wg-easy/wg-easy)** (v15), with an **Elastic IP**, an
**SSH key pair** (downloaded locally) and a **minimal Security Group**. The UI
admin is **pre-created headlessly** (`INIT_*` variables) — you land straight on the
login, no wizard.

> Unlike OpenVPN, `wg-easy` has a **native login** in the UI and client management
> with **QR codes**. So you create the first client right in the interface
> (1 click), instead of downloading it via script.

---

## Prerequisites

**AWS account** (existing resources):
- A **VPC** and a **public subnet** (with a `0.0.0.0/0 → Internet Gateway` route)
- IAM **access keys** (Access Key ID + Secret) with EC2 permissions

**Tools on your machine** — `bash`, **AWS CLI v2** and **OpenSSH**. See the
installation instructions (Linux / macOS / Windows) in the
[OpenVPN README](../openvpn/README.en.md#prerequisites) — they are the same.

> 🔑 AWS CLI authentication uses the **access keys** in `.env`. No `aws configure`
> needed.

## Usage

> Run the commands from this folder (`wireguard/`).

```bash
cd wireguard

# 1) Configure the variables
cp .env.example .env
#    edit the .env: AWS access keys, VPC_ID, SUBNET_ID, ADMIN_CIDR...
#    Find your IP:  curl -s https://checkip.amazonaws.com

# 2) Provision
chmod +x deploy-wireguard.sh destroy-wireguard.sh
./deploy-wireguard.sh

# 3) Output generated in ./out:
#    - wireguard-key.pem   (SSH key)
```

### Connect to the VPN
1. Open the UI: `http://<ELASTIC_IP>:51821` (login **admin / password1234**).
2. Click **"New Client"**, give it a name.
3. **Download the `.conf`** or **scan the QR code** in the WireGuard app (Windows/
   macOS/Linux/iOS/Android). Done — connected.

### SSH into the instance
```bash
ssh -i out/wireguard-key.pem ubuntu@<ELASTIC_IP>
tail -f /var/log/wg-bootstrap.log     # provisioning log
cd /opt/wg-easy && docker compose logs -f   # wg-easy logs
```

### Destroy everything
```bash
./destroy-wireguard.sh                    # instance, EIP and SG
DELETE_KEY=true ./destroy-wireguard.sh    # also deletes the key pair
```

## Variables (`.env`)

| Variable | Required | Default | Description |
|---|:---:|---|---|
| `AWS_REGION` | ✅ | — | AWS region |
| `AWS_ACCESS_KEY_ID` | ✅ | — | IAM access key |
| `AWS_SECRET_ACCESS_KEY` | ✅ | — | IAM access key secret |
| `AWS_SESSION_TOKEN` | | — | Only for temporary credentials |
| `AWS_PROFILE` | | — | Named profile (alternative to keys) |
| `VPC_ID` | ✅ | — | Existing VPC |
| `SUBNET_ID` | ✅ | — | Existing **public** subnet |
| `ADMIN_CIDR` | ✅ | — | Your IP `/32` — opens SSH + UI |
| `INSTANCE_TYPE` | | `t3.small` | EC2 type |
| `ROOT_VOLUME_GB` | | `30` | Disk size (gp3) |
| `KEY_NAME` | | `wireguard-key` | Key pair name / `.pem` file |
| `PROJECT_NAME` | | `wireguard-wgeasy` | Name prefix and `Project` tag |
| `WG_EASY_IMAGE` | | `ghcr.io/wg-easy/wg-easy:15` | wg-easy image |
| `WG_PORT` | | `51820` | Tunnel UDP port |
| `UI_PORT` | | `51821` | UI TCP port |
| `WG_ADMIN_USER` | | `admin` | UI login |
| `WG_ADMIN_PASSWORD` | | `password1234` | UI password (**min. 12 chars**) |
| `WG_DEFAULT_DNS` | | `1.1.1.1` | DNS pushed to clients |
| `WG_IPV4_CIDR` | | `10.8.0.0/24` | VPN internal range |
| `WG_FULL_TUNNEL` | | `true` | `true` = full-tunnel; `false` = split |
| `WG_DISABLE_IPV6` | | `true` | Disables IPv6 (AWS subnets are usually IPv4-only) |
| `OUTPUT_DIR` | | `./out` | Outputs folder |

## Security Group (ports)

| Port | Proto | Source | Purpose |
|---:|:---:|:---|:---|
| 22 | TCP | `ADMIN_CIDR` + `EIP/32` | Admin SSH |
| 51821 | TCP | `ADMIN_CIDR` + `EIP/32` | wg-easy UI |
| 51820 | UDP | `0.0.0.0/0` | WireGuard tunnel |
| all | all | egress | Outbound |

## 🔒 Security

- The UI is served over **HTTP** (`INSECURE=true`) and protected by the
  **Security Group** restricted to `ADMIN_CIDR`. wg-easy has a native login, but
  **do not** expose `51821` to `0.0.0.0/0`.
- A **password ≥ 12 characters** is mandatory (wg-easy rejects shorter ones — login
  won't even work). `password1234` meets the minimum but is weak; change it in the UI.
- **`out/` holds the `.pem` key** and the **`.env` holds the AWS keys** — both in
  the (root) `.gitignore`. Do not commit or share them. Use least-privilege IAM
  credentials and rotate them after use.

## Technical notes

- **wg-easy is a prebuilt image**: the script clones/builds nothing — it just
  writes an env-parameterized `docker-compose.yml` and runs `docker compose up -d`.
- **Headless setup** via `INIT_*` (only applies on the **first boot**, while the
  config is not marked "done"): creates the admin, sets host (= Elastic IP), port,
  DNS, IPv4 range and allowed IPs.
- **Full-tunnel** (`WG_FULL_TUNNEL=true`): `INIT_ALLOWED_IPS=0.0.0.0/0`. The
  `ip_forward` is enabled in the container (compose sysctls) and wg-easy handles
  the NAT/MASQUERADE. `source/dest check` is disabled on the instance.
- **IPv6 disabled** by default (AWS subnets are usually IPv4-only). To enable it,
  set `WG_DISABLE_IPV6=false` and include `::/0` in the allowed IPs.
- **Tunnel port**: internally the container listens on `51820/udp`; `WG_PORT`
  defines the published/advertised port. Keeping `51820` is the simplest path.
- **Cost**: the Elastic IP is free while associated with a running instance.
- Re-running the deploy creates a **new instance and a new EIP** — run
  `./destroy-wireguard.sh` first to avoid orphaned resources.
