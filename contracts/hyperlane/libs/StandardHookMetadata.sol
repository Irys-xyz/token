// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

/// @title StandardHookMetadata
/// @notice Wire-compatible encoder/decoder for Hyperlane V3 StandardHookMetadata (variant = 1).
/// @dev Layout:
///      [0:2]   uint16  variant = 1
///      [2:34]  uint256 msgValue
///      [34:66] uint256 gasLimit
///      [66:86] address refundAddress
library StandardHookMetadata {
    uint8 private constant VARIANT_OFFSET = 0;
    uint8 private constant MSG_VALUE_OFFSET = 2;
    uint8 private constant GAS_LIMIT_OFFSET = 34;
    uint8 private constant REFUND_ADDRESS_OFFSET = 66;

    uint16 internal constant VARIANT = 1;
    uint8 internal constant MIN_METADATA_LENGTH = 86;

    function formatMetadata(
        uint256 _msgValue,
        uint256 _gasLimit,
        address _refundAddress,
        bytes memory _customMetadata
    ) internal pure returns (bytes memory) {
        return abi.encodePacked(VARIANT, _msgValue, _gasLimit, _refundAddress, _customMetadata);
    }

    function formatMetadata(
        uint256 _msgValue,
        uint256 _gasLimit,
        address _refundAddress
    ) internal pure returns (bytes memory buf) {
        buf = new bytes(MIN_METADATA_LENGTH);
        assembly ("memory-safe") {
            mstore(add(buf, 32), or(shl(240, 1), shr(16, _msgValue)))
            mstore(add(buf, 64), or(shl(240, _msgValue), shr(16, _gasLimit)))
            mstore(
                add(buf, 96),
                or(shl(240, _gasLimit), shl(80, and(_refundAddress, 0xffffffffffffffffffffffffffffffffffffffff)))
            )
        }
    }

    function overrideGasLimit(uint256 _gasLimit) internal view returns (bytes memory) {
        return formatMetadata(0, _gasLimit, msg.sender);
    }

    function variant(bytes calldata _metadata) internal pure returns (uint16) {
        if (_metadata.length < MSG_VALUE_OFFSET) return 0;
        return uint16(bytes2(_metadata[VARIANT_OFFSET:MSG_VALUE_OFFSET]));
    }

    function msgValue(bytes calldata _metadata, uint256 _default) internal pure returns (uint256) {
        if (_metadata.length < GAS_LIMIT_OFFSET) return _default;
        return uint256(bytes32(_metadata[MSG_VALUE_OFFSET:GAS_LIMIT_OFFSET]));
    }

    function gasLimit(bytes calldata _metadata, uint256 _default) internal pure returns (uint256) {
        if (_metadata.length < REFUND_ADDRESS_OFFSET) return _default;
        return uint256(bytes32(_metadata[GAS_LIMIT_OFFSET:REFUND_ADDRESS_OFFSET]));
    }

    function refundAddress(bytes calldata _metadata, address _default) internal pure returns (address) {
        if (_metadata.length < MIN_METADATA_LENGTH) return _default;
        return address(bytes20(_metadata[REFUND_ADDRESS_OFFSET:MIN_METADATA_LENGTH]));
    }
}
