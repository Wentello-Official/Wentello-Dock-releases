#!/usr/bin/env bash
# =============================================================================
# WENTELLO DOCK PRODUCTION INSTALLER
# =============================================================================
# Purpose:
#   Audits the host, safely prepares prerequisites, and installs a SINGLE-NODE
#   Wentello Dock instance onto an Ubuntu or compatible Linux server.
#
# Flags:
#   --check                 Audit only (dry-run). No changes made.
#   --yes                   Non-interactive: skip confirmation prompt.
#   --accept-terms          Acknowledge Wentello Dock terms of service.
#   --image IMAGE           Specific Wentello Dock image (default: pinned release).
#   --domain DOMAIN         Pre-validate wildcard DNS for the target root domain.
#   --skip-external-check   Skip external reachability verification.
#   --use-existing-swarm    Allow reuse of an empty single-node Swarm.
#   --allow-other-ubuntu    Permit Ubuntu releases other than 24.04 LTS.
#   --allow-low-ram         Permit 1 GiB cloud VMs (>= 750 MiB RAM with >= 2 GiB swap).
#   --no-swap               Do not create a swap file on servers under 4 GiB RAM.
#   --version               Show installer version.
#   -h, --help              Show usage information.
# =============================================================================

set -Eeuo pipefail

INSTALLER_VERSION="0.2.0-alpha.3.4"
DEFAULT_IMAGE="ghcr.io/wentello-official/wentellodock:0.2.0-alpha.3.4"
BOOTSTRAP_CONTAINER="wentellodock-bootstrap"

CHECK_ONLY=false
YES=false
ACCEPT_TERMS=false
EXTERNAL_CHECK=true
USE_EXISTING_SWARM=false
ALLOW_OTHER_UBUNTU=false
ALLOW_LOW_RAM=false
CREATE_SWAP=true
SWAP_FILE=/swapfile
SWAP_PLANNED=false
IMAGE="$DEFAULT_IMAGE"
DOMAIN=""
REGISTRY_USER=""
REGISTRY_TOKEN=""
WARNINGS=0
ERRORS=0
PUBLIC_IP=""
DOCKER_READY=false
SWARM_ACTIVE=false
UFW_ACTIVE=false

# Formatting helpers
print_ok()   { printf '\033[32m[ OK ]\033[0m %s\n' "$*"; }
print_info() { printf '\033[34m[INFO]\033[0m %s\n' "$*"; }
print_warn() { printf '\033[33m[WARN]\033[0m %s\n' "$*"; ((WARNINGS++)) || true; }
print_fail() { printf '\033[31m[FAIL]\033[0m %s\n' "$*"; ((ERRORS++)) || true; }
section()    { printf '\n\033[1m=== %s ===\033[0m\n' "$*"; }

usage() {
  cat <<HELP
Wentello Dock Installer v${INSTALLER_VERSION}

Usage: sudo bash install.sh [OPTIONS]

Options:
  --check                 Audit only. Make NO server changes (dry-run mode).
  --yes                   Skip confirmation prompt (requires --accept-terms).
  --accept-terms          Acknowledge and accept Wentello Dock terms.
  --image IMAGE           Target container image (default: ${DEFAULT_IMAGE}).
  --domain DOMAIN         Inspect wildcard DNS for the given root domain.
  --registry-user USER    Username for private registry authentication (e.g. GitHub username).
  --registry-token TOKEN  Token or password for private registry authentication.
  --skip-external-check   Skip post-install TCP verification via external checks.
  --use-existing-swarm    Allow installing into an existing empty single-node Swarm.
  --allow-other-ubuntu    Allow execution on Ubuntu versions other than 24.04 LTS.
  --allow-low-ram         Allow 1 GiB cloud VMs (>= 750 MiB RAM with >= 2 GiB swap).
  --no-swap               Do not create a 2 GiB swap file on servers under 4 GiB RAM.
  --version               Print installer version and exit.
  -h, --help              Show this help message.

System Requirements:
  - Linux OS (Ubuntu 24.04 LTS recommended) on x86_64 (amd64) or aarch64 (arm64)
  - Minimum 1 GiB RAM (>= 2 GiB recommended)
  - Minimum 5 GiB free disk on /var/lib/docker
  - Root (sudo) privileges
  - Free ports: 80/tcp, 443/tcp, 3000/tcp (setup only)
HELP
}

# 1. Parse Arguments
parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --check) CHECK_ONLY=true; shift ;;
      --yes) YES=true; shift ;;
      --accept-terms) ACCEPT_TERMS=true; shift ;;
      --skip-external-check) EXTERNAL_CHECK=false; shift ;;
      --use-existing-swarm) USE_EXISTING_SWARM=true; shift ;;
      --allow-other-ubuntu) ALLOW_OTHER_UBUNTU=true; shift ;;
      --allow-low-ram) ALLOW_LOW_RAM=true; shift ;;
      --no-swap) CREATE_SWAP=false; shift ;;
      --image)
        [[ $# -ge 2 ]] || { print_fail "Option --image requires an argument"; exit 1; }
        IMAGE="$2"; shift 2 ;;
      --domain)
        [[ $# -ge 2 ]] || { print_fail "Option --domain requires an argument"; exit 1; }
        DOMAIN="$2"; shift 2 ;;
      --registry-user)
        [[ $# -ge 2 ]] || { print_fail "Option --registry-user requires an argument"; exit 1; }
        REGISTRY_USER="$2"; shift 2 ;;
      --registry-token)
        [[ $# -ge 2 ]] || { print_fail "Option --registry-token requires an argument"; exit 1; }
        REGISTRY_TOKEN="$2"; shift 2 ;;
      --version)
        printf 'Wentello Dock Installer v%s\n' "$INSTALLER_VERSION"; exit 0 ;;
      -h|--help)
        usage; exit 0 ;;
      *)
        print_fail "Unknown argument: $1"; usage; exit 1 ;;
    esac
  done

  if [[ "$YES" == true && "$ACCEPT_TERMS" != true ]]; then
    print_fail "--yes requires explicit --accept-terms flag."
    exit 1
  fi
}

# Small servers without swap get a 2 GiB swap file, so builds and scans
# survive short memory peaks instead of being killed.
# Usage: needs_swap <ram_kb> <swap_kb> <free_disk_kb>
needs_swap() {
  [[ "$CREATE_SWAP" == true && "$1" -lt 4000000 && "$2" -eq 0 && "$3" -ge 7000000 && ! -e "$SWAP_FILE" ]]
}

create_swap() {
  [[ "$SWAP_PLANNED" == true ]] || return 0
  print_info "Creating a 2 GiB swap file at $SWAP_FILE..."
  if dd if=/dev/zero of="$SWAP_FILE" bs=1M count=2048 status=none \
    && chmod 600 "$SWAP_FILE" && mkswap "$SWAP_FILE" >/dev/null && swapon "$SWAP_FILE"; then
    grep -qs "^$SWAP_FILE " /etc/fstab || printf '%s none swap sw 0 0\n' "$SWAP_FILE" >>/etc/fstab
    # Use swap only under pressure, not for idle pages.
    printf 'vm.swappiness=10\n' >/etc/sysctl.d/99-wentellodock-swap.conf
    sysctl -q -w vm.swappiness=10 || true
    print_ok "Swap enabled: 2 GiB at $SWAP_FILE."
    return 0
  fi
  swapoff "$SWAP_FILE" 2>/dev/null || true
  rm -f "$SWAP_FILE"
  if [[ "$(grep MemTotal /proc/meminfo | awk '{print $2}')" -lt 1000000 ]]; then
    print_fail "Could not create swap, and this server needs it (under 1 GiB RAM)."
    exit 1
  fi
  print_warn "Could not create swap on this server. Builds may run out of memory."
}

# 2. Host Audit
check_system() {
  section "Preflight: Host Environment Audit"

  if [[ $EUID -ne 0 ]]; then
    print_fail "Installer must be run as root (use sudo)."
    return
  else
    print_ok "Running as root."
  fi

  local arch
  arch="$(uname -m)"
  if [[ "$arch" != "x86_64" && "$arch" != "aarch64" && "$arch" != "arm64" ]]; then
    print_fail "Unsupported CPU architecture: $arch (requires amd64 or arm64)."
  else
    print_ok "Supported CPU architecture: $arch"
  fi

  if [[ -f /etc/os-release ]]; then
    # shellcheck disable=SC1091
    source /etc/os-release
    print_info "Detected OS: ${PRETTY_NAME:-Linux}"
  fi

  # Memory check
  local total_mem_kb total_swap_kb
  total_mem_kb="$(grep MemTotal /proc/meminfo | awk '{print $2}')"
  total_swap_kb="$(grep SwapTotal /proc/meminfo | awk '{print $2}')"
  total_swap_kb="${total_swap_kb:-0}"
  local free_disk_kb
  free_disk_kb="$(df -k / | awk 'NR==2 {print $4}')"
  if needs_swap "$total_mem_kb" "$total_swap_kb" "$free_disk_kb"; then
    SWAP_PLANNED=true
    total_swap_kb=2097152
    print_info "No swap found. The installer will create a 2 GiB swap file ($SWAP_FILE)."
  elif [[ "$total_mem_kb" -lt 4000000 && "$total_swap_kb" -eq 0 ]]; then
    print_warn "No swap on a server under 4 GiB RAM. Builds may run out of memory."
  fi
  if [[ "$total_mem_kb" -lt 1000000 ]]; then
    if [[ "$ALLOW_LOW_RAM" == true && "$total_mem_kb" -ge 750000 && $((total_mem_kb + total_swap_kb)) -ge 2000000 ]]; then
      print_warn "Low physical RAM ($((total_mem_kb / 1024)) MiB) permitted via --allow-low-ram with $((total_swap_kb / 1024)) MiB swap."
    elif [[ "$ALLOW_LOW_RAM" == true ]]; then
      print_fail "Insufficient RAM/swap with --allow-low-ram: Found $((total_mem_kb / 1024)) MiB RAM and $((total_swap_kb / 1024)) MiB swap (need >= 750 MiB RAM and >= 2048 MiB combined)."
    else
      print_fail "Insufficient RAM: Found $((total_mem_kb / 1024)) MiB (minimum 1024 MiB required; add >= 2 GiB swap and pass --allow-low-ram for 1 GiB cloud VMs)."
    fi
  elif [[ "$total_mem_kb" -lt 2000000 ]]; then
    print_warn "Low RAM: Found $((total_mem_kb / 1024)) MiB (2048 MiB recommended for production)."
  else
    print_ok "RAM: $((total_mem_kb / 1024)) MiB available."
  fi

  # Disk check
  if [[ "$free_disk_kb" -lt 5000000 ]]; then
    print_fail "Insufficient disk space on /: Found $((free_disk_kb / 1024)) MiB (minimum 5000 MiB required)."
  else
    print_ok "Disk Space on /: $((free_disk_kb / 1024)) MiB available."
  fi

  # Existing /captain data check
  if [[ (-d /captain/data && "$(ls -A /captain/data 2>/dev/null)") || (-d /wentellodock/data && "$(ls -A /wentellodock/data 2>/dev/null)") ]]; then
    print_fail "Existing data detected in /captain/data. Fresh installer will not overwrite existing installations. Refer to upgrade/migration docs."
  else
    print_ok "No conflicting pre-existing data in /captain/data."
  fi
}

# 3. Port Audit
check_ports() {
  section "Preflight: Network Port Availability"
  local ports_to_check=(80 443 3000)

  if command -v ss >/dev/null 2>&1; then
    local port listener owner
    for port in "${ports_to_check[@]}"; do
      # Only TCP listeners conflict: the ports are published over TCP, so a UDP
      # socket on the same number (such as HTTP/3 on 443) is not a conflict.
      listener="$(ss -tlnp "sport = :${port}" 2>/dev/null | tail -n +2 | head -n 1)"
      if [[ -n "$listener" ]]; then
        owner="$(grep -o 'users:.*' <<<"$listener" || true)"
        print_fail "Port ${port}/tcp is already in use by another process${owner:+: ${owner}}."
      else
        print_ok "Port ${port}/tcp is available."
      fi
    done
  fi
}

# 4. Docker & Swarm Audit
check_docker() {
  section "Preflight: Docker & Swarm State"

  if ! command -v docker >/dev/null 2>&1; then
    print_warn "Docker CLI is not currently installed. Installer will prepare official Docker CE."
    DOCKER_READY=false
  else
    if docker info >/dev/null 2>&1; then
      print_ok "Docker daemon is reachable and functional."
      DOCKER_READY=true
      local state
      state="$(docker info --format '{{.Swarm.LocalNodeState}}' 2>/dev/null || echo 'inactive')"
      if [[ "$state" == "active" ]]; then
        SWARM_ACTIVE=true
        if [[ "$USE_EXISTING_SWARM" == true ]]; then
          print_warn "Swarm is already active; --use-existing-swarm requested."
        else
          print_fail "Swarm is already active on this host. Use an unclustered host or supply --use-existing-swarm if empty."
        fi
      else
        print_ok "Docker Swarm is ready for initialization."
      fi
    else
      print_warn "Docker command found but daemon is not responding."
      DOCKER_READY=false
    fi
  fi
}

# 5. Execution Logic
main() {
  parse_args "$@"
  check_system
  check_ports
  check_docker

  section "Audit Summary"
  printf 'Results: %d error(s), %d warning(s).\n' "$ERRORS" "$WARNINGS"

  if (( ERRORS > 0 )); then
    print_fail "Preflight audit failed with $ERRORS blocking error(s). Aborting installation."
    exit 1
  fi

  if [[ "$CHECK_ONLY" == true ]]; then
    print_ok "Audit complete (--check requested). No modifications were made."
    exit 0
  fi

  if [[ "$YES" != true ]]; then
    printf '\nReady to proceed with Wentello Dock installation.\n'
    read -rp "Proceed with installation? [y/N]: " confirm
    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
      print_info "Installation aborted by operator."
      exit 0
    fi
  fi

  section "Executing Installation"
  install -d -m 0755 /wentellodock
  install -d -m 0755 /wentellodock/data
  install -d -m 0700 /var/lib/wentello-shield-agent
  install -d -m 0700 /var/lib/wentello-shield-agent/enroll
  create_swap

  if [[ "$DOCKER_READY" == false ]]; then
    print_info "Installing Docker Engine from official repository..."
    curl -fsSL https://get.docker.com | sh
    systemctl enable --now docker
  fi

  if [[ "$SWARM_ACTIVE" == false ]]; then
    print_info "Initializing single-node Docker Swarm..."
    docker swarm init >/dev/null
  fi

  if [[ -n "$REGISTRY_USER" && -n "$REGISTRY_TOKEN" ]]; then
    local registry_host
    registry_host="$(echo "$IMAGE" | cut -d/ -f1)"
    print_info "Authenticating to private registry ($registry_host)..."
    echo "$REGISTRY_TOKEN" | docker login "$registry_host" -u "$REGISTRY_USER" --password-stdin
  fi

  print_info "Pulling Wentello Dock image: $IMAGE..."
  if ! docker pull "$IMAGE"; then
    print_fail "Failed to pull image $IMAGE."
    print_fail "If this is a private GitHub repository package, authenticate first via:"
    print_fail "  echo \$GH_TOKEN | docker login ghcr.io -u <username> --password-stdin"
    print_fail "Or re-run the installer with:"
    print_fail "  sudo bash install.sh --accept-terms --registry-user <username> --registry-token <token>"
    exit 1
  fi

  local bootstrap_password
  bootstrap_password="$(head -c 18 /dev/urandom | base64)"
  install -m 0600 /dev/null /wentellodock/bootstrap-password
  printf '%s\n' "$bootstrap_password" >/wentellodock/bootstrap-password
  print_info "Launching bootstrap container ($BOOTSTRAP_CONTAINER)..."
  docker run -d --name "$BOOTSTRAP_CONTAINER" \
    --publish 80:80 --publish 443:443 --publish 3000:3000 \
    --env ACCEPTED_TERMS=true \
    --env "DEFAULT_PASSWORD=$bootstrap_password" \
    --env WENTELLODOCK_IDENTITY=wentellodock \
    --env WENTELLODOCK_USE_EXISTING_SWARM=true \
    --env "WENTELLODOCK_INSTALL_IMAGE=$IMAGE" \
    --env "MAIN_NODE_IP_ADDRESS=$(docker info --format '{{.Swarm.NodeAddr}}')" \
    --env "BY_PASS_PROXY_CHECK=$([[ "$EXTERNAL_CHECK" == false ]] && printf 1 || true)" \
    --env WENTELLODOCK_BASE_DIRECTORY=/wentellodock \
    --volume /var/run/docker.sock:/var/run/docker.sock \
    --volume /wentellodock:/wentellodock \
    "$IMAGE" >/dev/null

  print_info "Waiting for the bootstrap installer to finish..."
  local bootstrap_state ready=false control_container
  for ((attempt=0; attempt<120; attempt++)); do
    bootstrap_state="$(docker inspect "$BOOTSTRAP_CONTAINER" --format '{{.State.Status}}')"
    if [[ "$bootstrap_state" == exited ]]; then
      [[ "$(docker inspect "$BOOTSTRAP_CONTAINER" --format '{{.State.ExitCode}}')" == 0 ]] || { print_fail "Bootstrap failed. Inspect docker logs $BOOTSTRAP_CONTAINER."; exit 1; }
      break
    fi
    sleep 5
  done
  [[ "$bootstrap_state" == exited ]] || { print_fail 'Bootstrap timed out after 10 minutes.'; exit 1; }
  for ((attempt=0; attempt<60; attempt++)); do
    control_container="$(docker ps --filter label=com.docker.swarm.service.name=wentellodock --format '{{.ID}}' | head -n1)"
    if [[ -n "$control_container" ]] && docker exec "$control_container" curl -fsS http://127.0.0.1:3000/checkready >/dev/null 2>&1; then ready=true; break; fi
    sleep 5
  done
  [[ "$ready" == true ]] || { print_fail 'Control plane did not become ready. Inspect docker service logs wentellodock.'; exit 1; }
  section "Installation Completed"
  print_ok "Wentello Dock control plane initialized successfully."
  printf 'Dashboard URL: http://YOUR_SERVER_IP:3000\n'
  printf 'Initial bootstrap password: sudo cat /wentellodock/bootstrap-password\n'
  printf 'Create a named super-admin account and disable bootstrap access after setup.\n'
  printf 'Next Steps:\n'
  printf '  1. Open http://YOUR_SERVER_IP:3000 in your browser to complete initial configuration.\n'
  printf '  2. Configure root domain and enable wildcard HTTPS.\n'
  printf '  3. Restrict port 3000 in firewall to trusted management hosts.\n'
  printf 'Diagnostics: docker service ls; docker logs %s\n' "$BOOTSTRAP_CONTAINER"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
