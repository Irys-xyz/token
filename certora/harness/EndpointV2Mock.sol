// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {
    MessagingParams,
    MessagingFee,
    MessagingReceipt
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";

/// @notice Minimal deterministic mock of LayerZero EndpointV2 for Certora verification.
contract EndpointV2Mock {
    mapping(address oapp => address delegate) public delegates;
    mapping(address oapp => mapping(uint32 dstEid => uint64 nonce)) public nonces;

    address public lzToken;
    uint256 public quotedNativeFee;
    uint256 public quotedLzTokenFee;

    uint256 public sendCount;
    uint32 public lastDstEid;
    bytes32 public lastReceiver;
    uint256 public lastNativePaid;

    uint256 public composeCount;
    address public lastComposeTo;
    bytes32 public lastComposeGuid;

    function setDelegate(address _delegate) external {
        delegates[msg.sender] = _delegate;
    }

    function quote(
        MessagingParams calldata,
        address
    ) external view returns (MessagingFee memory) {
        return MessagingFee(quotedNativeFee, quotedLzTokenFee);
    }

    function send(
        MessagingParams calldata _params,
        address
    ) external payable returns (MessagingReceipt memory) {
        uint64 nextNonce = ++nonces[msg.sender][_params.dstEid];
        sendCount += 1;
        lastDstEid = _params.dstEid;
        lastReceiver = _params.receiver;
        lastNativePaid = msg.value;

        bytes32 guid = keccak256(
            abi.encodePacked(nextNonce, _params.dstEid, msg.sender, _params.receiver)
        );
        return MessagingReceipt({
            guid: guid,
            nonce: nextNonce,
            fee: MessagingFee(msg.value, 0)
        });
    }

    function sendCompose(
        address _to,
        bytes32 _guid,
        uint16,
        bytes calldata
    ) external {
        composeCount += 1;
        lastComposeTo = _to;
        lastComposeGuid = _guid;
    }
}
