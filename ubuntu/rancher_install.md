# Rancher Installation Guide (Ubuntu on AWS EC2 & Local VM)

Supported: Ubuntu 22.04 LTS, 24.04 LTS, and 26.04 LTS (AWS EC2 / KVM / Proxmox / VMware).

---

## 0. Prerequisites & System Sizing

### Minimum Sizing Requirements
Rancher runs an embedded K3s cluster and requires sufficient resources:
- **CPU**: Minimum 2 vCPUs
- **Memory**: Minimum 4 GB RAM (8 GB recommended for stable operation).
  - **AWS EC2**: Use `t3.medium` (4 GB) or `t3.large` (8 GB). *Do NOT use `t2.micro` or `t3.small` (will crash with OOM).*
  - **Local VM**: Allocate at least 2 vCPUs and 4 GB RAM.
- **Disk**: 20 GB+ SSD space.

### Firewall & Security Group Ports
Ensure ports **80** (HTTP) and **443** (HTTPS) are open:
- **AWS EC2**: Add inbound rules in the instance **Security Group** allowing TCP ports `22`, `80`, and `443`.
- **Local VM (UFW Firewall)**: If UFW is active, allow ports to prevent connection drops:
  ```bash
  sudo ufw allow 22/tcp
  sudo ufw allow 80/tcp
  sudo ufw allow 443/tcp
  ```
- **Port Conflict Check**: Verify ports 80/443 are not already occupied (e.g. by Apache/Nginx):
  ```bash
  sudo ss -tulpn | grep -E ':(80|443)\s'
  ```

---

## 1. Ubuntu 26.04 / 24.04 Kernel & Netfilter Prerequisites (Fix iptables NAT Issue)

In Ubuntu 26.04 (and newer Linux kernels), `nftables` is the default backend and legacy `xtables` modules (`ip_tables`, `iptable_nat`) are not loaded automatically. This causes Rancher's embedded K3s / kube-proxy to fail with:
`can't initialize iptables table 'nat': Table does not exist (do you need to insmod?)`

Run the following commands to load and persist all required netfilter modules and bridge settings:

```bash
# Load required netfilter & bridge modules immediately (-a loads all listed modules)
sudo modprobe -a ip_tables iptable_nat iptable_filter iptable_mangle nf_nat nf_conntrack br_netfilter

# Persist modules across reboots
sudo tee /etc/modules-load.d/rancher.conf > /dev/null <<EOF
ip_tables
iptable_nat
iptable_filter
iptable_mangle
nf_nat
nf_conntrack
br_netfilter
EOF

# Configure and apply sysctl network parameters
sudo tee /etc/sysctl.d/rancher.conf > /dev/null <<EOF
net.bridge.bridge-nf-call-iptables = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward = 1
EOF
sudo sysctl --system

# Verify modules are active
lsmod | grep -E 'ip_tables|iptable_nat|br_netfilter'
```

---

## 2. Install Docker Engine (AWS EC2 & Local VM)

- Remove any old/conflicting distribution packages:
```bash
sudo apt-get remove -y docker.io docker-compose docker-doc podman-docker containerd runc 2>/dev/null || true
```

- Add Docker's official repository and GPG key:
```bash
sudo apt-get update
sudo apt-get install -y ca-certificates curl gnupg lsb-release

sudo mkdir -p /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg | sudo gpg --dearmor -o /etc/apt/keyrings/docker.gpg

echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu $(lsb_release -cs) stable" | sudo tee /etc/apt/sources.list.d/docker.list > /dev/null
```

- Install Docker Engine:
```bash
sudo apt-get update
sudo apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

# Enable and start Docker service
sudo systemctl enable --now docker

# Optional: Add current user to docker group to run docker commands without sudo
sudo usermod -aG docker "$USER"
```

---

## 3. Install Rancher (v2.16.x)

- **Primary Command (Recommended with Persistent Volume)**:
  Docker automatically creates `/opt/rancher` if it does not exist.
```bash
sudo docker run -d --name rancher --restart=unless-stopped -p 80:80 -p 443:443 -v /opt/rancher:/var/lib/rancher --privileged rancher/rancher:v2.16.0
```

*(Alternative: Throwaway Test Command without persistent volume - data will be lost if container is removed)*:
```bash
# sudo docker run -d --name rancher --restart=unless-stopped -p 80:80 -p 443:443 --privileged rancher/rancher:v2.16.0
```

- **Retrieve Bootstrap Password**:
  Rancher takes **1 to 2 minutes** to initialize its internal K3s cluster on first boot. Wait for the password to be generated:
```bash
echo "Waiting for Rancher to initialize (1-2 minutes)..."
until sudo docker logs rancher 2>&1 | grep -q "Bootstrap Password:"; do sleep 5; done
sudo docker logs rancher 2>&1 | grep "Bootstrap Password:" | awk '{print $NF}'
```

*(Note: If `/opt/rancher` already contains data from a prior installation, no bootstrap password will be printed. In that case, reset it using: `sudo docker exec -it rancher reset-password`)*

- **Access Rancher UI**:
  Open `https://<YOUR_SERVER_IP>` in your browser (accept the self-signed certificate warning), enter the Bootstrap Password, and set up your admin password and Server URL.
