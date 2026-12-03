#!/bin/bash

set +x # This script handles private key material.
set -euo pipefail

compose() {
    if docker compose version >/dev/null 2>&1; then
        docker compose "$@"
    else
        docker-compose "$@"
    fi
}

# yq -i stages a full copy (including secrets) before renaming it.
# Keep that copy inside the node config directory, not the system temp dir.
yq() { TMPDIR="$PWD" command yq "$@"; }

config_value() {
    yq -r "$1 // \"\"" config.yaml
}

config_array_json() {
    yq -o=json "$1 // []" config.yaml
}

# Function for installing dependencies
install_dependencies() {
    echo "Installing dependencies..."
    sudo apt update
    sudo apt install -y curl wget cron jq openssl
    wget https://github.com/mikefarah/yq/releases/latest/download/yq_linux_amd64 -O /usr/bin/yq &&\
        chmod +x /usr/bin/yq
}

# Function for installing Docker if not already installed
install_docker() {
    echo "Installing Docker..."
    [ ! -f /usr/bin/docker ] && bash install-docker.sh
}

init_reality_mldsa65() {
    REALITY_MLDSA65_SEED=$(config_value '.reality.mldsa65_seed')
    local verify derived
    verify=$(config_value '.reality.mldsa65_verify')
    if [[ -z $REALITY_MLDSA65_SEED ]]; then
        [[ -z $verify ]] && return 0
        echo 'reality.mldsa65_verify requires reality.mldsa65_seed.' >&2
        return 1
    fi
    chmod 600 config.yaml
    if [[ ! $REALITY_MLDSA65_SEED =~ ^[A-Za-z0-9_-]{43}$ || $REALITY_MLDSA65_SEED == "$(config_value '.reality.private_key')" ]]; then
        echo 'Invalid ML-DSA-65 seed (must be a distinct 32-byte base64url value).' >&2
        return 1
    fi
    # Pass the seed over stdin, not in Compose arguments. Filter inside the
    # container: xray mldsa65 echoes the seed as well as the public verify key.
    derived=$(printf '%s\n' "$REALITY_MLDSA65_SEED" | compose run --rm --no-deps -T --entrypoint sh xray -c '
        IFS= read -r seed && xray mldsa65 -i "$seed" 2>/dev/null | sed -n "s/^Verify: //p"
    ')
    if [[ -z $derived || ( -n $verify && $verify != "$derived" ) ]]; then
        echo 'Could not derive a matching REALITY ML-DSA-65 verify key.' >&2
        return 1
    fi
    if [[ -z $verify ]]; then
        VERIFY="$derived" yq -i '.reality.mldsa65_verify = strenv(VERIFY)' config.yaml
    fi
}

init_reality_config() {
    if [ ! -f config.yaml ]; then
        echo "config.yaml is missing. Copy config.yaml.example first."
        exit 1
    fi

    yq -i '.reality.enabled = true' config.yaml

    if [ -z "$(config_value '.reality.port')" ]; then
        yq -i '.reality.port = 8443' config.yaml
    fi

    if [ -z "$(config_value '.reality.vless_id')" ]; then
        yq -i '.reality.vless_id = .vless_id' config.yaml
    fi

    if [ -z "$(config_value '.reality.server_name')" ]; then
        # Avoid www.microsoft.com: its Akamai edge fails the REALITY handshake
        # relay. www.apple.com negotiates TLS 1.3 + X25519 and works reliably.
        yq -i '.reality.server_name = "www.apple.com"' config.yaml
    fi

    # serverNames is the list of SNIs the node accepts. It defaults to the single
    # server_name above; add a second entry here while migrating clients so both
    # the old and the new SNI authenticate during the overlap.
    if [ "$(yq '.reality.server_names // [] | length' config.yaml)" -eq 0 ]; then
        yq -i '.reality.server_names = [.reality.server_name]' config.yaml
    fi

    if [ -z "$(config_value '.reality.dest')" ]; then
        REALITY_SERVER_NAME=$(config_value '.reality.server_name')
        REALITY_DEST="${REALITY_SERVER_NAME}:443"
        REALITY_DEST="$REALITY_DEST" yq -i '.reality.dest = strenv(REALITY_DEST)' config.yaml
    fi

    if [ -z "$(config_value '.reality.private_key')" ] || [ -z "$(config_value '.reality.public_key')" ]; then
        echo "Generating REALITY x25519 key pair..."
        KEY_OUTPUT=$(compose run --rm --no-deps --entrypoint xray xray x25519)
        PRIVATE_KEY=$(printf '%s\n' "$KEY_OUTPUT" | awk -F': ' '/^Private key|^PrivateKey/ {print $2}')
        PUBLIC_KEY=$(printf '%s\n' "$KEY_OUTPUT" | awk -F': ' '/^Public key|^PublicKey|^Password/ {print $2}')

        if [ -z "$PRIVATE_KEY" ] || [ -z "$PUBLIC_KEY" ]; then
            echo "Failed to parse xray x25519 output:"
            printf '%s\n' "$KEY_OUTPUT"
            exit 1
        fi

        PRIVATE_KEY="$PRIVATE_KEY" yq -i '.reality.private_key = strenv(PRIVATE_KEY)' config.yaml
        PUBLIC_KEY="$PUBLIC_KEY" yq -i '.reality.public_key = strenv(PUBLIC_KEY)' config.yaml
    fi

    init_reality_mldsa65

    SHORT_ID_COUNT=$(config_value '.reality.short_id_count')
    SHORT_ID_COUNT=${SHORT_ID_COUNT:-10}
    EXISTING_SHORT_IDS=$(yq '.reality.short_ids // [] | length' config.yaml)

    if [ "$EXISTING_SHORT_IDS" -eq 0 ]; then
        echo "Generating ${SHORT_ID_COUNT} REALITY shortIds..."
        yq -i '.reality.short_ids = []' config.yaml
        for _ in $(seq 1 "$SHORT_ID_COUNT"); do
            SHORT_ID=$(openssl rand -hex 8)
            SHORT_ID="$SHORT_ID" yq -i '.reality.short_ids += [strenv(SHORT_ID)]' config.yaml
        done
    fi
}


# Optional: a real HTTPS site on the node, used as the REALITY camouflage target
# ("steal from yourself"). Disabled unless .site.enabled is true in config.yaml.
init_site_config() {
    if [ ! -f config.yaml ]; then
        echo "config.yaml is missing. Copy config.yaml.example first."
        exit 1
    fi

    if [ -z "$(config_value '.site.host')" ]; then
        echo "site.enabled requires site.host in config.yaml (the domain the site serves)."
        exit 1
    fi

    SITE_NAME=$(config_value '.site.host')
    if ! yq -e ".reality.server_names[] | select(. == \"${SITE_NAME}\")" config.yaml >/dev/null 2>&1; then
        echo "site.host ${SITE_NAME} must be listed in reality.server_names before enabling the site."
        exit 1
    fi

    if [ -z "$(config_value '.site.port')" ]; then
        yq -i '.site.port = 9443' config.yaml
    fi

    if [ -z "$(config_value '.site.cert_dir')" ]; then
        yq -i '.site.cert_dir = "./cert-site"' config.yaml
    fi
}

apply_site_config() {
    mkdir -p caddy/sites
    if [ "${SITE_ENABLED:-false}" != "true" ]; then
        rm -f caddy/sites/disguise.caddy
        return 0
    fi

    cat > caddy/sites/disguise.caddy <<EOF
# Generated by setup.sh from config.yaml. Do not edit by hand.
# No bind directive: Caddy listens on all interfaces, which is what makes the
# site reachable from the xray container as host.docker.internal.
https://${SITE_HOST}:${SITE_PORT} {
	tls /etc/site/fullchain.crt /etc/site/private.key
	root * /srv/site
	file_server
}
EOF
}

init_xhttp_config() {
    if [ ! -f config.yaml ]; then
        echo "config.yaml is missing. Copy config.yaml.example first."
        exit 1
    fi

    yq -i '.xhttp.enabled = true' config.yaml

    if [ -z "$(config_value '.xhttp.port')" ]; then
        yq -i '.xhttp.port = 10086' config.yaml
    fi

    if [ -z "$(config_value '.xhttp.vless_id')" ]; then
        yq -i '.xhttp.vless_id = .vless_id' config.yaml
    fi

    if [ -z "$(config_value '.xhttp.path')" ]; then
        XHTTP_PATH="/$(openssl rand -hex 12)/"
        XHTTP_PATH="$XHTTP_PATH" yq -i '.xhttp.path = strenv(XHTTP_PATH)' config.yaml
    fi
}

init_hysteria_config() {
    if [ ! -f config.yaml ]; then
        echo "config.yaml is missing. Copy config.yaml.example first."
        exit 1
    fi

    yq -i '.hysteria.enabled = true' config.yaml
    [ -z "$(config_value '.hysteria.port')" ] && yq -i '.hysteria.port = 443' config.yaml
    [ "$(yq '.hysteria | has("port_hopping")' config.yaml)" != "true" ] && yq -i '.hysteria.port_hopping = "20000-50000"' config.yaml
    [ -z "$(config_value '.hysteria.cert_dir')" ] && yq -i '.hysteria.cert_dir = "./cert-site"' config.yaml

    if [ "$(yq '.hysteria.users // {} | length' config.yaml)" -eq 0 ]; then
        HY2_PASS=$(openssl rand -hex 16)
        HY2_PASS="$HY2_PASS" yq -i '.hysteria.users = {"default": strenv(HY2_PASS)}' config.yaml
        echo "Generated Hysteria 2 credential for user 'default' in config.yaml."
    fi
}

add_hysteria_user() {
    local username="${1:?Usage: $0 hy2-user-add <username>}"
    HY2_USER="$username" HY2_PASS=$(openssl rand -hex 16) \
        yq -i '.hysteria.users[strenv(HY2_USER)] = strenv(HY2_PASS)' config.yaml
    echo "Added Hysteria 2 user '${username}'."
}

apply_hysteria_config() {
    mkdir -p hysteria
    if [ "${HYSTERIA_ENABLED:-false}" != "true" ]; then
        rm -f hysteria/config.yaml
        return 0
    fi

    local cert_mount="/etc/site"
    [ "${HYSTERIA_CERT_DIR}" = "./cert" ] && cert_mount="/etc/cert"

    HY2_LISTEN=":${HYSTERIA_PORT}" \
    HY2_CERT="${cert_mount}/fullchain.crt" \
    HY2_KEY="${cert_mount}/private.key" \
    yq -n '
      .listen = strenv(HY2_LISTEN) |
      .tls.cert = strenv(HY2_CERT) |
      .tls.key = strenv(HY2_KEY) |
      .auth.type = "userpass" |
      .auth.userpass = load("config.yaml").hysteria.users |
      .masquerade.type = "file" |
      .masquerade.file.dir = "/srv/site"
    ' > hysteria/config.yaml
    chmod 600 hysteria/config.yaml
}

install_hy2_hop_service() {
    local repo_dir unit="/etc/systemd/system/scloudlab-hy2-hop.service"
    repo_dir=$(cd "$(dirname "$0")" && pwd)
    sudo tee "$unit" >/dev/null <<EOF
[Unit]
Description=SCloudLab Hysteria 2 UDP port-hopping NAT rule
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
WorkingDirectory=${repo_dir}
ExecStart=/bin/bash ${repo_dir}/setup.sh hy2-hop-apply
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
    sudo systemctl daemon-reload
    sudo systemctl enable scloudlab-hy2-hop.service >/dev/null
}

apply_hy2_port_hopping() {
    local port range
    port=$(config_value '.hysteria.port')
    port=${port:-443}
    range=$(config_value '.hysteria.port_hopping')
    [ -z "$range" ] && return 0

    if sudo nft -f - <<EOF 2>/dev/null
table inet scloud_hy2_hop
delete table inet scloud_hy2_hop
table inet scloud_hy2_hop {
    chain prerouting {
        type nat hook prerouting priority dstnat; policy accept;
        fib daddr type local udp dport ${range} redirect to :${port}
    }
}
EOF
    then
        echo "Applied nftables UDP port hopping: ${range} -> :${port}"
    else
        local ipt_range="${range//-/:}"
        for cmd in iptables ip6tables; do
            sudo "$cmd" -t nat -D PREROUTING -m addrtype --dst-type LOCAL -p udp --dport "$ipt_range" -j REDIRECT --to-ports "$port" 2>/dev/null || true
            sudo "$cmd" -t nat -A PREROUTING -m addrtype --dst-type LOCAL -p udp --dport "$ipt_range" -j REDIRECT --to-ports "$port"
        done
        echo "Applied iptables/ip6tables UDP port hopping: ${range} -> :${port}"
    fi

    if [ -z "${INVOCATION_ID:-}" ] && command -v systemctl >/dev/null 2>&1; then
        install_hy2_hop_service
    fi
}

clear_hy2_port_hopping() {
    sudo nft delete table inet scloud_hy2_hop 2>/dev/null || true
    local port range ipt_range
    port=$(config_value '.hysteria.port')
    port=${port:-443}
    range=$(config_value '.hysteria.port_hopping')
    if [ -n "$range" ]; then
        ipt_range="${range//-/:}"
        for cmd in iptables ip6tables; do
            sudo "$cmd" -t nat -D PREROUTING -m addrtype --dst-type LOCAL -p udp --dport "$ipt_range" -j REDIRECT --to-ports "$port" 2>/dev/null || true
        done
    fi
    if command -v systemctl >/dev/null 2>&1; then
        sudo systemctl disable --now scloudlab-hy2-hop.service 2>/dev/null || true
        sudo rm -f /etc/systemd/system/scloudlab-hy2-hop.service
        sudo systemctl daemon-reload 2>/dev/null || true
    fi
}

# Function for applying configurations
apply_configs() {
    echo "Applying configurations..."
    DOMAIN=$(config_value '.domain')
    VLESS_ID=$(config_value '.vless_id')
    REALITY_MLDSA65_SEED=
    REALITY_ENABLED=$(config_value '.reality.enabled')
    REALITY_ENABLED=${REALITY_ENABLED:-false}

    if [ "$REALITY_ENABLED" = "true" ]; then
        init_reality_config
    fi

    SITE_ENABLED=$(config_value '.site.enabled')
    SITE_ENABLED=${SITE_ENABLED:-false}
    if [ "$SITE_ENABLED" = "true" ]; then
        init_site_config
    fi

    REALITY_PORT=$(config_value '.reality.port')
    REALITY_PORT=${REALITY_PORT:-8443}
    REALITY_VLESS_ID=$(config_value '.reality.vless_id')
    REALITY_VLESS_ID=${REALITY_VLESS_ID:-$VLESS_ID}
    REALITY_PRIVATE_KEY=$(config_value '.reality.private_key')
    REALITY_SERVER_NAME=$(config_value '.reality.server_name')
    REALITY_DEST=$(config_value '.reality.dest')
    REALITY_SHORT_IDS=$(config_array_json '.reality.short_ids')

    # Accepted SNIs. Falls back to the single server_name, so existing configs
    # behave exactly as before; a list keeps old and new SNIs valid at once.
    REALITY_SERVER_NAMES=$(config_array_json '.reality.server_names')
    REALITY_SERVER_NAMES_COMPACT=$(printf '%s' "$REALITY_SERVER_NAMES" | tr -d '[:space:]')
    if [ -z "$REALITY_SERVER_NAMES_COMPACT" ] || [ "$REALITY_SERVER_NAMES_COMPACT" = "null" ] || [ "$REALITY_SERVER_NAMES_COMPACT" = "[]" ]; then
        REALITY_SERVER_NAMES="[\"$REALITY_SERVER_NAME\"]"
    fi

    SITE_ENABLED=$(config_value '.site.enabled')
    SITE_ENABLED=${SITE_ENABLED:-false}
    if [ "$SITE_ENABLED" = "true" ]; then
        SITE_HOST=$(config_value '.site.host')
        SITE_PORT=$(config_value '.site.port')
        SITE_CERT_DIR=$(config_value '.site.cert_dir')
        # The camouflage target is the host's Caddy, reached by Docker's host name.
        REALITY_DEST="host.docker.internal:${SITE_PORT}"
        echo "REALITY target: ${REALITY_DEST} (local site for ${SITE_HOST})"
    fi

    XHTTP_ENABLED=$(config_value '.xhttp.enabled')
    XHTTP_ENABLED=${XHTTP_ENABLED:-false}
    XHTTP_PORT=$(config_value '.xhttp.port')
    XHTTP_PORT=${XHTTP_PORT:-10086}
    XHTTP_VLESS_ID=$(config_value '.xhttp.vless_id')
    XHTTP_VLESS_ID=${XHTTP_VLESS_ID:-$VLESS_ID}
    XHTTP_PATH=$(config_value '.xhttp.path')

    if [ "$XHTTP_ENABLED" = "true" ]; then
        init_xhttp_config
    fi

    HYSTERIA_ENABLED=$(config_value '.hysteria.enabled')
    HYSTERIA_ENABLED=${HYSTERIA_ENABLED:-false}
    if [ "$HYSTERIA_ENABLED" = "true" ]; then
        init_hysteria_config
    fi
    HYSTERIA_PORT=$(config_value '.hysteria.port')
    HYSTERIA_PORT=${HYSTERIA_PORT:-443}
    HYSTERIA_CERT_DIR=$(config_value '.hysteria.cert_dir')
    HYSTERIA_CERT_DIR=${HYSTERIA_CERT_DIR:-./cert-site}

    if [[ -n $REALITY_MLDSA65_SEED ]]; then
        install -m 600 /dev/null xray/config_tmp.json
    fi
    REALITY_MLDSA65_SEED="$REALITY_MLDSA65_SEED" jq \
        --arg vless_id "$VLESS_ID" \
        --arg reality_vless_id "$REALITY_VLESS_ID" \
        --arg reality_private_key "$REALITY_PRIVATE_KEY" \
        --argjson reality_server_names "$REALITY_SERVER_NAMES" \
        --arg reality_dest "$REALITY_DEST" \
        --argjson reality_port "$REALITY_PORT" \
        --argjson reality_short_ids "$REALITY_SHORT_IDS" \
        --argjson reality_enabled "$REALITY_ENABLED" \
        --arg xhttp_vless_id "$XHTTP_VLESS_ID" \
        --arg xhttp_path "$XHTTP_PATH" \
        --argjson xhttp_port "$XHTTP_PORT" \
        --argjson xhttp_enabled "$XHTTP_ENABLED" \
        '
        .inbounds = (
          [.inbounds[] | select(.tag != "reality-beta" and .tag != "xhttp-cdn")] +
          (
            if $reality_enabled then
              [{
                "port": $reality_port,
                "tag": "reality-beta",
                "protocol": "vless",
                "settings": {
                  "clients": [{
                    "id": $reality_vless_id,
                    "flow": "xtls-rprx-vision",
                    "email": "reality-beta"
                  }],
                  "decryption": "none"
                },
                "streamSettings": {
                  "network": "tcp",
                  "security": "reality",
                  "realitySettings": ({
                    "show": false,
                    "dest": $reality_dest,
                    "serverNames": $reality_server_names,
                    "privateKey": $reality_private_key,
                    "shortIds": $reality_short_ids
                  } + (if env.REALITY_MLDSA65_SEED != "" then
                    {mldsa65Seed: env.REALITY_MLDSA65_SEED}
                  else {} end))
                },
                "sniffing": {"enabled": true, "destOverride": ["http", "tls"]}
              }]
            else
              []
            end
          ) +
          (
            if $xhttp_enabled then
              [{
                "listen": "0.0.0.0",
                "port": $xhttp_port,
                "tag": "xhttp-cdn",
                "protocol": "vless",
                "settings": {
                  "clients": [{
                    "id": $xhttp_vless_id,
                    "email": "xhttp-cdn"
                  }],
                  "decryption": "none"
                },
                "streamSettings": {
                  "network": "xhttp",
                  "security": "none",
                  "xhttpSettings": {
                    "path": $xhttp_path,
                    "mode": "packet-up"
                  }
                }
              }]
            else
              []
            end
          )
        ) |
        .inbounds[0].settings.clients[0].id = $vless_id
        ' xray/config.json > xray/config_tmp.json
    mv xray/config{_tmp,}.json

    apply_site_config
    apply_hysteria_config

    if [ "${SKIP_CERT:-0}" != "1" ]; then
        bash ./cert.sh ${DOMAIN}
        if [ "$SITE_ENABLED" = "true" ]; then
            bash ./cert.sh "${SITE_HOST}" "" "${SITE_CERT_DIR}"
        fi
    fi
}

# Function for starting services and setting up maintenance tasks
start_services() {
    echo "Starting services..."
    local services=(caddy xray)
    if [ -f config.yaml ] && [ "$(config_value '.hysteria.enabled')" = "true" ]; then
        services+=(hysteria)
    fi
    compose up -d "${services[@]}"
}

# CLI Interface
case "${1:-}" in
    1) install_dependencies ;;
    2) install_docker ;;
    3) apply_configs ;;
    4) start_services ;;
    5|reality-init) init_reality_config ;;
    6|xhttp-init) init_xhttp_config ;;
    7|site-init) init_site_config ;;
    8|hy2-init) init_hysteria_config ;;
    hy2-user-add) add_hysteria_user "${2:-}" ;;
    hy2-hop-apply) apply_hy2_port_hopping ;;
    hy2-hop-clear) clear_hy2_port_hopping ;;
    all)
        install_dependencies
        install_docker
        apply_configs
        start_services
        ;;
    *)
        echo "Usage: $0 {1|2|3|4|all}"
        echo "1: Install dependencies"
        echo "2: Install Docker if not installed"
        echo "3: Apply configurations"
        echo "4: Start services and setup maintenance tasks"
        echo "5/reality-init: Generate persisted REALITY keys and shortIds in config.yaml"
        echo "6/xhttp-init: Generate the persisted XHTTP path in config.yaml"
        echo "7/site-init: Validate the camouflage site settings in config.yaml"
        echo "8/hy2-init: Generate persisted Hysteria 2 credentials and defaults in config.yaml"
        echo "hy2-user-add <name>: Add or rotate a per-user Hysteria 2 credential in config.yaml"
        echo "hy2-hop-apply: Apply nftables UDP port-hopping redirect for Hysteria 2"
        echo "hy2-hop-clear: Remove nftables UDP port-hopping table for Hysteria 2"
        echo "all: Run all steps"
        ;;
esac
