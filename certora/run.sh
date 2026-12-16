#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

usage() {
    cat <<'EOF'
Usage: ./certora/run.sh [target] [extra certoraRun args...]

Targets:
  all                    Run all 5 V1 and V2 specs (default)
  v1                     Run V1 specs (IrysOFT, IrysOFTProxy, IrysNativeOFTAdapter)
  v2                     Run V2 specs (IrysOFTV2, IrysNativeOFTAdapterV2)
  IrysOFT                Run certora/conf/IrysOFT.conf
  IrysOFTProxy           Run certora/conf/IrysOFTProxy.conf
  IrysNativeOFTAdapter   Run certora/conf/IrysNativeOFTAdapter.conf
  IrysOFTV2              Run certora/conf/IrysOFTV2.conf
  IrysNativeOFTAdapterV2 Run certora/conf/IrysNativeOFTAdapterV2.conf

Environment overrides:
  SOLC_PATH    Explicit path to solc 0.8.22 binary
  CERTORA      Directory containing emv.jar for local proving (auto-detected if installed)
  CERTORAKEY   API key for Certora Cloud (if --server is passed or no local emv.jar exists)
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    usage
    exit 0
fi

TARGET="all"
if [[ $# -gt 0 && "${1}" != -* ]]; then
    TARGET="$1"
    shift
fi

resolve_solc() {
    if [[ -n "${SOLC_PATH:-}" && -x "${SOLC_PATH}" ]]; then
        echo "${SOLC_PATH}"
        return 0
    fi
    local candidates=(
        "${HOME}/.local/share/svm/0.8.22/solc-0.8.22"
        "${HOME}/.solc-select/artifacts/solc-0.8.22/solc-0.8.22"
        "${HOME}/.cache/hardhat-nodejs/compilers-v2/linux-amd64/solc-linux-amd64-v0.8.22+commit.4fc1097e"
    )
    for c in "${candidates[@]}"; do
        if [[ -x "$c" ]]; then
            echo "$c"
            return 0
        fi
    done
    if command -v solc-0.8.22 >/dev/null 2>&1; then
        command -v solc-0.8.22
        return 0
    fi
    if command -v solc >/dev/null 2>&1; then
        command -v solc
        return 0
    fi
    echo "Error: solc 0.8.22 not found. Run 'forge build' once or set SOLC_PATH." >&2
    exit 1
}

resolve_certora_jar_dir() {
    if [[ -n "${CERTORA:-}" && -f "${CERTORA}/emv.jar" ]]; then
        echo "${CERTORA}"
        return 0
    fi
    local certora_bin
    certora_bin="$(command -v certoraRun || true)"
    if [[ -z "$certora_bin" ]]; then
        echo "Error: certoraRun not found in PATH." >&2
        exit 1
    fi
    # Walk up to 4 wrapper hops (Nix wrapProgram chains) to locate site-packages/certora_jars
    local cur="$certora_bin"
    local hop next jar_dir found
    for hop in 1 2 3 4; do
        jar_dir="$(grep -oE '/nix/store/[^'\''": ]+certora-cli[^'\''": ]+' "$cur" 2>/dev/null | head -n 1 || true)"
        if [[ -n "$jar_dir" ]]; then
            # Strip trailing /bin/... to get the package root
            jar_dir="${jar_dir%%/bin/*}"
            found="$(find "$jar_dir" -maxdepth 5 -name 'emv.jar' 2>/dev/null | head -n 1 || true)"
            if [[ -n "$found" ]]; then
                dirname "$found"
                return 0
            fi
        fi
        next="$(grep -E '^exec ' "$cur" 2>/dev/null | grep -oE '"/[^"]+"' | tr -d '"' | tail -n 1 || true)"
        if [[ -n "$next" && -f "$next" && "$next" != "$cur" ]]; then
            cur="$next"
        else
            break
        fi
    done
    # Fallback: check python3 site-packages for certora_jars
    local py_found
    py_found="$(python3 -c 'import certora_jars, pathlib; print(pathlib.Path(certora_jars.__file__).parent)' 2>/dev/null || true)"
    if [[ -n "$py_found" && -f "${py_found}/emv.jar" ]]; then
        echo "$py_found"
        return 0
    fi
    return 1
}

SOLC_BIN="$(resolve_solc)"
if [[ -z "${CERTORA:-}" ]]; then
    if DETECTED_CERTORA="$(resolve_certora_jar_dir)"; then
        export CERTORA="$DETECTED_CERTORA"
    fi
fi

run_conf() {
    local conf="$1"
    shift
    echo "==> Running Certora Prover: ${conf} (solc: ${SOLC_BIN})"
    certoraRun "$conf" --solc "$SOLC_BIN" "$@"
}

case "$TARGET" in
    all)
        run_conf "certora/conf/IrysOFT.conf" "$@"
        run_conf "certora/conf/IrysOFTProxy.conf" "$@"
        run_conf "certora/conf/IrysNativeOFTAdapter.conf" "$@"
        run_conf "certora/conf/IrysOFTV2.conf" "$@"
        run_conf "certora/conf/IrysNativeOFTAdapterV2.conf" "$@"
        ;;
    v1)
        run_conf "certora/conf/IrysOFT.conf" "$@"
        run_conf "certora/conf/IrysOFTProxy.conf" "$@"
        run_conf "certora/conf/IrysNativeOFTAdapter.conf" "$@"
        ;;
    v2)
        run_conf "certora/conf/IrysOFTV2.conf" "$@"
        run_conf "certora/conf/IrysNativeOFTAdapterV2.conf" "$@"
        ;;
    IrysOFT)
        run_conf "certora/conf/IrysOFT.conf" "$@"
        ;;
    IrysOFTProxy)
        run_conf "certora/conf/IrysOFTProxy.conf" "$@"
        ;;
    IrysNativeOFTAdapter)
        run_conf "certora/conf/IrysNativeOFTAdapter.conf" "$@"
        ;;
    IrysOFTV2)
        run_conf "certora/conf/IrysOFTV2.conf" "$@"
        ;;
    IrysNativeOFTAdapterV2)
        run_conf "certora/conf/IrysNativeOFTAdapterV2.conf" "$@"
        ;;
    *)
        echo "Unknown target: $TARGET" >&2
        usage
        exit 1
        ;;
esac
