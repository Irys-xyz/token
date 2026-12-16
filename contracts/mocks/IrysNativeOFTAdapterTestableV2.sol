// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import { IrysNativeOFTAdapterTestable } from "./IrysNativeOFTAdapterTestable.sol";

/// @title IrysNativeOFTAdapterTestableV2
/// @notice TESTNET ONLY: V2 upgrade target for testing UUPS upgradability
/// @dev Adds a version() function to verify upgrade succeeded
/// @custom:oz-upgrades-unsafe-allow constructor
contract IrysNativeOFTAdapterTestableV2 is IrysNativeOFTAdapterTestable {
    /// @notice Returns the contract version
    /// @return The version string "2.0.0"
    function version() external pure returns (string memory) {
        return "2.0.0";
    }

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(address _lzEndpoint) IrysNativeOFTAdapterTestable(_lzEndpoint) {}
}
