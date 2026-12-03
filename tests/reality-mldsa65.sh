#!/usr/bin/env bash
# Offline rendering test (requires Docker Compose, the Xray image, jq and Mike Farah yq).
set -euo pipefail
umask 077
setup=$(cd "$(dirname "$0")/.." && pwd)/setup.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
export TMPDIR="$PWD"
mkdir xray
printf '%s\n' 'services:' '  xray:' '    image: teddysun/xray:25.10.15' '    network_mode: none' '    logging: {driver: none}' > compose.yaml
xray() { docker compose run --rm --no-deps -T --entrypoint xray xray "$@"; }
render() {
    local output status=0
    output=$(SKIP_CERT=1 bash -x "$setup" 3 2>&1) || status=$?
    if [[ -n ${seed:-} && $output == *"$seed"* ]]; then
        echo 'Render disclosed the ML-DSA seed' >&2; exit 1
    fi
    return "$status"
}
cat > config.yaml <<'YAML'
vless_id: test-client
reality:
  enabled: true
  public_key: dummy-public
  short_ids: ['abcd']
YAML
# The private inputs exist only in this isolated node config and process memory.
PRIVATE=$(openssl rand -base64 32 | tr '/+' '_-' | tr -d '=') yq -i '.reality.private_key = strenv(PRIVATE)' config.yaml
printf '%s\n' '{"inbounds":[{"port":1234,"protocol":"vless","settings":{"clients":[{}],"decryption":"none"}}]}' > xray/config.json
render
legacy=$(<xray/config.json)
jq -e '.inbounds[1].streamSettings.realitySettings | has("mldsa65Seed") | not' xray/config.json >/dev/null
pair=$(xray mldsa65)
seed=$(sed -n 's/^Seed: //p' <<< "$pair")
verify=$(sed -n 's/^Verify: //p' <<< "$pair")
[[ -n $seed && -n $verify ]]
SEED="$seed" yq -i '.reality.mldsa65_seed = strenv(SEED)' config.yaml
render
[[ $(yq -r '.reality.mldsa65_verify' config.yaml) == "$verify" ]]
[[ $(jq -r '.inbounds[1].streamSettings.realitySettings.mldsa65Seed' xray/config.json) == "$seed" ]]
[[ $(<xray/config.json) != *"$verify"* ]]
[[ $(stat -c %a config.yaml) == 600 && $(stat -c %a xray/config.json) == 600 ]]
# Neither config diagnostics nor the test runner should print private inputs.
xray run -test -config stdin: < xray/config.json >/dev/null 2>&1
render # The explicit matching pair is also accepted.
yq -i '.reality.mldsa65_verify = "incorrect"' config.yaml
if render; then echo 'Accepted mismatched verify key' >&2; exit 1; fi
yq -i 'del(.reality.mldsa65_seed)' config.yaml
if render; then echo 'Accepted verify key without seed' >&2; exit 1; fi
yq -i 'del(.reality.mldsa65_verify)' config.yaml
render
[[ $(<xray/config.json) == "$legacy" ]]
printf '%s\n' 'PASS: legacy bytes, seed-only derivation, explicit pair, Xray config test, rejection, removal and no seed disclosure'
