// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import { Initializable } from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import { OwnableUpgradeable } from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import { EnumerableSet } from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";

import { IMailbox } from "./interfaces/IMailbox.sol";
import { IMessageRecipient } from "./interfaces/IMessageRecipient.sol";
import { IPostDispatchHook } from "./interfaces/IPostDispatchHook.sol";
import {
    IInterchainSecurityModule,
    ISpecifiesInterchainSecurityModule
} from "./interfaces/IInterchainSecurityModule.sol";
import { Quote, ITokenFee, ITokenBridge } from "./interfaces/ITokenBridge.sol";
import { StandardHookMetadata } from "./libs/StandardHookMetadata.sol";
import { TokenMessage } from "./libs/TokenMessage.sol";

/// @title HyperlaneTokenRouterUpgradeable
/// @notice OpenZeppelin v5 ERC-7201 Hyperlane TokenRouter base compatible with existing UUPS proxies.
/// @dev Allocates zero linear storage slots so child proxies preserve their pre-upgrade storage layout.
abstract contract HyperlaneTokenRouterUpgradeable is
    Initializable,
    OwnableUpgradeable,
    IMessageRecipient,
    ISpecifiesInterchainSecurityModule,
    ITokenBridge
{
    using EnumerableSet for EnumerableSet.UintSet;
    using TokenMessage for bytes;

    // ============ Structs ============

    struct GasRouterConfig {
        uint32 domain;
        uint256 gas;
    }

    /// @custom:storage-location erc7201:irys.storage.HyperlaneRouter
    struct HyperlaneRouterStorage {
        IPostDispatchHook hook;
        IInterchainSecurityModule interchainSecurityModule;
        mapping(uint32 domain => bytes32 router) routers;
        EnumerableSet.UintSet enrolledDomains;
        mapping(uint32 domain => uint256 gasLimit) destinationGas;
    }

    // keccak256(abi.encode(uint256(keccak256("irys.storage.HyperlaneRouter")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant HYPERLANE_ROUTER_STORAGE_LOCATION =
        0xef1bd5351f6407f95d6511d09de1ce7952b5736368ed2ed3699452f215376300;

    // ============ Immutables ============

    IMailbox public immutable mailbox;
    uint32 public immutable localDomain;

    // ============ Errors ============

    error HyperlaneRouter__InvalidMailbox();
    error HyperlaneRouter__InvalidContract(address target);
    error HyperlaneRouter__InvalidIsm();
    error HyperlaneRouter__HookOverrideNotAllowed(address provided, address configured);
    error HyperlaneRouter__NotMailbox(address caller);
    error HyperlaneRouter__NoRouterEnrolled(uint32 domain);
    error HyperlaneRouter__InvalidRemoteRouter(uint32 origin, bytes32 sender);
    error HyperlaneRouter__ZeroRouter();
    error HyperlaneRouter__SelfDomain(uint32 domain);
    error HyperlaneRouter__ArrayLengthMismatch();
    error HyperlaneRouter__ZeroRecipient();
    error HyperlaneRouter__ZeroAmount();

    // ============ Events ============

    event HookSet(address _hook);
    event IsmSet(address _ism);
    event GasSet(uint32 domain, uint256 gas);
    event RemoteRouterEnrolled(uint32 indexed domain, bytes32 router);
    event RemoteRouterUnenrolled(uint32 indexed domain);
    event SentTransferRemote(uint32 indexed destination, bytes32 indexed recipient, uint256 amountOrId);
    event ReceivedTransferRemote(uint32 indexed origin, bytes32 indexed recipient, uint256 amountOrId);

    // ============ Modifiers ============

    modifier onlyMailbox() {
        if (msg.sender != address(mailbox)) revert HyperlaneRouter__NotMailbox(msg.sender);
        _;
    }

    // ============ Constructor ============

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(address _mailbox) {
        if (_mailbox == address(0) || _mailbox.code.length == 0) {
            revert HyperlaneRouter__InvalidMailbox();
        }
        mailbox = IMailbox(_mailbox);
        localDomain = IMailbox(_mailbox).localDomain();
    }

    // ============ Storage Accessor ============

    function _getHyperlaneRouterStorage() internal pure returns (HyperlaneRouterStorage storage $) {
        assembly {
            $.slot := HYPERLANE_ROUTER_STORAGE_LOCATION
        }
    }

    // ============ Initializer ============

    /// @dev Configures hook, ISM (must be non-zero contract), remote routers, and gas limits.
    function __HyperlaneTokenRouter_init(
        address _hook,
        address _ism,
        uint32[] calldata _domains,
        bytes32[] calldata _routers,
        uint256[] calldata _gasLimits
    ) internal onlyInitializing {
        if (_domains.length != _routers.length || _domains.length != _gasLimits.length) {
            revert HyperlaneRouter__ArrayLengthMismatch();
        }

        _setHook(_hook);
        _setInterchainSecurityModule(_ism);

        uint256 len = _domains.length;
        for (uint256 i = 0; i < len; ++i) {
            _enrollRemoteRouter(_domains[i], _routers[i]);
            _setDestinationGas(_domains[i], _gasLimits[i]);
        }
    }

    // ============ Views ============

    function token() public view virtual returns (address);

    function hook() public view returns (IPostDispatchHook) {
        return _getHyperlaneRouterStorage().hook;
    }

    function interchainSecurityModule() external view virtual override returns (IInterchainSecurityModule) {
        return _getHyperlaneRouterStorage().interchainSecurityModule;
    }

    function routers(uint32 _domain) public view virtual returns (bytes32) {
        return _getHyperlaneRouterStorage().routers[_domain];
    }

    function domains() external view returns (uint32[] memory result) {
        EnumerableSet.UintSet storage enrolled = _getHyperlaneRouterStorage().enrolledDomains;
        uint256 len = enrolled.length();
        result = new uint32[](len);
        for (uint256 i = 0; i < len; ++i) {
            result[i] = uint32(enrolled.at(i));
        }
    }

    function destinationGas(uint32 _domain) public view returns (uint256) {
        return _getHyperlaneRouterStorage().destinationGas[_domain];
    }

    /// @notice Quotes the interchain gas payment for dispatching to `_destinationDomain`.
    function quoteGasPayment(uint32 _destinationDomain) public view virtual returns (uint256) {
        bytes32 remoteRouter = _mustHaveRemoteRouter(_destinationDomain);
        return _quoteDispatchTo(
            _destinationDomain,
            remoteRouter,
            "",
            _defaultHookMetadata(_destinationDomain),
            address(hook())
        );
    }

    /// @inheritdoc ITokenFee
    function quoteTransferRemote(
        uint32 _destination,
        bytes32 _recipient,
        uint256 _amount
    ) external view virtual override returns (Quote[] memory quotes) {
        bytes32 remoteRouter = _mustHaveRemoteRouter(_destination);
        bytes memory message = TokenMessage.format(_recipient, _amount);
        uint256 gasFee = _quoteDispatchTo(
            _destination,
            remoteRouter,
            message,
            _defaultHookMetadata(_destination),
            address(hook())
        );

        address managedToken = token();
        if (managedToken == address(0)) {
            quotes = new Quote[](1);
            quotes[0] = Quote({ token: address(0), amount: gasFee + _amount });
        } else {
            quotes = new Quote[](2);
            quotes[0] = Quote({ token: address(0), amount: gasFee });
            quotes[1] = Quote({ token: managedToken, amount: _amount });
        }
    }

    // ============ Admin Configuration ============

    function setHook(address _hook) public virtual onlyOwner {
        _setHook(_hook);
    }

    function setInterchainSecurityModule(address _module) public virtual onlyOwner {
        _setInterchainSecurityModule(_module);
    }

    function enrollRemoteRouter(uint32 _domain, bytes32 _router) external virtual onlyOwner {
        _enrollRemoteRouter(_domain, _router);
    }

    function enrollRemoteRouters(
        uint32[] calldata _domains,
        bytes32[] calldata _addresses
    ) external virtual onlyOwner {
        if (_domains.length != _addresses.length) revert HyperlaneRouter__ArrayLengthMismatch();
        uint256 len = _domains.length;
        for (uint256 i = 0; i < len; ++i) {
            _enrollRemoteRouter(_domains[i], _addresses[i]);
        }
    }

    function unenrollRemoteRouter(uint32 _domain) external virtual onlyOwner {
        _unenrollRemoteRouter(_domain);
    }

    function unenrollRemoteRouters(uint32[] calldata _domains) external virtual onlyOwner {
        uint256 len = _domains.length;
        for (uint256 i = 0; i < len; ++i) {
            _unenrollRemoteRouter(_domains[i]);
        }
    }

    function setDestinationGas(GasRouterConfig[] calldata _gasConfigs) external virtual onlyOwner {
        uint256 len = _gasConfigs.length;
        for (uint256 i = 0; i < len; ++i) {
            _setDestinationGas(_gasConfigs[i].domain, _gasConfigs[i].gas);
        }
    }

    function setDestinationGas(uint32 _domain, uint256 _gas) external virtual onlyOwner {
        _setDestinationGas(_domain, _gas);
    }

    // ============ Bridging Entrypoints ============

    /// @inheritdoc ITokenBridge
    function transferRemote(
        uint32 _destination,
        bytes32 _recipient,
        uint256 _amountOrId
    ) external payable virtual override returns (bytes32 messageId) {
        return _transferRemote(
            _destination,
            _recipient,
            _amountOrId,
            msg.value,
            _defaultHookMetadata(_destination),
            address(hook())
        );
    }

    /// @notice Overload allowing callers to specify custom hook metadata (e.g., refundAddress) and, when no
    ///         router hook is configured, a custom hook.
    function transferRemote(
        uint32 _destination,
        bytes32 _recipient,
        uint256 _amountOrId,
        bytes calldata _hookMetadata,
        address _hook
    ) external payable virtual returns (bytes32 messageId) {
        address configuredHook = address(hook());
        address effectiveHook = _hook == address(0) ? configuredHook : _hook;
        if (configuredHook != address(0) && effectiveHook != configuredHook) {
            revert HyperlaneRouter__HookOverrideNotAllowed(_hook, configuredHook);
        }
        if (effectiveHook != address(0) && effectiveHook.code.length == 0) {
            revert HyperlaneRouter__InvalidContract(effectiveHook);
        }
        return _transferRemote(_destination, _recipient, _amountOrId, msg.value, _hookMetadata, effectiveHook);
    }

    /// @inheritdoc IMessageRecipient
    function handle(
        uint32 _origin,
        bytes32 _sender,
        bytes calldata _message
    ) public payable virtual override onlyMailbox {
        if (address(_getHyperlaneRouterStorage().interchainSecurityModule) == address(0)) {
            revert HyperlaneRouter__InvalidIsm();
        }
        bytes32 enrolledRouter = _mustHaveRemoteRouter(_origin);
        if (enrolledRouter != _sender) revert HyperlaneRouter__InvalidRemoteRouter(_origin, _sender);

        bytes32 recipientB32 = _message.recipient();
        uint256 amount = _message.amount();
        address recipientAddr = address(uint160(uint256(recipientB32)));

        if (recipientAddr == address(0)) revert HyperlaneRouter__ZeroRecipient();
        if (amount == 0) revert HyperlaneRouter__ZeroAmount();

        emit ReceivedTransferRemote(_origin, recipientB32, amount);
        _transferTo(recipientAddr, amount, _origin);
    }

    // ============ Internal Logic ============

    function _transferRemote(
        uint32 _destination,
        bytes32 _recipient,
        uint256 _amountOrId,
        uint256 _value,
        bytes memory _hookMetadata,
        address _hook
    ) internal virtual returns (bytes32 messageId) {
        if (_recipient == bytes32(0) || address(uint160(uint256(_recipient))) == address(0)) {
            revert HyperlaneRouter__ZeroRecipient();
        }
        if (_amountOrId == 0) revert HyperlaneRouter__ZeroAmount();

        bytes32 remoteRouter = _mustHaveRemoteRouter(_destination);

        _transferFromSender(_amountOrId);

        bytes memory body = TokenMessage.format(_recipient, _amountOrId);
        emit SentTransferRemote(_destination, _recipient, _amountOrId);
        messageId = _dispatchTo(_destination, remoteRouter, body, _value, _hookMetadata, _hook);
    }

    function _transferFromSender(uint256 _amount) internal virtual;

    function _transferTo(address _recipient, uint256 _amount, uint32 _origin) internal virtual;

    function _setHook(address _hook) internal {
        if (_hook != address(0) && _hook.code.length == 0) {
            revert HyperlaneRouter__InvalidContract(_hook);
        }
        _getHyperlaneRouterStorage().hook = IPostDispatchHook(_hook);
        emit HookSet(_hook);
    }

    /// @dev Zero is rejected so the route never falls back to the Mailbox's default ISM.
    function _setInterchainSecurityModule(address _module) internal {
        if (_module == address(0) || _module.code.length == 0) {
            revert HyperlaneRouter__InvalidIsm();
        }
        _getHyperlaneRouterStorage().interchainSecurityModule = IInterchainSecurityModule(_module);
        emit IsmSet(_module);
    }

    function _enrollRemoteRouter(uint32 _domain, bytes32 _router) internal {
        if (_domain == localDomain) revert HyperlaneRouter__SelfDomain(_domain);
        if (_router == bytes32(0)) revert HyperlaneRouter__ZeroRouter();

        HyperlaneRouterStorage storage $ = _getHyperlaneRouterStorage();
        if (address($.interchainSecurityModule) == address(0)) {
            revert HyperlaneRouter__InvalidIsm();
        }
        $.routers[_domain] = _router;
        $.enrolledDomains.add(_domain);
        emit RemoteRouterEnrolled(_domain, _router);
    }

    function _unenrollRemoteRouter(uint32 _domain) internal {
        HyperlaneRouterStorage storage $ = _getHyperlaneRouterStorage();
        if (!$.enrolledDomains.remove(_domain)) {
            revert HyperlaneRouter__NoRouterEnrolled(_domain);
        }
        delete $.routers[_domain];
        delete $.destinationGas[_domain];
        emit RemoteRouterUnenrolled(_domain);
    }

    function _setDestinationGas(uint32 _domain, uint256 _gas) internal {
        _mustHaveRemoteRouter(_domain);
        _getHyperlaneRouterStorage().destinationGas[_domain] = _gas;
        emit GasSet(_domain, _gas);
    }

    function _mustHaveRemoteRouter(uint32 _domain) internal view returns (bytes32 remoteRouter) {
        remoteRouter = _getHyperlaneRouterStorage().routers[_domain];
        if (remoteRouter == bytes32(0)) revert HyperlaneRouter__NoRouterEnrolled(_domain);
    }

    function _defaultHookMetadata(uint32 _destination) internal view returns (bytes memory) {
        return StandardHookMetadata.overrideGasLimit(_getHyperlaneRouterStorage().destinationGas[_destination]);
    }

    function _dispatchTo(
        uint32 _destination,
        bytes32 _recipientRouter,
        bytes memory _body,
        uint256 _value,
        bytes memory _hookMetadata,
        address _hook
    ) internal returns (bytes32) {
        if (_hook == address(0)) {
            return mailbox.dispatch{ value: _value }(_destination, _recipientRouter, _body, _hookMetadata);
        }
        return mailbox.dispatch{ value: _value }(
            _destination,
            _recipientRouter,
            _body,
            _hookMetadata,
            IPostDispatchHook(_hook)
        );
    }

    function _quoteDispatchTo(
        uint32 _destination,
        bytes32 _recipientRouter,
        bytes memory _body,
        bytes memory _hookMetadata,
        address _hook
    ) internal view returns (uint256) {
        if (_hook == address(0)) {
            return mailbox.quoteDispatch(_destination, _recipientRouter, _body, _hookMetadata);
        }
        return mailbox.quoteDispatch(
            _destination,
            _recipientRouter,
            _body,
            _hookMetadata,
            IPostDispatchHook(_hook)
        );
    }
}
