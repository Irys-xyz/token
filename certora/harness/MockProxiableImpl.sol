// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import { IERC1822Proxiable } from "@openzeppelin/contracts/interfaces/draft-IERC1822.sol";
import { ERC1967Utils } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";

/// @notice Valid ERC-1822 UUPS target implementation for upgrade verification.
contract MockValidUUPSImpl is IERC1822Proxiable {
    function proxiableUUID() external pure override returns (bytes32) {
        return ERC1967Utils.IMPLEMENTATION_SLOT;
    }
}

/// @notice Invalid target returning a wrong ERC-1822 storage slot.
contract MockWrongSlotImpl is IERC1822Proxiable {
    function proxiableUUID() external pure override returns (bytes32) {
        return bytes32(uint256(1));
    }
}

/// @notice Non-UUPS target whose proxiableUUID() call reverts (as any non-ERC1822 contract does).
contract MockRevertingProxiableImpl is IERC1822Proxiable {
    error NotProxiable();

    function proxiableUUID() external pure override returns (bytes32) {
        revert NotProxiable();
    }
}
