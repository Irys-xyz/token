// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import { IPostDispatchHook } from "../../contracts/hyperlane/interfaces/IPostDispatchHook.sol";
import { StandardHookMetadata } from "../../contracts/hyperlane/libs/StandardHookMetadata.sol";

/// @notice Minimal deterministic Hyperlane Mailbox mock for Certora formal verification of V2 routers.
contract HyperlaneMailboxMock {
    uint32 public immutable localDomain;
    uint32 public nonce;
    uint256 public quotedFee;
    uint256 public dispatchCount;

    constructor(uint32 _localDomain) {
        localDomain = _localDomain;
    }

    function quoteDispatch(
        uint32,
        bytes32,
        bytes calldata
    ) external view returns (uint256) {
        return quotedFee;
    }

    function quoteDispatch(
        uint32,
        bytes32,
        bytes calldata,
        bytes calldata
    ) external view returns (uint256) {
        return quotedFee;
    }

    function quoteDispatch(
        uint32,
        bytes32,
        bytes calldata,
        bytes calldata,
        IPostDispatchHook
    ) external view returns (uint256) {
        return quotedFee;
    }

    function dispatch(
        uint32 _destinationDomain,
        bytes32 _recipientAddress,
        bytes calldata _body
    ) external payable returns (bytes32) {
        return _dispatch(_destinationDomain, _recipientAddress, _body, address(0));
    }

    function dispatch(
        uint32 _destinationDomain,
        bytes32 _recipientAddress,
        bytes calldata _body,
        bytes calldata _defaultHookMetadata
    ) external payable returns (bytes32) {
        return _dispatch(
            _destinationDomain,
            _recipientAddress,
            _body,
            StandardHookMetadata.refundAddress(_defaultHookMetadata, address(0))
        );
    }

    function dispatch(
        uint32 _destinationDomain,
        bytes32 _recipientAddress,
        bytes calldata _body,
        bytes calldata _customHookMetadata,
        IPostDispatchHook
    ) external payable returns (bytes32) {
        return _dispatch(
            _destinationDomain,
            _recipientAddress,
            _body,
            StandardHookMetadata.refundAddress(_customHookMetadata, address(0))
        );
    }

    function _dispatch(
        uint32 _destinationDomain,
        bytes32 _recipientAddress,
        bytes calldata _body,
        address _refundAddr
    ) internal returns (bytes32) {
        require(msg.value >= quotedFee, "INSUFFICIENT_FEE");
        uint32 curNonce = nonce++;
        dispatchCount += 1;

        uint256 refund = msg.value - quotedFee;
        if (refund > 0 && _refundAddr != address(0)) {
            (bool ok,) = payable(_refundAddr).call{ value: refund }("");
            require(ok, "REFUND_FAILED");
        }
        return keccak256(abi.encodePacked(curNonce, localDomain, msg.sender, _destinationDomain, _recipientAddress, _body));
    }
}
