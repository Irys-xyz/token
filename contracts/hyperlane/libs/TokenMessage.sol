// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

/// @title TokenMessage
/// @notice Wire-compatible encoder/decoder for Hyperlane Warp Route TokenMessage payloads.
/// @dev Layout: [0:32] bytes32 recipient | [32:64] uint256 amount | [64:] optional metadata
library TokenMessage {
    uint8 internal constant RECIPIENT_OFFSET = 0;
    uint8 internal constant AMOUNT_OFFSET = 32;
    uint8 internal constant METADATA_OFFSET = 64;

    error TokenMessage__InvalidLength(uint256 length);

    function format(bytes32 _recipient, uint256 _amount) internal pure returns (bytes memory) {
        return abi.encodePacked(_recipient, _amount);
    }

    function format(
        bytes32 _recipient,
        uint256 _amount,
        bytes memory _metadata
    ) internal pure returns (bytes memory) {
        return abi.encodePacked(_recipient, _amount, _metadata);
    }

    function recipient(bytes calldata _message) internal pure returns (bytes32) {
        if (_message.length < METADATA_OFFSET) revert TokenMessage__InvalidLength(_message.length);
        return bytes32(_message[RECIPIENT_OFFSET:AMOUNT_OFFSET]);
    }

    function amount(bytes calldata _message) internal pure returns (uint256) {
        if (_message.length < METADATA_OFFSET) revert TokenMessage__InvalidLength(_message.length);
        return uint256(bytes32(_message[AMOUNT_OFFSET:METADATA_OFFSET]));
    }

    function recipientAddress(bytes calldata _message) internal pure returns (address) {
        return address(uint160(uint256(recipient(_message))));
    }

    function metadata(bytes calldata _message) internal pure returns (bytes calldata) {
        if (_message.length < METADATA_OFFSET) revert TokenMessage__InvalidLength(_message.length);
        return _message[METADATA_OFFSET:];
    }
}
