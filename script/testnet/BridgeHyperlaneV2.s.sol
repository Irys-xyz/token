// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import { Script, console } from "forge-std/Script.sol";
import { ITokenBridge, Quote } from "../../contracts/hyperlane/interfaces/ITokenBridge.sol";

/// @title BridgeHyperlaneV2
/// @notice Executes a Hyperlane V2 `transferRemote` smoke transfer on either IrysOFTV2 or IrysNativeOFTAdapterV2.
contract BridgeHyperlaneV2 is Script {
    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address sender = vm.addr(pk);
        address proxy = vm.envAddress("PROXY_ADDRESS");
        uint32 dstDomain = uint32(vm.envUint("DST_DOMAIN"));
        address recipient = vm.envOr("RECIPIENT", sender);
        uint256 amount = vm.envUint("AMOUNT");
        bytes32 recipientB32 = bytes32(uint256(uint160(recipient)));

        Quote[] memory quotes = ITokenBridge(proxy).quoteTransferRemote(dstDomain, recipientB32, amount);
        uint256 nativeValue = quotes[0].amount;
        require(quotes[0].token == address(0), "expected native quote at index 0");

        console.log("PROXY=", proxy);
        console.log("DST_DOMAIN=", dstDomain);
        console.log("RECIPIENT=", recipient);
        console.log("AMOUNT=", amount);
        console.log("NATIVE_VALUE_REQUIRED=", nativeValue);

        vm.startBroadcast(pk);
        bytes32 messageId = ITokenBridge(proxy).transferRemote{ value: nativeValue }(
            dstDomain,
            recipientB32,
            amount
        );
        vm.stopBroadcast();

        console.log("MESSAGE_ID=", vm.toString(messageId));
        console.log("HYPERLANE_EXPLORER=", string.concat("https://explorer.hyperlane.xyz/message/", vm.toString(messageId)));
    }
}
