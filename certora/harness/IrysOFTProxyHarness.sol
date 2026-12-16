// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import { ERC1967Utils } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import { Address } from "@openzeppelin/contracts/utils/Address.sol";
import { StorageSlot } from "@openzeppelin/contracts/utils/StorageSlot.sol";

interface IIrysOFTProxyTarget {
    function initialize(string memory _name, string memory _symbol, address _delegate, uint256 _totalSupply) external;
    function upgradeToAndCall(address newImplementation, bytes memory data) external payable;
    function proxiableUUID() external view returns (bytes32);
    function owner() external view returns (address);
    function pendingOwner() external view returns (address);
    function paused() external view returns (bool);
    function totalSupply() external view returns (uint256);
    function balanceOf(address account) external view returns (uint256);
    function pause() external;
    function transfer(address to, uint256 amount) external returns (bool);
}

/// @notice Typed ERC-1967 proxy harness delegating directly to unmodified contracts/IrysOFT.sol.
/// @dev Avoids opaque assembly fallback so Certora resolves delegatecalls into IrysOFT precisely.
contract IrysOFTProxyHarness {
    address public immutable initialImplementation;

    constructor(address _implementation) {
        initialImplementation = _implementation;
        StorageSlot.getAddressSlot(ERC1967Utils.IMPLEMENTATION_SLOT).value = _implementation;
    }

    function getImplementation() external view returns (address) {
        return ERC1967Utils.getImplementation();
    }

    function initialize(
        string memory _name,
        string memory _symbol,
        address _delegate,
        uint256 _totalSupply
    ) external {
        Address.functionDelegateCall(
            initialImplementation,
            abi.encodeCall(IIrysOFTProxyTarget.initialize, (_name, _symbol, _delegate, _totalSupply))
        );
    }

    function upgradeToAndCall(address newImplementation, bytes memory data) external payable {
        Address.functionDelegateCall(
            initialImplementation,
            abi.encodeCall(IIrysOFTProxyTarget.upgradeToAndCall, (newImplementation, data))
        );
    }

    function proxiableUUID() external returns (bytes32) {
        bytes memory ret = Address.functionDelegateCall(
            initialImplementation,
            abi.encodeCall(IIrysOFTProxyTarget.proxiableUUID, ())
        );
        return abi.decode(ret, (bytes32));
    }

    function owner() external returns (address) {
        bytes memory ret = Address.functionDelegateCall(
            initialImplementation,
            abi.encodeCall(IIrysOFTProxyTarget.owner, ())
        );
        return abi.decode(ret, (address));
    }

    function pendingOwner() external returns (address) {
        bytes memory ret = Address.functionDelegateCall(
            initialImplementation,
            abi.encodeCall(IIrysOFTProxyTarget.pendingOwner, ())
        );
        return abi.decode(ret, (address));
    }

    function paused() external returns (bool) {
        bytes memory ret = Address.functionDelegateCall(
            initialImplementation,
            abi.encodeCall(IIrysOFTProxyTarget.paused, ())
        );
        return abi.decode(ret, (bool));
    }

    function totalSupply() external returns (uint256) {
        bytes memory ret = Address.functionDelegateCall(
            initialImplementation,
            abi.encodeCall(IIrysOFTProxyTarget.totalSupply, ())
        );
        return abi.decode(ret, (uint256));
    }

    function balanceOf(address account) external returns (uint256) {
        bytes memory ret = Address.functionDelegateCall(
            initialImplementation,
            abi.encodeCall(IIrysOFTProxyTarget.balanceOf, (account))
        );
        return abi.decode(ret, (uint256));
    }

    function pause() external {
        Address.functionDelegateCall(
            initialImplementation,
            abi.encodeCall(IIrysOFTProxyTarget.pause, ())
        );
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        bytes memory ret = Address.functionDelegateCall(
            initialImplementation,
            abi.encodeCall(IIrysOFTProxyTarget.transfer, (to, amount))
        );
        return abi.decode(ret, (bool));
    }
}
