// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";
import { IMailbox } from "../hyperlane/interfaces/IMailbox.sol";
import { IMessageRecipient } from "../hyperlane/interfaces/IMessageRecipient.sol";
import { IPostDispatchHook } from "../hyperlane/interfaces/IPostDispatchHook.sol";
import { IInterchainSecurityModule } from "../hyperlane/interfaces/IInterchainSecurityModule.sol";
import { StandardHookMetadata } from "../hyperlane/libs/StandardHookMetadata.sol";

/// @notice Minimal testnet ISM used only on testnets lacking canonical Hyperlane Core (e.g. Irys Testnet 1270).
contract TestnetHyperlaneIsm is IInterchainSecurityModule {
    function moduleType() external pure override returns (uint8) {
        return uint8(Types.NULL);
    }

    function verify(bytes calldata, bytes calldata) external pure override returns (bool) {
        return true;
    }
}

/// @notice Minimal testnet Mailbox for rehearsing V1->V2 upgrades on chains without canonical Hyperlane Core yet.
/// @dev NOT FOR PRODUCTION. Owner can call `deliverInbound` to simulate relayer delivery on testnet.
contract TestnetHyperlaneMailbox is IMailbox, Ownable {
    uint32 public immutable override localDomain;
    uint32 public override nonce;
    bytes32 public override latestDispatchedId;
    uint256 public fixedFee;

    IInterchainSecurityModule public override defaultIsm;
    IPostDispatchHook public override defaultHook;
    IPostDispatchHook public override requiredHook;

    mapping(bytes32 => bool) public override delivered;
    mapping(bytes32 => uint48) public override processedAt;

    constructor(uint32 _localDomain, address _defaultIsm, uint256 _fixedFee) Ownable(msg.sender) {
        localDomain = _localDomain;
        defaultIsm = IInterchainSecurityModule(_defaultIsm);
        fixedFee = _fixedFee;
    }

    function setFixedFee(uint256 _fixedFee) external onlyOwner {
        fixedFee = _fixedFee;
    }

    function recipientIsm(address) external view override returns (IInterchainSecurityModule) {
        return defaultIsm;
    }

    function quoteDispatch(uint32, bytes32, bytes calldata) external view override returns (uint256) {
        return fixedFee;
    }

    function quoteDispatch(uint32, bytes32, bytes calldata, bytes calldata) external view override returns (uint256) {
        return fixedFee;
    }

    function quoteDispatch(
        uint32,
        bytes32,
        bytes calldata,
        bytes calldata,
        IPostDispatchHook
    ) external view override returns (uint256) {
        return fixedFee;
    }

    function dispatch(
        uint32 _destinationDomain,
        bytes32 _recipientAddress,
        bytes calldata _messageBody
    ) external payable override returns (bytes32) {
        return _dispatch(_destinationDomain, _recipientAddress, _messageBody, address(0));
    }

    function dispatch(
        uint32 _destinationDomain,
        bytes32 _recipientAddress,
        bytes calldata _body,
        bytes calldata _defaultHookMetadata
    ) external payable override returns (bytes32) {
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
    ) external payable override returns (bytes32) {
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
    ) internal returns (bytes32 messageId) {
        require(msg.value >= fixedFee, "INSUFFICIENT_FEE");
        uint32 curNonce = nonce++;
        messageId = keccak256(
            abi.encodePacked(curNonce, localDomain, msg.sender, _destinationDomain, _recipientAddress, _body)
        );
        latestDispatchedId = messageId;

        uint256 refund = msg.value - fixedFee;
        if (refund > 0 && _refundAddr != address(0)) {
            (bool ok,) = payable(_refundAddr).call{ value: refund }("");
            require(ok, "REFUND_FAILED");
        }

        emit Dispatch(msg.sender, _destinationDomain, _recipientAddress, _body);
        emit DispatchId(messageId);
    }

    function process(bytes calldata, bytes calldata) external payable override {
        revert("USE_DELIVER_INBOUND");
    }

    /// @notice Testnet relayer helper allowing owner to deliver an inbound message to a local V2 router.
    function deliverInbound(
        bytes32 _id,
        uint32 _origin,
        bytes32 _sender,
        address _recipient,
        bytes calldata _body
    ) external onlyOwner {
        require(!delivered[_id], "ALREADY_DELIVERED");
        delivered[_id] = true;
        processedAt[_id] = uint48(block.number);

        IMessageRecipient(_recipient).handle(_origin, _sender, _body);

        emit Process(_origin, _sender, _recipient);
        emit ProcessId(_id);
    }
}
