#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

STATE_FILE="${REHEARSAL_STATE_FILE:-deployments/testnet-rehearsal.env}"
ERC1967_IMPL_SLOT="0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc"

if [[ -f ".env" ]]; then
    set -a
    # shellcheck disable=SC1091
    source ".env"
    set +a
fi

if [[ -f "$STATE_FILE" ]]; then
    set -a
    # shellcheck disable=SC1090
    source "$STATE_FILE"
    set +a
fi

usage() {
    cat <<'EOF'
Usage: ./scripts/rehearse-testnet-upgrade.sh <command> [args...] [--dry-run]

End-to-end testnet rehearsal for LayerZero V1 -> Hyperlane V2 UUPS upgrades.
Deployed rehearsal addresses are saved to deployments/testnet-rehearsal.env.

Commands:
  deploy-v1 <chain>                 Deploy fresh V1 proxy (IrysOFT on sepolia/bsc-testnet,
                                    IrysNativeOFTAdapter on irys-testnet)
  wire-lz-peers                     Wire LayerZero V1 peers across all deployed rehearsal proxies
  halt-lz <chain>                   Deploy/attach RevertingMsgInspector to halt outbound LZ sends
  rollback-lz <chain>               Clear msgInspector back to address(0) (test rollback)
  upgrade-v2 <chain>                Clear LZ peers, deploy V2 impl, run upgradeToAndCall(initializeV2)
                                    with on-chain pre/post storage preservation assertions
  bridge-v2 <src> <dst> <amountWei> Execute Hyperlane V2 transferRemote smoke transfer
  status                            Read-only status check of all deployed rehearsal proxies

Chains: sepolia | bsc-testnet | irys-testnet

Required env (.env):
  PRIVATE_KEY                       Testnet deployer/owner private key
  SEPOLIA_RPC_URL                   Ethereum Sepolia RPC URL
  BSC_TESTNET_RPC_URL               BSC Testnet RPC URL
  IRYS_TESTNET_RPC_URL              Irys Testnet RPC URL (default: https://testnet-rpc.irys.xyz/v1/execution-rpc)
EOF
}

DRY_RUN=false
ARGS=()
for arg in "$@"; do
    if [[ "$arg" == "--dry-run" ]]; then
        DRY_RUN=true
    else
        ARGS+=("$arg")
    fi
done
set -- "${ARGS[@]}"

CMD="${1:-}"
if [[ -z "$CMD" || "$CMD" == "-h" || "$CMD" == "--help" ]]; then
    usage
    exit 0
fi
shift

chain_id_of() {
    case "$1" in
        sepolia) echo "11155111" ;;
        bsc-testnet) echo "97" ;;
        irys-testnet) echo "1270" ;;
        *) echo "Unsupported chain: $1 (expected sepolia, bsc-testnet, or irys-testnet)" >&2; exit 1 ;;
    esac
}

lz_eid_of() {
    case "$1" in
        sepolia) echo "${LZ_EID_SEPOLIA:-40161}" ;;
        bsc-testnet) echo "${LZ_EID_BSC_TESTNET:-40102}" ;;
        irys-testnet) echo "${LZ_EID_IRYS_TESTNET:-40447}" ;;
    esac
}

rpc_of() {
    case "$1" in
        sepolia)
            [[ -n "${SEPOLIA_RPC_URL:-}" ]] || { echo "Error: SEPOLIA_RPC_URL not set" >&2; exit 1; }
            echo "$SEPOLIA_RPC_URL"
            ;;
        bsc-testnet)
            [[ -n "${BSC_TESTNET_RPC_URL:-}" ]] || { echo "Error: BSC_TESTNET_RPC_URL not set" >&2; exit 1; }
            echo "$BSC_TESTNET_RPC_URL"
            ;;
        irys-testnet)
            echo "${IRYS_TESTNET_RPC_URL:-https://testnet-rpc.irys.xyz/v1/execution-rpc}"
            ;;
    esac
}

proxy_var_of() {
    case "$1" in
        sepolia) echo "SEPOLIA_PROXY" ;;
        bsc-testnet) echo "BSC_TESTNET_PROXY" ;;
        irys-testnet) echo "IRYS_TESTNET_PROXY" ;;
    esac
}

save_kv() {
    local key="$1"
    local val="$2"
    mkdir -p "$(dirname "$STATE_FILE")"
    touch "$STATE_FILE"
    if grep -q "^${key}=" "$STATE_FILE"; then
        sed -i "s|^${key}=.*|${key}=${val}|" "$STATE_FILE"
    else
        echo "${key}=${val}" >> "$STATE_FILE"
    fi
    export "${key}=${val}"
}

require_pk() {
    [[ -n "${PRIVATE_KEY:-}" ]] || { echo "Error: PRIVATE_KEY not set in .env" >&2; exit 1; }
}

assert_rpc_chain() {
    local chain="$1"
    local rpc="$2"
    local expected actual
    expected="$(chain_id_of "$chain")"
    actual="$(cast chain-id --rpc-url "$rpc")"
    if [[ "$actual" != "$expected" ]]; then
        echo "Error: ${chain} expects chain ID ${expected}, but RPC returned ${actual}" >&2
        exit 1
    fi
}

broadcast_flags() {
    if [[ "$DRY_RUN" == "true" ]]; then
        echo ""
    else
        echo "--broadcast --slow ${FORGE_SCRIPT_FLAGS:-}"
    fi
}

addr_to_bytes32() {
    local addr="${1#0x}"
    printf "0x000000000000000000000000%s" "$(echo "$addr" | tr '[:upper:]' '[:lower:]')"
}

cmd_deploy_v1() {
    local chain="${1:?missing chain}"
    require_pk
    local rpc
    rpc="$(rpc_of "$chain")"
    assert_rpc_chain "$chain" "$rpc"
    local bflags
    bflags="$(broadcast_flags)"

    echo "==> Deploying V1 proxy on ${chain} (RPC: ${rpc}, dry-run: ${DRY_RUN})"
    local out
    # shellcheck disable=SC2086
    out="$(forge script script/testnet/DeployV1Testnet.s.sol:DeployV1Testnet \
        --rpc-url "$rpc" \
        --private-key "$PRIVATE_KEY" \
        $bflags)"
    echo "$out"

    if [[ "$DRY_RUN" == "false" ]]; then
        local proxy
        proxy="$(echo "$out" | awk '/PROXY=/{print $NF}' | tail -n 1)"
        if [[ -n "$proxy" ]]; then
            local pvar
            pvar="$(proxy_var_of "$chain")"
            save_kv "$pvar" "$proxy"
            echo "==> Saved ${pvar}=${proxy} to ${STATE_FILE}"
        fi
    fi
}

cmd_wire_lz_peers() {
    require_pk
    local chains=("sepolia" "bsc-testnet" "irys-testnet")
    for src in "${chains[@]}"; do
        local src_var src_proxy src_rpc
        src_var="$(proxy_var_of "$src")"
        src_proxy="${!src_var:-}"
        [[ -n "$src_proxy" ]] || continue
        src_rpc="$(rpc_of "$src")"
        assert_rpc_chain "$src" "$src_rpc"

        for dst in "${chains[@]}"; do
            [[ "$src" == "$dst" ]] && continue
            local dst_var dst_proxy dst_eid dst_b32
            dst_var="$(proxy_var_of "$dst")"
            dst_proxy="${!dst_var:-}"
            [[ -n "$dst_proxy" ]] || continue
            dst_eid="$(lz_eid_of "$dst")"
            dst_b32="$(addr_to_bytes32 "$dst_proxy")"

            local current_peer
            current_peer="$(cast call "$src_proxy" "peers(uint32)(bytes32)" "$dst_eid" --rpc-url "$src_rpc" 2>/dev/null || echo "")"
            if [[ "${current_peer,,}" == "${dst_b32,,}" ]]; then
                echo "==> LZ V1 peer already wired: ${src} -> ${dst} (EID ${dst_eid}, ${dst_b32})"
                continue
            fi

            echo "==> Wiring LZ V1 peer: ${src} (${src_proxy}) -> ${dst} (EID ${dst_eid}, ${dst_b32})"
            if [[ "$DRY_RUN" == "false" ]]; then
                local gas_args=()
                if [[ "$src" == "bsc-testnet" ]]; then
                    gas_args=(--priority-gas-price 0.1gwei --gas-price 0.1gwei)
                fi
                cast send "$src_proxy" "setPeer(uint32,bytes32)" "$dst_eid" "$dst_b32" \
                    --rpc-url "$src_rpc" --private-key "$PRIVATE_KEY" "${gas_args[@]}"
            fi
        done
    done
}

cmd_halt_lz() {
    local chain="${1:?missing chain}"
    require_pk
    local pvar proxy rpc bflags
    pvar="$(proxy_var_of "$chain")"
    proxy="${!pvar:-}"
    [[ -n "$proxy" ]] || { echo "Error: ${pvar} not set. Run deploy-v1 ${chain} first." >&2; exit 1; }
    rpc="$(rpc_of "$chain")"
    assert_rpc_chain "$chain" "$rpc"
    bflags="$(broadcast_flags)"

    echo "==> Halting outbound LZ sends on ${chain} (${proxy}) via RevertingMsgInspector"
    local out
    # shellcheck disable=SC2086
    out="$(PROXY_ADDRESS="$proxy" forge script script/testnet/HaltLayerZeroOutbound.s.sol:HaltLayerZeroOutbound \
        --rpc-url "$rpc" \
        --private-key "$PRIVATE_KEY" \
        $bflags)"
    echo "$out"
}

cmd_rollback_lz() {
    local chain="${1:?missing chain}"
    require_pk
    local pvar proxy rpc bflags
    pvar="$(proxy_var_of "$chain")"
    proxy="${!pvar:-}"
    [[ -n "$proxy" ]] || { echo "Error: ${pvar} not set." >&2; exit 1; }
    rpc="$(rpc_of "$chain")"
    assert_rpc_chain "$chain" "$rpc"
    bflags="$(broadcast_flags)"

    echo "==> Rolling back msgInspector to address(0) on ${chain} (${proxy})"
    # shellcheck disable=SC2086
    PROXY_ADDRESS="$proxy" forge script script/testnet/HaltLayerZeroOutbound.s.sol:HaltLayerZeroOutbound \
        --sig "rollback()" \
        --rpc-url "$rpc" \
        --private-key "$PRIVATE_KEY" \
        $bflags
}

cmd_upgrade_v2() {
    local chain="${1:?missing chain}"
    require_pk
    local pvar proxy rpc bflags
    pvar="$(proxy_var_of "$chain")"
    proxy="${!pvar:-}"
    [[ -n "$proxy" ]] || { echo "Error: ${pvar} not set. Run deploy-v1 ${chain} first." >&2; exit 1; }
    rpc="$(rpc_of "$chain")"
    assert_rpc_chain "$chain" "$rpc"
    bflags="$(broadcast_flags)"

    # Build REMOTE_DOMAINS, REMOTE_ROUTERS, and LZ_PEERS_TO_CLEAR from all other deployed rehearsal proxies
    local remote_domains="" remote_routers="" lz_peers=""
    local all_chains=("sepolia" "bsc-testnet" "irys-testnet")
    for other in "${all_chains[@]}"; do
        [[ "$other" == "$chain" ]] && continue
        local ovar oproxy
        ovar="$(proxy_var_of "$other")"
        oproxy="${!ovar:-}"
        [[ -n "$oproxy" ]] || continue

        local odid oeid
        odid="$(chain_id_of "$other")"
        oeid="$(lz_eid_of "$other")"
        remote_domains="${remote_domains:+${remote_domains},}${odid}"
        remote_routers="${remote_routers:+${remote_routers},}${oproxy}"
        lz_peers="${lz_peers:+${lz_peers},}${oeid}"
    done

    if [[ "${SKIP_CLEAR_LZ_PEERS:-false}" == "true" ]]; then
        lz_peers=""
    fi

    echo "==> Upgrading ${chain} (${proxy}) V1 -> Hyperlane V2"
    echo "    REMOTE_DOMAINS=${remote_domains}"
    echo "    REMOTE_ROUTERS=${remote_routers}"
    echo "    LZ_PEERS_TO_CLEAR=${lz_peers}"

    local out
    # shellcheck disable=SC2086
    out="$(PROXY_ADDRESS="$proxy" \
        REMOTE_DOMAINS="$remote_domains" \
        REMOTE_ROUTERS="$remote_routers" \
        LZ_PEERS_TO_CLEAR="$lz_peers" \
        forge script script/testnet/UpgradeToHyperlaneV2.s.sol:UpgradeToHyperlaneV2 \
        --rpc-url "$rpc" \
        --private-key "$PRIVATE_KEY" \
        $bflags)"
    echo "$out"

    if [[ "$DRY_RUN" == "false" ]]; then
        local v2_impl mailbox
        v2_impl="$(echo "$out" | awk '/V2_IMPL=/{print $NF}' | tail -n 1)"
        mailbox="$(echo "$out" | awk '/MAILBOX=/{print $NF}' | tail -n 1)"
        [[ -n "$v2_impl" ]] && save_kv "${pvar%_PROXY}_V2_IMPL" "$v2_impl"
        [[ -n "$mailbox" ]] && save_kv "${pvar%_PROXY}_MAILBOX" "$mailbox"
    fi
}

cmd_bridge_v2() {
    local src="${1:?missing source chain}"
    local dst="${2:?missing destination chain}"
    local amount="${3:?missing amount in wei}"
    require_pk

    local pvar proxy rpc dst_domain bflags
    pvar="$(proxy_var_of "$src")"
    proxy="${!pvar:-}"
    [[ -n "$proxy" ]] || { echo "Error: ${pvar} not set." >&2; exit 1; }
    rpc="$(rpc_of "$src")"
    assert_rpc_chain "$src" "$rpc"
    dst_domain="$(chain_id_of "$dst")"
    bflags="$(broadcast_flags)"

    echo "==> Bridging ${amount} wei via Hyperlane V2: ${src} (${proxy}) -> ${dst} (domain ${dst_domain})"
    # shellcheck disable=SC2086
    PROXY_ADDRESS="$proxy" DST_DOMAIN="$dst_domain" AMOUNT="$amount" \
        forge script script/testnet/BridgeHyperlaneV2.s.sol:BridgeHyperlaneV2 \
        --rpc-url "$rpc" \
        --private-key "$PRIVATE_KEY" \
        $bflags
}

cmd_status() {
    local chains=("sepolia" "bsc-testnet" "irys-testnet")
    for c in "${chains[@]}"; do
        local pvar proxy rpc
        pvar="$(proxy_var_of "$c")"
        proxy="${!pvar:-}"
        echo "=== ${c} ==="
        if [[ -z "$proxy" ]]; then
            echo "  (not deployed yet in ${STATE_FILE})"
            continue
        fi
        rpc="$(rpc_of "$c")"
        local raw_impl impl owner paused
        raw_impl="$(cast storage "$proxy" "$ERC1967_IMPL_SLOT" --rpc-url "$rpc" 2>/dev/null || echo "0x0")"
        impl="0x${raw_impl: -40}"
        owner="$(cast call "$proxy" "owner()(address)" --rpc-url "$rpc" 2>/dev/null || echo "err")"
        paused="$(cast call "$proxy" "paused()(bool)" --rpc-url "$rpc" 2>/dev/null || echo "err")"
        echo "  Proxy:          ${proxy}"
        echo "  Implementation: ${impl}"
        echo "  Owner:          ${owner}"
        echo "  Paused:         ${paused}"
        if [[ "$c" == "irys-testnet" ]]; then
            echo "  TotalEscrowed:  $(cast call "$proxy" "totalEscrowed()(uint256)" --rpc-url "$rpc" 2>/dev/null || echo "err")"
            echo "  TotalClaimable: $(cast call "$proxy" "totalClaimable()(uint256)" --rpc-url "$rpc" 2>/dev/null || echo "err")"
            echo "  FullyBacked:    $(cast call "$proxy" "isFullyBacked()(bool)" --rpc-url "$rpc" 2>/dev/null || echo "err")"
        else
            echo "  TotalSupply:    $(cast call "$proxy" "totalSupply()(uint256)" --rpc-url "$rpc" 2>/dev/null || echo "err")"
        fi
        local mb
        mb="$(cast call "$proxy" "mailbox()(address)" --rpc-url "$rpc" 2>/dev/null || echo "")"
        if [[ -n "$mb" ]]; then
            echo "  Version:        Hyperlane V2"
            echo "  Mailbox:        ${mb}"
            echo "  ISM:            $(cast call "$proxy" "interchainSecurityModule()(address)" --rpc-url "$rpc" 2>/dev/null || echo "err")"
            echo "  Domains:        $(cast call "$proxy" "domains()(uint32[])" --rpc-url "$rpc" 2>/dev/null || echo "err")"
        else
            echo "  Version:        LayerZero V1"
            echo "  MsgInspector:   $(cast call "$proxy" "msgInspector()(address)" --rpc-url "$rpc" 2>/dev/null || echo "err")"
        fi
    done
}

case "$CMD" in
    deploy-v1) cmd_deploy_v1 "$@" ;;
    wire-lz-peers) cmd_wire_lz_peers "$@" ;;
    halt-lz) cmd_halt_lz "$@" ;;
    rollback-lz) cmd_rollback_lz "$@" ;;
    upgrade-v2) cmd_upgrade_v2 "$@" ;;
    bridge-v2) cmd_bridge_v2 "$@" ;;
    status) cmd_status "$@" ;;
    *) echo "Unknown command: $CMD" >&2; usage; exit 1 ;;
esac
