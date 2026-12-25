#!/bin/bash
set -eo pipefail

# shellcheck source=./common.sh
source "$(dirname "$0")/../common.sh"

[[ $# -eq 0 ]] || { echo "Usage: ./$(basename "$0")"; exit 1; }

[[ $EUID -eq 0 ]] || _err "Run with sudo"

install_docker() {
    # https://docs.docker.com/engine/install/ubuntu/#install-using-the-repository
    local docker_key="/etc/apt/keyrings/docker.asc"
    local docker_repo="https://download.docker.com/linux/ubuntu"
    local dpkg_arch ubuntu_codename
    dpkg_arch=$(dpkg --print-architecture)
    # shellcheck source=/dev/null
    ubuntu_codename=$(. /etc/os-release && echo "$VERSION_CODENAME")

    mkdir -p /etc/apt/keyrings
    [[ -f $docker_key ]] && _warn "File $docker_key exists but is overwritten"
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o "$docker_key"
    _append /etc/apt/sources.list.d/docker.list \
        "deb [arch=$dpkg_arch signed-by=$docker_key] $docker_repo $ubuntu_codename stable"
    if [[ $_modified ]]; then
        _log "Docker APT repository is added"
        apt-get update
    fi
    _install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
}

configure_docker_nvidia() (
    local config=/etc/docker/daemon.json
    local tmp backup running

    mkdir -p "${config%/*}"
    tmp=$(mktemp "$config.XXXXXX")
    trap 'rm -f "$tmp"' EXIT
    # https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/install-guide.html
    nvidia-ctk runtime configure --runtime=docker --config="$config" --dry-run > "$tmp"
    if cmp -s "$config" "$tmp"; then
        return 0
    fi
    dockerd --validate --config-file="$tmp"
    if systemctl is-active -q docker; then
        running=$(docker ps -q)
        [[ -z $running ]] || _err "Docker containers are running. Defer the Docker restart"
    fi

    if [[ -f $config ]]; then
        backup=$(mktemp "$config.before-nvidia.XXXXXX")
        cp -p "$config" "$backup"
        chmod --reference="$config" "$tmp"
        chown --reference="$config" "$tmp"
    fi
    mv "$tmp" "$config"
    if ! systemctl restart docker; then
        if [[ $backup ]]; then
            mv "$backup" "$config"
        else
            rm "$config"
        fi
        systemctl restart docker || :
        _err "Docker restart failed with the NVIDIA runtime configured"
    fi
)

test_docker() {
    systemctl --no-pager status docker
    docker info
    docker run --rm hello-world
    if [[ ${1:-} == --gpu ]]; then
        docker run --rm --gpus all ubuntu:26.04 nvidia-smi
    fi
}

if [[ -t 1 ]]; then
    # We are in the interactive mode
    if _ask_user "install docker on $(hostname)"; then
        install_docker
        if _has_gpu && [[ $(dpkg-query -W -f='${db:Status-Status}' \
            nvidia-container-toolkit 2>/dev/null) == installed ]]; then
            configure_docker_nvidia
            test_docker --gpu
        else
            test_docker
        fi
    fi
fi


