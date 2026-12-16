// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import { IrysNativeOFTAdapterV2 } from "../../contracts/IrysNativeOFTAdapterV2.sol";
import { TokenMessage } from "../../contracts/hyperlane/libs/TokenMessage.sol";

/// @notice Thin Certora harness inheriting unmodified IrysNativeOFTAdapterV2.
/// @dev Overrides no state-changing logic; exposes only pure/view inspection helpers.
contract IrysNativeOFTAdapterV2Harness is IrysNativeOFTAdapterV2 {
    constructor(address _mailbox) IrysNativeOFTAdapterV2(_mailbox) {}

    function harness_initializedVersion() external view returns (uint64) {
        return _getInitializedVersion();
    }

    function harness_decodeRecipientAddr(bytes calldata message) external pure returns (address) {
        return TokenMessage.recipientAddress(message);
    }

    function harness_decodeAmount(bytes calldata message) external pure returns (uint256) {
        return TokenMessage.amount(message);
    }

    function harness_bytes32ToAddress(bytes32 b) external pure returns (address) {
        return address(uint160(uint256(b)));
    }
}
