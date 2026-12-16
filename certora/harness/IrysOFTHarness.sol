// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import { IrysOFT } from "../../contracts/IrysOFT.sol";
import { OFTMsgCodec } from "@layerzerolabs/oft-evm/contracts/libs/OFTMsgCodec.sol";
import { ERC1967Utils } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";

/// @notice Thin Certora harness inheriting unmodified IrysOFT.
/// @dev Overrides no state-changing logic; exposes only internal view/pure helpers.
contract IrysOFTHarness is IrysOFT {
    constructor(address _lzEndpoint) IrysOFT(_lzEndpoint) {}

    function harness_initializedVersion() external view returns (uint64) {
        return _getInitializedVersion();
    }

    function harness_isInitializing() external view returns (bool) {
        return _isInitializing();
    }

    function harness_removeDust(uint256 amountLD) external view returns (uint256) {
        return _removeDust(amountLD);
    }

    function harness_toSD(uint256 amountLD) external view returns (uint64) {
        return _toSD(amountLD);
    }

    function harness_toLD(uint64 amountSD) external view returns (uint256) {
        return _toLD(amountSD);
    }

    function harness_debitView(
        uint256 amountLD,
        uint256 minAmountLD,
        uint32 dstEid
    ) external view returns (uint256 amountSentLD, uint256 amountReceivedLD) {
        return _debitView(amountLD, minAmountLD, dstEid);
    }

    function harness_stringLength(string calldata s) external pure returns (uint256) {
        return bytes(s).length;
    }

    function harness_bytes32ToAddress(bytes32 b) external pure returns (address) {
        return OFTMsgCodec.bytes32ToAddress(b);
    }

    function harness_addressToBytes32(address a) external pure returns (bytes32) {
        return OFTMsgCodec.addressToBytes32(a);
    }

    function harness_decodeSendTo(bytes calldata message) external pure returns (address) {
        return OFTMsgCodec.bytes32ToAddress(OFTMsgCodec.sendTo(message));
    }

    function harness_decodeAmountSD(bytes calldata message) external pure returns (uint64) {
        return OFTMsgCodec.amountSD(message);
    }

    function harness_isComposed(bytes calldata message) external pure returns (bool) {
        return OFTMsgCodec.isComposed(message);
    }

    function harness_implementationSlot() external view returns (address) {
        return ERC1967Utils.getImplementation();
    }

    function harness_expectedImplementationSlotConst() external pure returns (bytes32) {
        return ERC1967Utils.IMPLEMENTATION_SLOT;
    }
}
