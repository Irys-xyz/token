// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import { Script, console } from "forge-std/Script.sol";
import { IrysOFT } from "../../contracts/IrysOFT.sol";
import { IrysNativeOFTAdapter } from "../../contracts/IrysNativeOFTAdapter.sol";
import { IrysOFTV2 } from "../../contracts/IrysOFTV2.sol";
import { IrysNativeOFTAdapterV2 } from "../../contracts/IrysNativeOFTAdapterV2.sol";
import { IMailbox } from "../../contracts/hyperlane/interfaces/IMailbox.sol";
import { TestnetHyperlaneMailbox, TestnetHyperlaneIsm } from "../../contracts/mocks/TestnetHyperlaneMailbox.sol";

/// @title UpgradeToHyperlaneV2
/// @notice Rehearses Phase 5 Steps 3-4 atomically on a live V1 proxy:
///         1. Snapshots all pre-upgrade V1 storage state.
///         2. Optionally clears old LayerZero peers (`LZ_PEERS_TO_CLEAR`).
///         3. Deploys V2 implementation wired to the chain's Hyperlane Mailbox.
///         4. Calls `upgradeToAndCall(v2Impl, initializeV2(...))`.
///         5. Verifies every pre-upgrade storage variable was preserved byte-for-byte.
contract UpgradeToHyperlaneV2 is Script {
    // Canonical Hyperlane V3 Testnet Mailboxes (from hyperlane-xyz/hyperlane-registry)
    address internal constant HL_MAILBOX_SEPOLIA = 0xfFAEF09B3cd11D9b20d1a19bECca54EEC2884766;
    address internal constant HL_MAILBOX_BSC_TESTNET = 0xF9F6F5646F478d5ab4e20B0F910C92F1CCC9Cc6D;

    uint256 internal constant DEFAULT_DEST_GAS = 200_000;

    struct UpgradeConfig {
        uint256 pk;
        address proxy;
        uint32[] remoteDomains;
        bytes32[] remoteRouters;
        uint256[] gasLimits;
        uint32[] lzPeersToClear;
    }

    struct OftSnapshot {
        string name;
        string symbol;
        address owner;
        address pendingOwner;
        bool paused;
        uint256 totalSupply;
        uint256 ownerBalance;
    }

    struct AdapterSnapshot {
        address owner;
        address pendingOwner;
        bool paused;
        bool shutdown;
        uint256 totalEscrowed;
        uint256 totalClaimable;
        uint256 emergencyUnlockTime;
        uint256 nativeBalance;
    }

    function run() external {
        uint32[] memory remoteDomains = _parseUint32List(vm.envOr("REMOTE_DOMAINS", string("")));
        bytes32[] memory remoteRouters = _parseAddressListToBytes32(vm.envOr("REMOTE_ROUTERS", string("")));
        require(remoteDomains.length == remoteRouters.length, "REMOTE_DOMAINS/REMOTE_ROUTERS length mismatch");

        uint256 destGas = vm.envOr("DESTINATION_GAS", DEFAULT_DEST_GAS);
        uint256[] memory gasLimits = new uint256[](remoteDomains.length);
        for (uint256 i = 0; i < remoteDomains.length; ++i) {
            gasLimits[i] = destGas;
        }

        UpgradeConfig memory cfg = UpgradeConfig({
            pk: vm.envUint("PRIVATE_KEY"),
            proxy: vm.envAddress("PROXY_ADDRESS"),
            remoteDomains: remoteDomains,
            remoteRouters: remoteRouters,
            gasLimits: gasLimits,
            lzPeersToClear: _parseUint32List(vm.envOr("LZ_PEERS_TO_CLEAR", string("")))
        });

        if (block.chainid == 1270) {
            _upgradeAdapter(cfg);
        } else if (block.chainid == 11155111 || block.chainid == 97) {
            _upgradeOft(cfg);
        } else {
            revert("Unsupported testnet chainId (expected 1270, 11155111, or 97)");
        }
    }

    function _resolveHyperlaneInfra(
        uint256 chainId
    ) internal returns (address mailboxAddr, address hookAddr, address ismAddr) {
        address defaultMailbox = address(0);
        if (chainId == 11155111) defaultMailbox = HL_MAILBOX_SEPOLIA;
        if (chainId == 97) defaultMailbox = HL_MAILBOX_BSC_TESTNET;

        mailboxAddr = vm.envOr("HYPERLANE_MAILBOX", defaultMailbox);
        bool deployMock = vm.envOr("DEPLOY_MOCK_MAILBOX", chainId == 1270 && mailboxAddr == address(0));

        if (mailboxAddr == address(0)) {
            require(deployMock, "Set HYPERLANE_MAILBOX or DEPLOY_MOCK_MAILBOX=true");
            TestnetHyperlaneIsm mockIsm = new TestnetHyperlaneIsm();
            uint256 mockFee = vm.envOr("MOCK_MAILBOX_FEE_WEI", uint256(0.001 ether));
            TestnetHyperlaneMailbox mockMailbox = new TestnetHyperlaneMailbox(
                uint32(chainId),
                address(mockIsm),
                mockFee
            );
            mailboxAddr = address(mockMailbox);
            ismAddr = address(mockIsm);
            hookAddr = address(0);
            console.log("MOCK_MAILBOX=", mailboxAddr);
            console.log("MOCK_ISM=", ismAddr);
            return (mailboxAddr, hookAddr, ismAddr);
        }

        hookAddr = vm.envOr("HYPERLANE_HOOK", address(0));
        ismAddr = vm.envOr("HYPERLANE_ISM", address(IMailbox(mailboxAddr).defaultIsm()));
        require(ismAddr != address(0), "HYPERLANE_ISM resolved to zero");
    }

    function _upgradeOft(UpgradeConfig memory cfg) internal {
        IrysOFT v1 = IrysOFT(cfg.proxy);
        address ownerBefore = v1.owner();
        OftSnapshot memory snap = OftSnapshot({
            name: v1.name(),
            symbol: v1.symbol(),
            owner: ownerBefore,
            pendingOwner: v1.pendingOwner(),
            paused: v1.paused(),
            totalSupply: v1.totalSupply(),
            ownerBalance: v1.balanceOf(ownerBefore)
        });

        vm.startBroadcast(cfg.pk);
        for (uint256 i = 0; i < cfg.lzPeersToClear.length; ++i) {
            v1.setPeer(cfg.lzPeersToClear[i], bytes32(0));
        }

        (address mailboxAddr, address hookAddr, address ismAddr) = _resolveHyperlaneInfra(block.chainid);
        IrysOFTV2 v2Impl = new IrysOFTV2(mailboxAddr);

        v1.upgradeToAndCall(
            address(v2Impl),
            abi.encodeCall(
                IrysOFTV2.initializeV2,
                (hookAddr, ismAddr, cfg.remoteDomains, cfg.remoteRouters, cfg.gasLimits)
            )
        );
        vm.stopBroadcast();

        // Post-upgrade storage preservation assertions
        IrysOFTV2 v2 = IrysOFTV2(cfg.proxy);
        require(keccak256(bytes(v2.name())) == keccak256(bytes(snap.name)), "name corrupted");
        require(keccak256(bytes(v2.symbol())) == keccak256(bytes(snap.symbol)), "symbol corrupted");
        require(v2.owner() == snap.owner, "owner corrupted");
        require(v2.pendingOwner() == snap.pendingOwner, "pendingOwner corrupted");
        require(v2.paused() == snap.paused, "paused corrupted");
        require(v2.totalSupply() == snap.totalSupply, "totalSupply corrupted");
        require(v2.balanceOf(snap.owner) == snap.ownerBalance, "owner balance corrupted");
        require(address(v2.mailbox()) == mailboxAddr, "mailbox mismatch");
        require(address(v2.interchainSecurityModule()) == ismAddr, "ism mismatch");

        console.log("UPGRADED=OFT_V2");
        console.log("PROXY=", cfg.proxy);
        console.log("V2_IMPL=", address(v2Impl));
        console.log("MAILBOX=", mailboxAddr);
        console.log("ISM=", ismAddr);
        console.log("HOOK=", hookAddr);
        console.log("TOTAL_SUPPLY_PRESERVED=", v2.totalSupply());
    }

    function _upgradeAdapter(UpgradeConfig memory cfg) internal {
        address payable proxy = payable(cfg.proxy);
        IrysNativeOFTAdapter v1 = IrysNativeOFTAdapter(proxy);
        AdapterSnapshot memory snap = AdapterSnapshot({
            owner: v1.owner(),
            pendingOwner: v1.pendingOwner(),
            paused: v1.paused(),
            shutdown: v1.shutdown(),
            totalEscrowed: v1.totalEscrowed(),
            totalClaimable: v1.totalClaimable(),
            emergencyUnlockTime: v1.emergencyUnlockTime(),
            nativeBalance: proxy.balance
        });

        vm.startBroadcast(cfg.pk);
        for (uint256 i = 0; i < cfg.lzPeersToClear.length; ++i) {
            v1.setPeer(cfg.lzPeersToClear[i], bytes32(0));
        }

        (address mailboxAddr, address hookAddr, address ismAddr) = _resolveHyperlaneInfra(block.chainid);
        IrysNativeOFTAdapterV2 v2Impl = new IrysNativeOFTAdapterV2(mailboxAddr);

        v1.upgradeToAndCall(
            address(v2Impl),
            abi.encodeCall(
                IrysNativeOFTAdapterV2.initializeV2,
                (hookAddr, ismAddr, cfg.remoteDomains, cfg.remoteRouters, cfg.gasLimits)
            )
        );
        vm.stopBroadcast();

        // Post-upgrade storage preservation assertions
        IrysNativeOFTAdapterV2 v2 = IrysNativeOFTAdapterV2(proxy);
        require(v2.owner() == snap.owner, "owner corrupted");
        require(v2.pendingOwner() == snap.pendingOwner, "pendingOwner corrupted");
        require(v2.paused() == snap.paused, "paused corrupted");
        require(v2.shutdown() == snap.shutdown, "shutdown corrupted");
        require(v2.totalEscrowed() == snap.totalEscrowed, "totalEscrowed corrupted");
        require(v2.totalClaimable() == snap.totalClaimable, "totalClaimable corrupted");
        require(v2.emergencyUnlockTime() == snap.emergencyUnlockTime, "emergencyUnlockTime corrupted");
        require(proxy.balance == snap.nativeBalance, "native balance changed");
        require(v2.isFullyBacked(), "adapter not fully backed");
        require(address(v2.mailbox()) == mailboxAddr, "mailbox mismatch");
        require(address(v2.interchainSecurityModule()) == ismAddr, "ism mismatch");

        console.log("UPGRADED=ADAPTER_V2");
        console.log("PROXY=", cfg.proxy);
        console.log("V2_IMPL=", address(v2Impl));
        console.log("MAILBOX=", mailboxAddr);
        console.log("ISM=", ismAddr);
        console.log("HOOK=", hookAddr);
        console.log("TOTAL_ESCROWED_PRESERVED=", v2.totalEscrowed());
    }

    function _parseUint32List(string memory csv) internal pure returns (uint32[] memory) {
        bytes memory b = bytes(csv);
        if (b.length == 0) return new uint32[](0);

        uint256 count = 1;
        for (uint256 i = 0; i < b.length; ++i) {
            if (b[i] == ",") count++;
        }

        uint32[] memory out = new uint32[](count);
        uint256 idx = 0;
        uint256 start = 0;
        for (uint256 i = 0; i <= b.length; ++i) {
            if (i == b.length || b[i] == ",") {
                out[idx++] = uint32(_parseUintSlice(b, start, i));
                start = i + 1;
            }
        }
        return out;
    }

    function _parseAddressListToBytes32(string memory csv) internal pure returns (bytes32[] memory) {
        bytes memory b = bytes(csv);
        if (b.length == 0) return new bytes32[](0);

        uint256 count = 1;
        for (uint256 i = 0; i < b.length; ++i) {
            if (b[i] == ",") count++;
        }

        bytes32[] memory out = new bytes32[](count);
        uint256 idx = 0;
        uint256 start = 0;
        for (uint256 i = 0; i <= b.length; ++i) {
            if (i == b.length || b[i] == ",") {
                address a = _parseHexAddressSlice(b, start, i);
                out[idx++] = bytes32(uint256(uint160(a)));
                start = i + 1;
            }
        }
        return out;
    }

    function _parseUintSlice(bytes memory b, uint256 start, uint256 end) internal pure returns (uint256 val) {
        require(end > start, "empty uint item");
        for (uint256 i = start; i < end; ++i) {
            uint8 c = uint8(b[i]);
            require(c >= 48 && c <= 57, "invalid uint digit");
            val = val * 10 + (c - 48);
        }
    }

    function _parseHexAddressSlice(bytes memory b, uint256 start, uint256 end) internal pure returns (address) {
        require(end - start == 42 && b[start] == "0" && (b[start + 1] == "x" || b[start + 1] == "X"), "invalid address");
        uint160 acc = 0;
        for (uint256 i = start + 2; i < end; ++i) {
            uint8 c = uint8(b[i]);
            uint8 nibble;
            if (c >= 48 && c <= 57) nibble = c - 48;
            else if (c >= 65 && c <= 70) nibble = c - 55;
            else if (c >= 97 && c <= 102) nibble = c - 87;
            else revert("invalid hex char");
            acc = (acc << 4) | uint160(nibble);
        }
        return address(acc);
    }
}
