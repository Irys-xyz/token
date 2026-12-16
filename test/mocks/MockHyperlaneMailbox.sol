// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import { IMailbox } from "../../contracts/hyperlane/interfaces/IMailbox.sol";
import { IMessageRecipient } from "../../contracts/hyperlane/interfaces/IMessageRecipient.sol";
import { IPostDispatchHook } from "../../contracts/hyperlane/interfaces/IPostDispatchHook.sol";
import { IInterchainSecurityModule } from "../../contracts/hyperlane/interfaces/IInterchainSecurityModule.sol";
import { StandardHookMetadata } from "../../contracts/hyperlane/libs/StandardHookMetadata.sol";

contract MockHyperlaneIsm is IInterchainSecurityModule {
    bool public shouldVerify = true;

    function moduleType() external pure override returns (uint8) {
        return uint8(Types.MERKLE_ROOT_MULTISIG);
    }

    function setShouldVerify(bool _shouldVerify) external {
        shouldVerify = _shouldVerify;
    }

    function verify(bytes calldata, bytes calldata) external view override returns (bool) {
        return shouldVerify;
    }
}

contract MockHyperlaneHook is IPostDispatchHook {
    uint256 public gasPrice = 1 gwei;
    uint256 public baseFee = 0.001 ether;

    function hookType() external pure override returns (uint8) {
        return uint8(Types.INTERCHAIN_GAS_PAYMASTER);
    }

    function supportsMetadata(bytes calldata metadata) external pure override returns (bool) {
        return metadata.length == 0 || StandardHookMetadata.variant(metadata) == StandardHookMetadata.VARIANT;
    }

    function setFees(uint256 _baseFee, uint256 _gasPrice) external {
        baseFee = _baseFee;
        gasPrice = _gasPrice;
    }

    function quoteDispatch(bytes calldata metadata, bytes calldata) public view override returns (uint256) {
        if (metadata.length > 0) {
            require(StandardHookMetadata.variant(metadata) == StandardHookMetadata.VARIANT, "BAD_VARIANT");
        }
        uint256 gasLimit = StandardHookMetadata.gasLimit(metadata, 50_000);
        return baseFee + gasLimit * gasPrice;
    }

    function postDispatch(bytes calldata metadata, bytes calldata message) external payable override {
        uint256 required = quoteDispatch(metadata, message);
        require(msg.value >= required, "INSUFFICIENT_HOOK_FEE");
        uint256 refund = msg.value - required;
        if (refund > 0) {
            address refundAddr = StandardHookMetadata.refundAddress(metadata, tx.origin);
            (bool ok,) = payable(refundAddr).call{ value: refund }("");
            require(ok, "REFUND_FAILED");
        }
    }
}

/// @notice Realistic local Hyperlane Mailbox mock supporting multi-domain delivery and IGP hook refunds.
contract MockHyperlaneMailbox is IMailbox {
    struct PendingMessage {
        bytes32 id;
        uint32 origin;
        bytes32 sender;
        uint32 destination;
        bytes32 recipient;
        bytes body;
    }

    uint32 public immutable override localDomain;
    uint32 public override nonce;
    bytes32 public override latestDispatchedId;

    IInterchainSecurityModule public override defaultIsm;
    IPostDispatchHook public override defaultHook;
    IPostDispatchHook public override requiredHook;

    mapping(bytes32 => bool) public override delivered;
    mapping(bytes32 => uint48) public override processedAt;
    mapping(uint32 => MockHyperlaneMailbox) public remoteMailboxes;

    PendingMessage[] public outbox;
    uint256 public nextDeliveryIndex;

    constructor(uint32 _localDomain, address _defaultIsm, address _defaultHook) {
        localDomain = _localDomain;
        defaultIsm = IInterchainSecurityModule(_defaultIsm);
        defaultHook = IPostDispatchHook(_defaultHook);
        requiredHook = IPostDispatchHook(_defaultHook);
    }

    function addRemoteMailbox(uint32 _domain, MockHyperlaneMailbox _mailbox) external {
        remoteMailboxes[_domain] = _mailbox;
    }

    function recipientIsm(address) external view override returns (IInterchainSecurityModule) {
        return defaultIsm;
    }

    function quoteDispatch(
        uint32 _destinationDomain,
        bytes32 _recipientAddress,
        bytes calldata _messageBody
    ) external view override returns (uint256) {
        return _quoteDispatch(_destinationDomain, _recipientAddress, _messageBody, "", defaultHook);
    }

    function quoteDispatch(
        uint32 _destinationDomain,
        bytes32 _recipientAddress,
        bytes calldata _messageBody,
        bytes calldata _defaultHookMetadata
    ) external view override returns (uint256) {
        return _quoteDispatch(_destinationDomain, _recipientAddress, _messageBody, _defaultHookMetadata, defaultHook);
    }

    function quoteDispatch(
        uint32 _destinationDomain,
        bytes32 _recipientAddress,
        bytes calldata _messageBody,
        bytes calldata _customHookMetadata,
        IPostDispatchHook _customHook
    ) external view override returns (uint256) {
        return _quoteDispatch(_destinationDomain, _recipientAddress, _messageBody, _customHookMetadata, _customHook);
    }

    function _quoteDispatch(
        uint32,
        bytes32,
        bytes memory _messageBody,
        bytes memory _customHookMetadata,
        IPostDispatchHook _customHook
    ) internal view returns (uint256) {
        IPostDispatchHook hookToUse = address(_customHook) == address(0) ? defaultHook : _customHook;
        return hookToUse.quoteDispatch(_customHookMetadata, _messageBody);
    }

    function dispatch(
        uint32 _destinationDomain,
        bytes32 _recipientAddress,
        bytes calldata _messageBody
    ) external payable override returns (bytes32) {
        return _dispatch(_destinationDomain, _recipientAddress, _messageBody, "", defaultHook);
    }

    function dispatch(
        uint32 _destinationDomain,
        bytes32 _recipientAddress,
        bytes calldata _body,
        bytes calldata _defaultHookMetadata
    ) external payable override returns (bytes32) {
        return _dispatch(_destinationDomain, _recipientAddress, _body, _defaultHookMetadata, defaultHook);
    }

    function dispatch(
        uint32 _destinationDomain,
        bytes32 _recipientAddress,
        bytes calldata _body,
        bytes calldata _customHookMetadata,
        IPostDispatchHook _customHook
    ) external payable override returns (bytes32) {
        return _dispatch(_destinationDomain, _recipientAddress, _body, _customHookMetadata, _customHook);
    }

    function _dispatch(
        uint32 _destinationDomain,
        bytes32 _recipientAddress,
        bytes memory _body,
        bytes memory _customHookMetadata,
        IPostDispatchHook _customHook
    ) internal returns (bytes32 messageId) {
        uint32 currentNonce = nonce++;
        bytes32 senderB32 = bytes32(uint256(uint160(msg.sender)));
        messageId = keccak256(
            abi.encodePacked(currentNonce, localDomain, senderB32, _destinationDomain, _recipientAddress, _body)
        );
        latestDispatchedId = messageId;

        IPostDispatchHook hookToUse = address(_customHook) == address(0) ? defaultHook : _customHook;
        hookToUse.postDispatch{ value: msg.value }(_customHookMetadata, _body);

        outbox.push(PendingMessage({
            id: messageId,
            origin: localDomain,
            sender: senderB32,
            destination: _destinationDomain,
            recipient: _recipientAddress,
            body: _body
        }));

        emit Dispatch(msg.sender, _destinationDomain, _recipientAddress, _body);
        emit DispatchId(messageId);
    }

    function process(bytes calldata, bytes calldata) external payable override {
        revert("USE_DELIVER_NEXT");
    }

    /// @notice Delivers the next queued outbound message to the registered destination mailbox.
    function deliverNext() external {
        require(nextDeliveryIndex < outbox.length, "NO_PENDING_MESSAGES");
        PendingMessage memory m = outbox[nextDeliveryIndex++];
        MockHyperlaneMailbox dstMailbox = remoteMailboxes[m.destination];
        require(address(dstMailbox) != address(0), "UNKNOWN_DESTINATION");
        dstMailbox.deliverInbound(m.id, m.origin, m.sender, address(uint160(uint256(m.recipient))), m.body);
    }

    function deliverInbound(
        bytes32 _id,
        uint32 _origin,
        bytes32 _sender,
        address _recipient,
        bytes calldata _body
    ) external {
        require(!delivered[_id], "ALREADY_DELIVERED");
        delivered[_id] = true;
        processedAt[_id] = uint48(block.number);

        IMessageRecipient(_recipient).handle(_origin, _sender, _body);

        emit Process(_origin, _sender, _recipient);
        emit ProcessId(_id);
    }

    function pendingCount() external view returns (uint256) {
        return outbox.length - nextDeliveryIndex;
    }
}
