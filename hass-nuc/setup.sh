#!/usr/bin/env bash

set -Eeuo pipefail

############################################
# CONFIG
############################################

USERNAME="${SUDO_USER:-$USER}"

SSH_PORT="2222"

STATIC_IP="192.168.1.70/24"
GATEWAY="192.168.1.1"
DNS="192.168.1.229"

TIMEZONE="Europe/Madrid"
HOMELAB_REPO="onegambler/homelab-infra"
DOCKHAND_IMAGE="fnsys/dockhand:latest"
DOCKHAND_PORT="3002"

############################################
# HELPERS
############################################

log() {
  echo
  echo "=================================================="
  echo "$1"
  echo "=================================================="
}

require_root() {
  if [[ $EUID -ne 0 ]]; then
    echo "Run with sudo"
    exit 1
  fi
}

require_debian_13() {
  if [[ ! -r /etc/os-release ]]; then
    echo "Cannot identify operating system"
    exit 1
  fi

  . /etc/os-release
  if [[ "${ID:-}" != debian || "${VERSION_ID:-}" != 13 ]]; then
    echo "This setup supports Debian 13 only (detected ${PRETTY_NAME:-unknown})"
    exit 1
  fi
}

require_existing_ssh_key() {
  local authorized_keys="${USER_HOME}/.ssh/authorized_keys"
  if [[ ! -s "${authorized_keys}" ]]; then
    echo "Install an SSH public key in ${authorized_keys} before hardening SSH"
    exit 1
  fi
}

run_as_user() {
  runuser -u "${USERNAME}" -- env HOME="${USER_HOME}" "$@"
}

ensure_github_login() {
  if ! run_as_user gh auth status --hostname github.com >/dev/null 2>&1; then
    if [[ ! -t 0 || ! -t 1 ]]; then
      echo "GitHub CLI is not authenticated for ${USERNAME}, and this script has no interactive terminal."
      echo "Run: sudo -u ${USERNAME} gh auth login --hostname github.com --git-protocol https --web --scopes repo"
      return 1
    fi

    log "Sign in to GitHub as ${USERNAME}"
    run_as_user gh auth login --hostname github.com --git-protocol https --web --scopes repo
  fi

  run_as_user gh auth status --hostname github.com >/dev/null
  run_as_user gh auth setup-git --hostname github.com
}

ensure_homelab_checkout() {
  local origin

  if [[ ! -e "${HOMELAB_REPO_DIR}" ]]; then
    log "Cloning ${HOMELAB_REPO}"
    if ! run_as_user git clone "https://github.com/${HOMELAB_REPO}.git" "${HOMELAB_REPO_DIR}"; then
      echo "Could not clone ${HOMELAB_REPO}; verify GitHub access for ${USERNAME}."
      echo "For a private repository, run: sudo -u ${USERNAME} gh auth refresh --hostname github.com --scopes repo"
      return 1
    fi
    return
  fi

  if [[ ! -d "${HOMELAB_REPO_DIR}/.git" ]]; then
    echo "${HOMELAB_REPO_DIR} exists but is not a Git checkout; leaving it untouched."
    return 1
  fi

  origin="$(run_as_user git -C "${HOMELAB_REPO_DIR}" remote get-url origin)"
  case "${origin%.git}" in
    "https://github.com/${HOMELAB_REPO}"|"git@github.com:${HOMELAB_REPO}"|"ssh://git@github.com/${HOMELAB_REPO}") ;;
    *)
      echo "${HOMELAB_REPO_DIR} has unexpected origin ${origin}; leaving it untouched."
      return 1
      ;;
  esac

  if [[ -n "$(run_as_user git -C "${HOMELAB_REPO_DIR}" status --porcelain)" ]]; then
    echo "${HOMELAB_REPO_DIR} has local changes; commit or stash them before updating."
    return 1
  fi

  log "Updating ${HOMELAB_REPO} checkout"
  run_as_user git -C "${HOMELAB_REPO_DIR}" pull --ff-only
}

deploy_dockhand() {
  local compose_file="/opt/dockhand/compose.yaml"
  local managed_marker="# Managed by hass-nuc/setup.sh"

  if ! ip -o -4 addr show | awk '{ split($4, address, "/"); print address[1] }' | grep -Fxq "${STATIC_IP%/*}"; then
    echo "${STATIC_IP%/*} is not assigned to this host. Configure its DHCP reservation or static address before starting Dockhand."
    return 1
  fi

  mkdir -p /opt/dockhand /opt/conf/dockhand
  if [[ -e "${compose_file}" ]] && [[ "$(head -n 1 "${compose_file}")" != "${managed_marker}" ]]; then
    echo "${compose_file} already exists and is not managed by this script; leaving it untouched."
    return 1
  fi

  cat >"${compose_file}" <<EOF
${managed_marker}
services:
  dockhand:
    image: ${DOCKHAND_IMAGE}
    container_name: dockhand
    restart: unless-stopped
    environment:
      FEAT_API_DOCS: "true"
    ports:
      - "${STATIC_IP%/*}:${DOCKHAND_PORT}:3000"
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock
      - /opt/conf/dockhand:/app/data
      - ${HOMELAB_REPO_DIR}:/app/infra
EOF

  docker compose --project-name dockhand --file "${compose_file}" config --quiet
  docker compose --project-name dockhand --file "${compose_file}" pull
  docker compose --project-name dockhand --file "${compose_file}" up -d

  if [[ "$(docker inspect --format '{{.State.Status}}' dockhand)" != running ]]; then
    echo "Dockhand container did not reach running state. Inspect with: docker compose -f ${compose_file} logs"
    return 1
  fi
}

############################################
# START
############################################

require_root
require_debian_13

if ! id "${USERNAME}" >/dev/null 2>&1; then
  echo "Target user does not exist: ${USERNAME}"
  exit 1
fi

USER_HOME="$(getent passwd "${USERNAME}" | cut -d: -f6)"
if [[ -z "${USER_HOME}" || "${USER_HOME}" != /* ]]; then
  echo "Could not determine an absolute home directory for ${USERNAME}"
  exit 1
fi
HOMELAB_REPO_DIR="${USER_HOME}/homelab-infra"

log "Updating system"

apt update
apt upgrade -y

############################################
# BASE PACKAGES
############################################

log "Installing base packages"

apt install -y \
  ca-certificates \
  curl \
  gh \
  gnupg \
  ufw \
  jq \
  git \
  vim \
  htop \
  net-tools \
  tmux \
  tree \
  unzip \
  wget

timedatectl set-timezone "${TIMEZONE}"

SSH_SERVER_PRESENT=0
if command -v sshd >/dev/null 2>&1 && systemctl list-unit-files ssh.service --no-legend | grep -q '^ssh\.service'; then
  SSH_SERVER_PRESENT=1
fi

############################################
# SSH HARDENING
############################################

if (( SSH_SERVER_PRESENT )); then
  log "Hardening existing SSH server"
  require_existing_ssh_key

  mkdir -p /etc/ssh/sshd_config.d

  cat >/etc/ssh/sshd_config.d/99-custom.conf <<EOF
Port ${SSH_PORT}

PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no

PubkeyAuthentication yes
UsePAM yes

X11Forwarding no

MaxAuthTries 3
ClientAliveInterval 300
ClientAliveCountMax 2
EOF

  sshd -t
  systemctl enable --now ssh
  systemctl restart ssh
else
  log "SSH server not installed; skipping SSH hardening"
fi

############################################
# FIREWALL
############################################

log "Not enabling UFW"

# Docker-published ports can bypass normal UFW input rules. Configure and enable
# a Docker-aware policy after reviewing the separately maintained Compose stack.

############################################
# FAIL2BAN
############################################

if (( SSH_SERVER_PRESENT )); then
  log "Configuring fail2ban for SSH"
  apt install -y fail2ban

  cat >/etc/fail2ban/jail.local <<EOF
[DEFAULT]
bantime = 1h
findtime = 10m
maxretry = 5

[sshd]
enabled = true
port = ${SSH_PORT}
EOF

  systemctl enable --now fail2ban
else
  log "SSH server not installed; skipping fail2ban"
fi

############################################
# DOCKER
############################################

log "Installing Docker"

install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/debian/gpg \
  | gpg --dearmor --yes -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc

cat >/etc/apt/sources.list.d/docker.sources <<EOF
Types: deb
URIs: https://download.docker.com/linux/debian
Suites: trixie
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
EOF

apt update

apt install -y \
  docker-ce \
  docker-ce-cli \
  containerd.io \
  docker-buildx-plugin \
  docker-compose-plugin

systemctl enable --now docker

getent group docker >/dev/null || groupadd docker
usermod -aG docker "${USERNAME}"

############################################
# DOCKER DAEMON CONFIG
############################################

log "Configuring Docker daemon"

mkdir -p /etc/docker

cat >/etc/docker/daemon.json <<EOF
{
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "10m",
    "max-file": "5"
  },
  "live-restore": true,
  "features": {
    "buildkit": true
  }
}
EOF

systemctl restart docker

############################################
# HOMELAB REPOSITORY AND DOCKHAND
############################################

log "Preparing GitHub access and homelab repository"
ensure_github_login
ensure_homelab_checkout

log "Deploying Dockhand"
deploy_dockhand

############################################
# NETWORK
############################################

log "Leaving network configuration unchanged"

echo "Configure the host address, gateway, and DNS in Debian or reserve the address in your router."
echo "Expected host address: ${STATIC_IP}, gateway: ${GATEWAY}, DNS: ${DNS}"

############################################
# DISABLE SLEEP
############################################

log "Disabling sleep"

systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target

############################################
# ALIASES (FULL SET)
############################################

log "Configuring aliases"

ALIASES_FILE="${USER_HOME}/.bash_aliases"

touch "${ALIASES_FILE}"

grep -q "### SERVER ALIASES ###" "${ALIASES_FILE}" || cat >>"${ALIASES_FILE}" <<'EOF'

### SERVER ALIASES ###

############################
# BASIC
############################

alias ll='ls -lah'
alias la='ls -A'
alias l='ls -CF'
alias cls='clear'
alias grep='grep --color=auto'

############################
# SYSTEM
############################

alias update='sudo apt update && sudo apt upgrade -y'
alias cleanup='sudo apt autoremove -y && sudo apt autoclean -y'

alias ports='ss -tulpen'
alias myip='curl -s ifconfig.me'
alias localip='ip -4 addr show scope global'

alias disks='df -h'
alias usage='du -sh * | sort -h'
alias mem='free -h'
alias cpu='htop'

alias psg='ps aux | grep -i'

############################
# SYSTEMD / LOGS
############################

alias sstatus='systemctl status'
alias srestart='sudo systemctl restart'
alias sstart='sudo systemctl start'
alias sstop='sudo systemctl stop'

alias jctl='journalctl -xe'
alias jdocker='journalctl -u docker -f'
alias jssh='journalctl -u ssh -f'

############################
# DOCKER CORE
############################

alias d='docker'
alias dc='docker compose'

alias dps='docker ps'
alias dpsa='docker ps -a'
alias di='docker images'
alias dnet='docker network ls'
alias dvol='docker volume ls'

# Avoid prune commands that can delete persistent container volumes.

############################
# DOCKER COMPOSE
############################

alias dcup='docker compose up -d'
alias dcdown='docker compose down'
alias dcps='docker compose ps'
alias dclogs='docker compose logs -f'
alias dcpull='docker compose pull'
alias dcbuild='docker compose build'
alias dcupd='docker compose up -d --remove-orphans'

############################
# DOCKER HELPERS
############################

dbash() {
  docker exec -it "$(docker ps -qf "name=$1" | head -n1)" bash
}

dsh() {
  docker exec -it "$(docker ps -qf "name=$1" | head -n1)" sh
}

dlogsf() {
  docker logs -f "$(docker ps -qf "name=$1" | head -n1)"
}

drestart() {
  docker restart "$(docker ps -qf "name=$1" | head -n1)"
}

dinspect() {
  docker inspect "$(docker ps -qf "name=$1" | head -n1)"
}

############################
# NAVIGATION
############################

alias cddocker='cd ~/docker'
alias cd..='cd ..'
alias cd...='cd ../..'

EOF

chown "${USERNAME}:${USERNAME}" "${ALIASES_FILE}"

############################################
# FINAL
############################################

log "Setup complete"

echo
echo "IMPORTANT:"
echo "- If SSH was already installed, its port is ${SSH_PORT}"
echo "- Dockhand: http://${STATIC_IP%/*}:${DOCKHAND_PORT}"
echo "- UFW is not enabled; review Docker-published ports and apply a Docker-aware firewall policy"
echo "- The docker group grants root-equivalent access to ${USERNAME}"
echo "- Reboot recommended"
echo "- Log out/in for docker group changes"
echo "- Use: docker compose (not docker-compose)"
echo
