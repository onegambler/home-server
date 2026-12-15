#!/usr/bin/env bash

set -Eeuo pipefail

############################################
# CONFIGURATION
############################################

USERNAME="${SUDO_USER:-$USER}"

SSH_PORT="22"

MOUNT_UUID=""
MOUNT_POINT="/mnt/extHD"

CONFIG_BASE="${MOUNT_POINT}/raspberrypi/configs"

DOWNLOADER_IP="192.168.1.64"
DOCKHAND_IP="192.168.1.70"
HAWSER_PORT="2376"
HAWSER_STACKS_DIR="/opt/hawser/stacks"
HAWSER_ENV_FILE="/etc/hawser/hawser.env"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
HAWSER_COMPOSE_FILE="${SCRIPT_DIR}/hawser/compose.yaml"
HAWSER_TOKEN=""

NFS_NETWORK="192.168.1.0/24"

TIMEZONE="Europe/Madrid"

############################################
# HELPERS
############################################

log() {
  echo
  echo "=================================================="
  echo "$1"
  echo "=================================================="
}

backup_file() {
  local file="$1"

  if [[ -f "$file" ]]; then
    cp "$file" "${file}.bak.$(date +%s)"
  fi
}

require_root() {
  if [[ $EUID -ne 0 ]]; then
    echo "Please run with sudo"
    exit 1
  fi

  if ! getent passwd "${USERNAME}" >/dev/null; then
    echo "ERROR: User '${USERNAME}' does not exist. Run with sudo from the intended account."
    exit 1
  fi

  if [[ "$(id -u "${USERNAME}")" -eq 0 ]]; then
    echo "ERROR: Run with sudo from the intended non-root account so its files and Docker access are configured."
    exit 1
  fi
}

select_external_filesystem() {
  if [[ ! -t 0 ]]; then
    echo "ERROR: Filesystem selection needs an interactive terminal."
    exit 1
  fi

  local root_uuid line device device_type filesystem uuid label size mounted_at
  local selection confirm index i fstab_mount
  local -a candidates=() candidate_uuids=()

  root_uuid="$(findmnt -n -o UUID / 2>/dev/null || true)"

  while IFS= read -r line; do
    read -r device device_type filesystem uuid <<<"${line}"

    [[ "${device_type}" == "part" || "${device_type}" == "disk" ]] || continue
    [[ "${filesystem}" == "ext4" && -n "${uuid}" && "${uuid}" != "-" ]] || continue
    [[ "${uuid}" != "${root_uuid}" ]] || continue

    mounted_at="$(findmnt -rn -S "UUID=${uuid}" -o TARGET 2>/dev/null | head -n1 || true)"
    if [[ -n "${mounted_at}" && "${mounted_at}" != "${MOUNT_POINT}" ]]; then
      continue
    fi

    label="$(blkid -s LABEL -o value "${device}" 2>/dev/null || true)"
    size="$(lsblk -dnro SIZE "${device}" 2>/dev/null || true)"
    candidates+=("${device}  UUID=${uuid}  size=${size:-unknown}  label=${label:-none}")
    candidate_uuids+=("${uuid}")
  done < <(lsblk -rpn -o NAME,TYPE,FSTYPE,UUID)

  if (( ${#candidates[@]} == 0 )); then
    echo "ERROR: No unmounted ext4 filesystem candidates found (excluding the root filesystem)."
    exit 1
  fi

  echo "External filesystem candidates:"
  for ((i = 0; i < ${#candidates[@]}; i++)); do
    printf '  %d) %s\n' "$((i + 1))" "${candidates[i]}"
  done

  selection=1
  if (( ${#candidates[@]} > 1 )); then
    read -r -p "Select the external filesystem [1-${#candidates[@]}]: " selection
    if [[ ! "${selection}" =~ ^[0-9]+$ ]] || (( selection < 1 || selection > ${#candidates[@]} )); then
      echo "ERROR: Invalid filesystem selection."
      exit 1
    fi
  fi

  index=$((selection - 1))
  echo "Selected: ${candidates[index]}"
  read -r -p "Add this filesystem to /etc/fstab at ${MOUNT_POINT}? [y/N] " confirm
  if [[ ! "${confirm}" =~ ^[Yy]([Ee][Ss])?$ ]]; then
    echo "No filesystem selected; exiting without continuing setup."
    exit 1
  fi

  MOUNT_UUID="${candidate_uuids[index]}"
  fstab_mount="$(awk -v source="UUID=${MOUNT_UUID}" '$1 == source { print $2; exit }' /etc/fstab)"
  if [[ -n "${fstab_mount}" && "${fstab_mount}" != "${MOUNT_POINT}" ]]; then
    echo "ERROR: UUID ${MOUNT_UUID} is already configured at ${fstab_mount}."
    exit 1
  fi
}

load_hawser_token() {
  local token confirm

  if [[ -f "${HAWSER_ENV_FILE}" ]]; then
    chown root:root "${HAWSER_ENV_FILE}"
    chmod 600 "${HAWSER_ENV_FILE}"
    token="$(sed -nE 's/^HAWSER_TOKEN=([[:xdigit:]]{64})$/\1/p' "${HAWSER_ENV_FILE}" | head -n1)"
  else
    token=""
  fi

  if [[ ! "${token}" =~ ^[[:xdigit:]]{64}$ ]]; then
    if [[ ! -t 0 ]]; then
      echo "ERROR: Create a 64-character hex Hawser token in Dockhand, then run setup from a terminal."
      exit 1
    fi

    read -r -s -p "Paste the 64-character hex Hawser token configured in Dockhand: " token
    echo
    if [[ ! "${token}" =~ ^[[:xdigit:]]{64}$ ]]; then
      echo "ERROR: Hawser token must be exactly 64 hexadecimal characters."
      exit 1
    fi

    read -r -s -p "Confirm Hawser token: " confirm
    echo
    if [[ "${token}" != "${confirm}" ]]; then
      echo "ERROR: Hawser tokens do not match."
      exit 1
    fi
  fi

  HAWSER_TOKEN="${token}"
}

write_hawser_env() {
  install -d -o root -g root -m 0700 "$(dirname -- "${HAWSER_ENV_FILE}")"
  umask 077
  printf 'HAWSER_TOKEN=%s\n' "${HAWSER_TOKEN}" >"${HAWSER_ENV_FILE}"
  chown root:root "${HAWSER_ENV_FILE}"
  chmod 600 "${HAWSER_ENV_FILE}"
}

############################################
# START
############################################

require_root

. /etc/os-release
if [[ "${ID:-}" != "debian" || "${VERSION_ID:-}" != "13" ]]; then
  echo "ERROR: This setup targets Debian 13 (trixie); found ${PRETTY_NAME:-unknown OS}."
  exit 1
fi

select_external_filesystem

if [[ ! -f "${HAWSER_COMPOSE_FILE}" ]]; then
  echo "ERROR: Hawser Compose file not found: ${HAWSER_COMPOSE_FILE}"
  exit 1
fi

if ! ip -o -4 addr show | grep -Fq " ${DOWNLOADER_IP}/"; then
  echo "ERROR: Downloader IP ${DOWNLOADER_IP} is not assigned to this host."
  exit 1
fi

load_hawser_token

log "Updating Debian 13"

apt update
apt upgrade -y
apt autoremove -y

############################################
# PACKAGES
############################################

log "Installing packages"

apt install -y \
  ca-certificates \
  curl \
  fail2ban \
  git \
  gnupg \
  htop \
  iftop \
  iotop \
  jq \
  lsb-release \
  net-tools \
  nfs-kernel-server \
  nvme-cli \
  smartmontools \
  tmux \
  tree \
  ufw \
  unzip \
  vim \
  wget

############################################
# TIMEZONE
############################################

log "Setting timezone"

timedatectl set-timezone "${TIMEZONE}"

############################################
# SSH HARDENING
############################################

log "Configuring SSH"

mkdir -p /etc/ssh/sshd_config.d

PASSWORD_AUTH="yes"
USER_HOME="$(getent passwd "${USERNAME}" | cut -d: -f6)"
AUTHORIZED_KEYS="${USER_HOME}/.ssh/authorized_keys"
if [[ -s "${AUTHORIZED_KEYS}" ]] && ssh-keygen -l -f "${AUTHORIZED_KEYS}" >/dev/null 2>&1; then
  PASSWORD_AUTH="no"
  echo "Valid SSH keys found for ${USERNAME}; password authentication will be disabled."
else
  echo "No valid SSH keys found for ${USERNAME}; password authentication will remain enabled."
fi

backup_file /etc/ssh/sshd_config.d/99-custom.conf

cat >/etc/ssh/sshd_config.d/99-custom.conf <<EOF
Port ${SSH_PORT}

PermitRootLogin no
PasswordAuthentication ${PASSWORD_AUTH}
KbdInteractiveAuthentication ${PASSWORD_AUTH}
ChallengeResponseAuthentication no

PubkeyAuthentication yes
UsePAM yes

X11Forwarding no

MaxAuthTries 3

ClientAliveInterval 300
ClientAliveCountMax 2
EOF

sshd -t

systemctl restart ssh

############################################
# FAIL2BAN
############################################

log "Configuring fail2ban"

cat >/etc/fail2ban/jail.local <<EOF
[DEFAULT]
bantime = 1h
findtime = 10m
maxretry = 5

[sshd]
enabled = true
port = ${SSH_PORT}
EOF

systemctl enable fail2ban
systemctl restart fail2ban

############################################
# DOCKER
############################################

log "Installing Docker for Debian"

install -m 0755 -d /etc/apt/keyrings

curl -fsSL https://download.docker.com/linux/debian/gpg \
  -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc

cat >/etc/apt/sources.list.d/docker.sources <<EOF
Types: deb
URIs: https://download.docker.com/linux/debian
Suites: ${VERSION_CODENAME}
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
EOF

apt update

apt install -y \
  containerd.io \
  docker-buildx-plugin \
  docker-ce \
  docker-ce-cli \
  docker-compose-plugin

systemctl enable docker
systemctl start docker

if ! getent group docker >/dev/null; then
  groupadd docker
fi

usermod -aG docker "${USERNAME}"

############################################
# DOCKER DAEMON
############################################

log "Configuring Docker daemon"

mkdir -p /etc/docker
backup_file /etc/docker/daemon.json

cat >/etc/docker/daemon.json <<EOF
{
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "10m",
    "max-file": "5"
  },
  "features": {
    "buildkit": true
  },
  "live-restore": true
}
EOF

systemctl restart docker

############################################
# STORAGE
############################################

log "Configuring storage"

mkdir -p "${MOUNT_POINT}"

FSTAB_MOUNT="$(awk -v source="UUID=${MOUNT_UUID}" '$1 == source { print $2; exit }' /etc/fstab)"
if [[ -n "${FSTAB_MOUNT}" && "${FSTAB_MOUNT}" != "${MOUNT_POINT}" ]]; then
  echo "ERROR: UUID ${MOUNT_UUID} is already configured at ${FSTAB_MOUNT}."
  exit 1
elif [[ -z "${FSTAB_MOUNT}" ]]; then
  cat >>/etc/fstab <<EOF

UUID=${MOUNT_UUID} ${MOUNT_POINT} ext4 defaults,nofail 0 2
EOF
fi

if mountpoint -q "${MOUNT_POINT}" && [[ "$(findmnt -n -o UUID --target "${MOUNT_POINT}")" != "${MOUNT_UUID}" ]]; then
  echo "ERROR: Another filesystem is already mounted at ${MOUNT_POINT}."
  exit 1
fi

mount -a

if ! mountpoint -q "${MOUNT_POINT}" || [[ "$(findmnt -n -o UUID --target "${MOUNT_POINT}")" != "${MOUNT_UUID}" ]]; then
  echo "ERROR: Expected filesystem UUID ${MOUNT_UUID} is not mounted at ${MOUNT_POINT}."
  exit 1
fi

mkdir -p "${CONFIG_BASE}"

chown -R "${USERNAME}:${USERNAME}" "${CONFIG_BASE}"

############################################
# HAWSER
############################################

log "Starting Hawser for Dockhand"

write_hawser_env
install -d -o root -g root -m 0700 "${HAWSER_STACKS_DIR}"
docker compose --env-file "${HAWSER_ENV_FILE}" -f "${HAWSER_COMPOSE_FILE}" config --quiet
docker compose --env-file "${HAWSER_ENV_FILE}" -f "${HAWSER_COMPOSE_FILE}" pull
docker compose --env-file "${HAWSER_ENV_FILE}" -f "${HAWSER_COMPOSE_FILE}" up -d

############################################
# FIREWALL
############################################

log "Allowing SSH and Dockhand access to Hawser"

ufw default deny incoming
ufw default allow outgoing
ufw allow "${SSH_PORT}/tcp"
ufw allow from "${DOCKHAND_IP}" to "${DOWNLOADER_IP}" port "${HAWSER_PORT}" proto tcp
# Docker-published container ports bypass UFW; these rules protect host services.
ufw --force enable

if ss -H -ltn 'sport = :2375' | grep -q .; then
  echo "ERROR: Port 2375 is still listening. Remove the Docker TCP listener from its systemd override before finishing setup."
  exit 1
fi

############################################
# NFS
############################################

# log "Configuring NFS"

# backup_file /etc/exports

# EXPORT_LINE="${MOUNT_POINT} ${NFS_NETWORK}(rw,sync,no_subtree_check)"

# grep -qF "${EXPORT_LINE}" /etc/exports || echo "${EXPORT_LINE}" >>/etc/exports

# exportfs -ra

# systemctl enable nfs-server
# systemctl restart nfs-server

############################################
# DISABLE SUSPEND
############################################

log "Disabling suspend"

systemctl mask \
  sleep.target \
  suspend.target \
  hibernate.target \
  hybrid-sleep.target

############################################
# ALIASES
############################################

log "Configuring aliases"

ALIASES_FILE="/home/${USERNAME}/.bash_aliases"

touch "${ALIASES_FILE}"

grep -q "### SERVER ALIASES ###" "${ALIASES_FILE}" || cat >>"${ALIASES_FILE}" <<'EOF'

### SERVER ALIASES ###

############################
# GENERAL
############################

alias ll='ls -lah'
alias la='ls -A'
alias l='ls -CF'
alias cls='clear'

############################
# SYSTEM
############################

alias update='sudo apt update && sudo apt upgrade -y'
alias cleanup='sudo apt autoremove -y && sudo apt autoclean -y'

alias ports='ss -tulpen'
alias myip='curl -s ifconfig.me'

alias disks='df -h'
alias mem='free -h'

############################
# DOCKER
############################

alias d='docker'
alias dc='docker compose'

alias dps='docker ps'
alias dpsa='docker ps -a'

alias di='docker images'

alias dprune='docker system prune -af --volumes'

alias dcup='docker compose up -d'
alias dcdown='docker compose down'
alias dcps='docker compose ps'
alias dclogs='docker compose logs -f'
alias dcpull='docker compose pull'

dbash() {
  docker exec -it "$(docker ps -qf "name=$1" | head -n1)" bash
}

dsh() {
  docker exec -it "$(docker ps -qf "name=$1" | head -n1)" sh
}

dlogsf() {
  docker logs -f "$(docker ps -qf "name=$1" | head -n1)"
}

############################
# SYSTEMD
############################

alias sstatus='systemctl status'
alias srestart='sudo systemctl restart'

alias jdocker='journalctl -u docker -f'

############################
# DIRECTORIES
############################

alias cdconfigs='cd /mnt/extHD/raspberrypi/configs'

EOF

chown "${USERNAME}:${USERNAME}" "${ALIASES_FILE}"

############################################
# SMART MONITORING
############################################

log "Enabling SMART monitoring"

systemctl enable smartmontools || true
systemctl start smartmontools || true

############################################
# FINAL
############################################

log "Setup complete"

echo
echo "IMPORTANT:"
echo
echo "- Reboot recommended"
echo "- SSH now runs on port ${SSH_PORT}"
echo "- Log out/in for docker group changes"
echo "- Docker Compose command is: docker compose"
echo "- Dockhand Hawser endpoint: http://${DOWNLOADER_IP}:${HAWSER_PORT}"
echo
