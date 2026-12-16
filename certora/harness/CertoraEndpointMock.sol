// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import { MessagingParams, MessagingFee, MessagingReceipt } from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";

/// @title CertoraEndpointMock
/// @notice Minimal LayerZero V2 endpoint model for Certora formal verification of IrysNativeOFTAdapter.
/// @dev Models payable fee forwarding, delegate tracking, and compose queue registration without
///      pulling in the full ULN / DVN / Executor stack.
contract CertoraEndpointMock {
    uint32 public immutable eid;
    uint64 public nonce;
    uint256 public nativeFee;

    mapping(address => address) public delegates;
    mapping(address => mapping(address => mapping(bytes32 => mapping(uint16 => bytes32)))) public composeQueue;

    constructor(uint32 _eid) {
        eid = _eid;
    }

    function setDelegate(address _delegate) external {
        delegates[msg.sender] = _delegate;
    }

    function quote(MessagingParams calldata, address) external view returns (MessagingFee memory) {
        return MessagingFee({ nativeFee: nativeFee, lzTokenFee: 0 });
    }

    function send(
        MessagingParams calldata _params,
        address _refundAddress
    ) external payable returns (MessagingReceipt memory) {
        require(msg.value >= nativeFee, "INSUFFICIENT_FEE");
        nonce += 1;
        uint256 refund = msg.value - nativeFee;
        if (refund > 0 && _refundAddress != address(0)) {
            (bool ok,) = payable(_refundAddress).call{ value: refund }("");
            require(ok, "REFUND_FAILED");
        }
        bytes32 guid = keccak256(abi.encodePacked(nonce, eid, msg.sender, _params.dstEid, _params.receiver));
        return MessagingReceipt({
            guid: guid,
            nonce: nonce,
            fee: MessagingFee({ nativeFee: nativeFee, lzTokenFee: 0 })
        });
    }

    function sendCompose(address _to, bytes32 _guid, uint16 _index, bytes calldata _message) external {
        composeQueue[msg.sender][_to][_guid][_index] = keccak256(_message);
    }

    function lzToken() external pure returns (address) {
        return address(0);
    }
}
