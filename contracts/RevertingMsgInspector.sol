// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import { IOAppMsgInspector } from "@layerzerolabs/oapp-evm/contracts/oapp/interfaces/IOAppMsgInspector.sol";

/// @title RevertingMsgInspector
/// @notice Temporary LayerZero OApp message inspector used during migration cutover to halt outbound
///         LayerZero `send()` calls without pausing ERC-20 transfers or blocking inbound `lzReceive()` settlement.
contract RevertingMsgInspector is IOAppMsgInspector {
    error OutboundBridgingHalted();

    function inspect(bytes calldata, bytes calldata) external pure override returns (bool) {
        revert OutboundBridgingHalted();
    }
}
