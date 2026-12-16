// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

interface IPostDispatchHook {
    enum Types {
        UNUSED,
        ROUTING,
        AGGREGATION,
        MERKLE_TREE,
        INTERCHAIN_GAS_PAYMASTER,
        FALLBACK_ROUTING,
        ID_AUTH_ISM,
        PAUSABLE,
        PROTOCOL_FEE,
        LAYER_ZERO_V1,
        RATE_LIMITED_HOOK,
        ARB_L2_TO_L1,
        OP_L2_TO_L1,
        MAILBOX_DEFAULT_HOOK,
        AMOUNT_ROUTING
    }

    function hookType() external view returns (uint8);

    function supportsMetadata(bytes calldata metadata) external view returns (bool);

    function postDispatch(bytes calldata metadata, bytes calldata message) external payable;

    function quoteDispatch(bytes calldata metadata, bytes calldata message) external view returns (uint256);
}
