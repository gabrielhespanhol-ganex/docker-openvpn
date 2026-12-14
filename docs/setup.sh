#!/usr/bin/env bash
set -Eeuo pipefail

readonly INSTALL_DIR=/etc/openvpn
readonly COMPOSE_VERSION=v5.4.0
readonly OVPN_BACKPORTS_REPOSITORY=https://github.com/OpenVPN/ovpn-backports.git
readonly OVPN_BACKPORTS_REF=ovpn-net-next/main-7.1.0-rc3-2026080300
readonly OVPN_BACKPORTS_DIR=/usr/local/src/ovpn-backports

require_root() {
    if [[ $EUID -ne 0 ]]; then
        echo "Execute este script como root: bash docs/setup.sh" >&2
        exit 1
    fi
}

check_operating_system() {
    source /etc/os-release
    if [[ "${ID:-}" != amzn || "${VERSION_ID:-}" != 2023 ]]; then
        echo "Sistema suportado: Amazon Linux 2023." >&2
        exit 1
    fi
}

install_packages() {
    if ! command -v curl >/dev/null 2>&1; then
        dnf install -y curl-minimal
    fi

    dnf install -y \
        docker \
        ethtool \
        gcc \
        git \
        grubby \
        iproute \
        iptables-nft \
        make \
        openssl \
        procps-ng \
        tar \
        elfutils-libelf-devel \
        kernel6.18 \
        kernel6.18-modules-extra

    systemctl enable --now docker
}

install_compose() {
    local arch asset temp_dir
    if docker compose version >/dev/null 2>&1; then
        return
    fi

    case "$(uname -m)" in
        x86_64) arch=x86_64 ;;
        aarch64) arch=aarch64 ;;
        *) echo "Arquitetura nao suportada pelo Docker Compose." >&2; exit 1 ;;
    esac

    asset="docker-compose-linux-$arch"
    temp_dir="$(mktemp -d)"
    curl -fsSL \
        "https://github.com/docker/compose/releases/download/$COMPOSE_VERSION/$asset" \
        -o "$temp_dir/$asset"
    curl -fsSL \
        "https://github.com/docker/compose/releases/download/$COMPOSE_VERSION/$asset.sha256" \
        -o "$temp_dir/$asset.sha256"
    (cd "$temp_dir" && sha256sum -c "$asset.sha256")
    install -d -m 0755 /usr/local/lib/docker/cli-plugins
    install -m 0755 "$temp_dir/$asset" /usr/local/lib/docker/cli-plugins/docker-compose
    rm -rf "$temp_dir"
}

ensure_running_kernel() {
    local installed_kernel running_kernel
    installed_kernel="$(rpm -q kernel6.18 --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n' | sort -V | tail -n 1)"
    running_kernel="$(uname -r)"

    if [[ "$running_kernel" == "$installed_kernel" ]]; then
        return
    fi

    if [[ -f "/boot/vmlinuz-$installed_kernel" ]]; then
        grubby --set-default "/boot/vmlinuz-$installed_kernel"
    fi

    echo
    echo "O kernel $installed_kernel foi instalado, mas o servidor utiliza $running_kernel."
    echo "Reinicie a EC2 e execute novamente este mesmo script:"
    echo "  reboot"
    echo "  bash /etc/openvpn/setup.sh"
    exit 20
}

install_ovpn_module() {
    local kernel_release
    kernel_release="$(uname -r)"

    if modprobe ovpn >/dev/null 2>&1; then
        return
    fi

    echo "O modulo ovpn nao esta no pacote do kernel; compilando o ovpn-backports oficial."
    dnf install -y \
        "kernel6.18-devel-$kernel_release" \
        "kernel6.18-headers-$kernel_release"

    install -d -m 0755 "$(dirname "$OVPN_BACKPORTS_DIR")"
    if [[ ! -d "$OVPN_BACKPORTS_DIR/.git" ]]; then
        git clone --depth 1 --branch "$OVPN_BACKPORTS_REF" \
            "$OVPN_BACKPORTS_REPOSITORY" "$OVPN_BACKPORTS_DIR"
    else
        git -C "$OVPN_BACKPORTS_DIR" fetch --depth 1 origin \
            "refs/tags/$OVPN_BACKPORTS_REF:refs/tags/$OVPN_BACKPORTS_REF"
        git -C "$OVPN_BACKPORTS_DIR" checkout --detach "$OVPN_BACKPORTS_REF"
    fi

    make -C "$OVPN_BACKPORTS_DIR" clean
    make -C "$OVPN_BACKPORTS_DIR"
    make -C "$OVPN_BACKPORTS_DIR" install
    depmod -a
    modprobe ovpn
}

configure_host() {
    printf '%s\n' 'net.ipv4.ip_forward = 1' > /etc/sysctl.d/99-openvpn-dco.conf
    sysctl -q -w net.ipv4.ip_forward=1
    printf '%s\n' ovpn > /etc/modules-load.d/openvpn-dco.conf

    modprobe tun
    [[ -c /dev/net/tun ]] || {
        echo "Dispositivo /dev/net/tun nao encontrado." >&2
        exit 1
    }
    modinfo ovpn >/dev/null
}

install_runtime_files() {
    local source_dir file
    source_dir="$(cd "$(dirname "$0")" && pwd -P)"
    if [[ "$source_dir" == "$INSTALL_DIR" ]]; then
        for file in setup.sh Makefile docker-compose.yml .env .env.example openvpn-data download-configs; do
            [[ ! -L "$INSTALL_DIR/$file" ]] || { echo "Link simbolico recusado: $file" >&2; exit 1; }
        done
        return
    fi
    if [[ -e /opt/openvpn-dco || -L /opt/openvpn-dco || -e "$INSTALL_DIR" || -L "$INSTALL_DIR" ]]; then
        echo "Instalacao existente ou caminho simbolico detectado; interrompendo." >&2
        exit 1
    fi
    install -d -m 0700 "$INSTALL_DIR"
    for file in setup.sh Makefile docker-compose.yml .env.example; do
        install -m 0644 "$source_dir/$file" "$INSTALL_DIR/$file"
    done
    chmod 0755 "$INSTALL_DIR/setup.sh"
    install -m 0600 "$INSTALL_DIR/.env.example" "$INSTALL_DIR/.env"
}

install_firewall_service() {
    printf '%s\n' \
        '[Unit]' \
        'Description=Firewall OpenVPN DCO' \
        'Wants=network-online.target' \
        'After=docker.service network-online.target' \
        'ConditionPathExists=/etc/openvpn/.env' \
        '' \
        '[Service]' \
        'Type=oneshot' \
        'RemainAfterExit=yes' \
        'ExecStart=/usr/bin/make -s -C /etc/openvpn firewall' \
        '' \
        '[Install]' \
        'WantedBy=multi-user.target' \
        > /etc/systemd/system/openvpn-dco-firewall.service
    systemctl daemon-reload
    systemctl enable openvpn-dco-firewall.service
}

show_next_steps() {
    echo
    echo "Setup do host concluido."
    echo "Docker Compose: $(docker compose version --short)"
    echo "Modulo DCO: $(modinfo -F version ovpn)"
    echo
    echo "Proximos passos:"
    echo "  cd $INSTALL_DIR"
    echo "  vi .env"
    echo "  make init"
    echo "  make start"

}

main() {
    require_root
    check_operating_system
    install_runtime_files
    install_packages
    install_compose
    ensure_running_kernel
    install_ovpn_module
    configure_host
    install_firewall_service
    show_next_steps
}

main "$@"
