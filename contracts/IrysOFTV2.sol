// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import { Initializable } from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import { PausableUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import { ERC20Upgradeable } from "@openzeppelin/contracts-upgradeable/token/ERC20/ERC20Upgradeable.sol";
import { OwnableUpgradeable } from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";

import { HyperlaneTokenRouterUpgradeable } from "./hyperlane/HyperlaneTokenRouterUpgradeable.sol";

/// @title IrysOFTV2
/// @notice In-place UUPS V2 implementation for ETH and BSC Irys proxies migrating from LayerZero V2 to Hyperlane.
/// @dev Preserves V1's exact storage layout: linear slot 0 (`_pendingOwner`) and OZ v5 ERC-7201 namespaces
///      (`Initializable`, `ERC20`, `Ownable`, `Pausable`). All Hyperlane state lives in `irys.storage.HyperlaneRouter`.
/// @custom:oz-upgrades-unsafe-allow constructor
/// @custom:oz-upgrades-unsafe-allow state-variable-immutable
contract IrysOFTV2 is
    Initializable,
    PausableUpgradeable,
    UUPSUpgradeable,
    ERC20Upgradeable,
    OwnableUpgradeable,
    HyperlaneTokenRouterUpgradeable
{
    // Linear slot 0 — MUST remain identical to V1 IrysOFT
    address private _pendingOwner;

    error IrysOFT__ZeroAddress();
    error IrysOFT__RenounceOwnershipDisabled();
    error IrysOFT__NotPendingOwner();
    error IrysOFT__InvalidImplementation();

    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferCanceled();
    event UpgradedToHyperlaneV2(address indexed hook, address indexed ism, uint256 domainCount);

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(address _mailbox) HyperlaneTokenRouterUpgradeable(_mailbox) {
        _disableInitializers();
    }

    /// @notice Atomically configures Hyperlane routing during `upgradeToAndCall` from V1.
    function initializeV2(
        address _hook,
        address _ism,
        uint32[] calldata _domains,
        bytes32[] calldata _routers,
        uint256[] calldata _gasLimits
    ) external onlyOwner reinitializer(2) {
        __HyperlaneTokenRouter_init(_hook, _ism, _domains, _routers, _gasLimits);
        emit UpgradedToHyperlaneV2(_hook, _ism, _domains.length);
    }

    /// @inheritdoc HyperlaneTokenRouterUpgradeable
    function token() public view override returns (address) {
        return address(this);
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    function pendingOwner() public view virtual returns (address) {
        return _pendingOwner;
    }

    function transferOwnership(address newOwner) public virtual override onlyOwner {
        if (newOwner == address(0)) revert IrysOFT__ZeroAddress();
        if (_pendingOwner != address(0)) {
            emit OwnershipTransferCanceled();
        }
        _pendingOwner = newOwner;
        emit OwnershipTransferStarted(owner(), newOwner);
    }

    function acceptOwnership() public virtual {
        if (msg.sender != _pendingOwner) revert IrysOFT__NotPendingOwner();
        delete _pendingOwner;
        _transferOwnership(msg.sender);
    }

    function cancelOwnershipTransfer() public virtual onlyOwner {
        delete _pendingOwner;
        emit OwnershipTransferCanceled();
    }

    function renounceOwnership() public view override onlyOwner {
        revert IrysOFT__RenounceOwnershipDisabled();
    }

    function _authorizeUpgrade(address newImplementation) internal view override onlyOwner {
        if (newImplementation == address(0)) revert IrysOFT__ZeroAddress();
        if (newImplementation.code.length == 0) revert IrysOFT__InvalidImplementation();
    }

    function _transferFromSender(uint256 _amount) internal override {
        _burn(msg.sender, _amount);
    }

    function _transferTo(address _recipient, uint256 _amount, uint32) internal override {
        _mint(_recipient, _amount);
    }

    function _update(address from, address to, uint256 amount) internal override {
        if (paused()) {
            revert EnforcedPause();
        }
        super._update(from, to, amount);
    }
}
