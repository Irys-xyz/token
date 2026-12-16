// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

struct Quote {
    address token;
    uint256 amount;
}

interface ITokenFee {
    function quoteTransferRemote(
        uint32 _destination,
        bytes32 _recipient,
        uint256 _amount
    ) external view returns (Quote[] memory quotes);
}

interface ITokenBridge is ITokenFee {
    function transferRemote(
        uint32 _destination,
        bytes32 _recipient,
        uint256 _amount
    ) external payable returns (bytes32 messageId);
}
