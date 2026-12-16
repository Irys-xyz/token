// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import { IrysNativeOFTAdapter } from "../IrysNativeOFTAdapter.sol";

/// @title IrysNativeOFTAdapterTestable
/// @notice TESTNET ONLY: Identical to IrysNativeOFTAdapter but with 5-minute emergency timelock
/// @dev DO NOT USE IN PRODUCTION. This contract has a reduced timelock for testing purposes.
/// @custom:oz-upgrades-unsafe-allow constructor
contract IrysNativeOFTAdapterTestable is IrysNativeOFTAdapter {
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(address _lzEndpoint) IrysNativeOFTAdapter(_lzEndpoint) {}

    /// @notice TESTNET ONLY: 5-minute timelock instead of 2 days
    function emergencyTimelockDuration() public pure override returns (uint256) {
        return 5 minutes;
    }
}
