// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import { Script, console } from "forge-std/Script.sol";
import { RevertingMsgInspector } from "../../contracts/RevertingMsgInspector.sol";

interface IHasMsgInspector {
    function setMsgInspector(address _msgInspector) external;
    function msgInspector() external view returns (address);
}

/// @title HaltLayerZeroOutbound
/// @notice Phase 5 Step 1 rehearsal: deploys RevertingMsgInspector and attaches it to a V1 proxy
///         to halt outbound LayerZero sends without pausing ERC-20 transfers or inbound settlement.
contract HaltLayerZeroOutbound is Script {
    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address proxy = vm.envAddress("PROXY_ADDRESS");
        address existingInspector = vm.envOr("REVERTING_INSPECTOR", address(0));

        vm.startBroadcast(pk);
        address inspector = existingInspector;
        if (inspector == address(0)) {
            inspector = address(new RevertingMsgInspector());
        }
        IHasMsgInspector(proxy).setMsgInspector(inspector);
        vm.stopBroadcast();

        require(IHasMsgInspector(proxy).msgInspector() == inspector, "inspector not set");
        console.log("PROXY=", proxy);
        console.log("REVERTING_INSPECTOR=", inspector);
    }

    /// @notice Rollback helper: clears msgInspector back to address(0) to re-enable LayerZero sends.
    function rollback() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address proxy = vm.envAddress("PROXY_ADDRESS");

        vm.startBroadcast(pk);
        IHasMsgInspector(proxy).setMsgInspector(address(0));
        vm.stopBroadcast();

        require(IHasMsgInspector(proxy).msgInspector() == address(0), "inspector not cleared");
        console.log("ROLLBACK_OK_PROXY=", proxy);
    }
}
