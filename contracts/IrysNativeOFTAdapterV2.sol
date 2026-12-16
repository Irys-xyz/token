// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import { Initializable } from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import { PausableUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import { ReentrancyGuardUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/ReentrancyGuardUpgradeable.sol";
import { OwnableUpgradeable } from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";

import { HyperlaneTokenRouterUpgradeable } from "./hyperlane/HyperlaneTokenRouterUpgradeable.sol";
import { TokenMessage } from "./hyperlane/libs/TokenMessage.sol";

/// @title IrysNativeOFTAdapterV2
/// @notice In-place UUPS V2 implementation for the Irys L1 native lockbox migrating from LayerZero V2 to Hyperlane.
/// @dev Preserves V1's exact linear storage layout (slots 0–52) and OZ v5 ERC-7201 namespaces
///      (`Initializable`, `Ownable`, `Pausable`, `ReentrancyGuard`). All Hyperlane state lives in
///      `irys.storage.HyperlaneRouter` so existing escrow (~2.144B IRYS) stays in place with zero custody movement.
/// @custom:oz-upgrades-unsafe-allow constructor
/// @custom:oz-upgrades-unsafe-allow state-variable-immutable
contract IrysNativeOFTAdapterV2 is
    Initializable,
    PausableUpgradeable,
    ReentrancyGuardUpgradeable,
    UUPSUpgradeable,
    OwnableUpgradeable,
    HyperlaneTokenRouterUpgradeable
{
    // ============ Constants ============

    uint8 public constant NATIVE_DECIMALS = 18;

    // ============ State Variables (Slots 0–52 MUST remain identical to V1 IrysNativeOFTAdapter) ============

    address private _pendingOwner;
    uint256 public totalEscrowed;
    mapping(address => uint256) public claimable;
    uint256 public totalClaimable;
    uint256 public emergencyUnlockTime;
    bool public shutdown;
    bool private _pausedBeforeEmergency;
    uint256[47] private __gap;

    // ============ Errors ============

    error IrysNativeOFTAdapter__ZeroAddress();
    error IrysNativeOFTAdapter__RenounceOwnershipDisabled();
    error IrysNativeOFTAdapter__NotPendingOwner();
    error IrysNativeOFTAdapter__InvalidImplementation();
    error IrysNativeOFTAdapter__InsufficientMessageValue(uint256 provided, uint256 required);
    error IrysNativeOFTAdapter__NothingToClaim();
    error IrysNativeOFTAdapter__ClaimTransferFailed();
    error IrysNativeOFTAdapter__ZeroSeedAmount();
    error IrysNativeOFTAdapter__InsufficientEscrow(uint256 escrowed, uint256 requested);
    error IrysNativeOFTAdapter__InsufficientSurplus(uint256 available, uint256 requested);
    error IrysNativeOFTAdapter__SweepFailed();
    error IrysNativeOFTAdapter__EmergencyNotReady(uint256 currentTime, uint256 unlockTime);
    error IrysNativeOFTAdapter__EmergencyNotActive();
    error IrysNativeOFTAdapter__EmergencyWithdrawFailed();
    error IrysNativeOFTAdapter__Shutdown();
    error IrysNativeOFTAdapter__EmergencyActive();
    error IrysNativeOFTAdapter__EscrowInvariantBroken(uint256 balance, uint256 obligations);

    // ============ Events ============

    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferCanceled();
    event CreditSucceeded(address indexed recipient, uint256 amount, uint32 originDomain);
    event CreditQueued(address indexed recipient, uint256 amount, uint32 originDomain);
    event Claimed(address indexed recipient, uint256 amount);
    event ClaimedTo(address indexed claimant, address indexed to, uint256 amount);
    event EscrowSeeded(address indexed sender, uint256 amount);
    event SurplusSwept(address indexed to, uint256 amount);
    event EmergencyWithdrawalInitiated(address indexed initiator, uint256 unlockTime);
    event EmergencyWithdrawalCanceled(address indexed canceler);
    event EmergencyWithdrawalExecuted(address indexed to, uint256 amount);
    event UnescrowedDeposit(address indexed sender, uint256 amount);
    event UpgradedToHyperlaneV2(address indexed hook, address indexed ism, uint256 domainCount);

    // ============ Constructor ============

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(address _mailbox) HyperlaneTokenRouterUpgradeable(_mailbox) {
        _disableInitializers();
    }

    // ============ V2 Upgrade Initialization ============

    /// @notice Atomically configures Hyperlane routing during `upgradeToAndCall` from V1.
    function initializeV2(
        address _hook,
        address _ism,
        uint32[] calldata _domains,
        bytes32[] calldata _routers,
        uint256[] calldata _gasLimits
    ) external onlyOwner reinitializer(2) {
        __HyperlaneTokenRouter_init(_hook, _ism, _domains, _routers, _gasLimits);
        emit UpgradedToHyperlaneV2(_hook, _ism, _domains.length);
    }

    // ============ Receive ============

    /// @notice Accepts direct native transfers as unescrowed surplus (use `seedEscrow()` to add to escrow).
    receive() external payable {
        emit UnescrowedDeposit(msg.sender, msg.value);
    }

    // ============ Token Interface ============

    /// @inheritdoc HyperlaneTokenRouterUpgradeable
    function token() public pure override returns (address) {
        return address(0);
    }

    // ============ Bridging Overrides ============

    /// @inheritdoc HyperlaneTokenRouterUpgradeable
    function handle(
        uint32 _origin,
        bytes32 _sender,
        bytes calldata _message
    ) public payable virtual override nonReentrant {
        super.handle(_origin, _sender, _message);
    }

    function _transferRemote(
        uint32 _destination,
        bytes32 _recipient,
        uint256 _amountOrId,
        uint256 _value,
        bytes memory _hookMetadata,
        address _hook
    ) internal virtual override nonReentrant returns (bytes32 messageId) {
        if (shutdown) revert IrysNativeOFTAdapter__Shutdown();
        if (paused()) revert EnforcedPause();
        if (_recipient == bytes32(0) || address(uint160(uint256(_recipient))) == address(0)) {
            revert HyperlaneRouter__ZeroRecipient();
        }
        if (_amountOrId == 0) revert HyperlaneRouter__ZeroAmount();

        bytes32 remoteRouter = _mustHaveRemoteRouter(_destination);
        bytes memory body = TokenMessage.format(_recipient, _amountOrId);
        uint256 gasFee = _quoteDispatchTo(_destination, remoteRouter, body, _hookMetadata, _hook);

        uint256 requiredValue = _amountOrId + gasFee;
        if (_value < requiredValue) {
            revert IrysNativeOFTAdapter__InsufficientMessageValue(_value, requiredValue);
        }

        // CEI: verify backing and increment escrow before dispatching fee to Mailbox
        uint256 newObligations = totalObligations() + _amountOrId;
        if (address(this).balance < newObligations) {
            revert IrysNativeOFTAdapter__EscrowInvariantBroken(address(this).balance, newObligations);
        }
        totalEscrowed += _amountOrId;

        // Forward only fee + any excess overpayment (refunded by IGP via hookMetadata); keep _amountOrId escrowed
        uint256 dispatchValue = _value - _amountOrId;
        messageId = _dispatchTo(_destination, remoteRouter, body, dispatchValue, _hookMetadata, _hook);

        uint256 obligationsAfter = totalObligations();
        if (address(this).balance < obligationsAfter) {
            revert IrysNativeOFTAdapter__EscrowInvariantBroken(address(this).balance, obligationsAfter);
        }

        emit SentTransferRemote(_destination, _recipient, _amountOrId);
    }

    function _transferFromSender(uint256) internal pure override {
        // Native tokens are collected via msg.value directly in `_transferRemote`.
    }

    function _transferTo(address _recipient, uint256 _amount, uint32 _origin) internal override {
        if (shutdown) revert IrysNativeOFTAdapter__Shutdown();
        if (paused()) revert EnforcedPause();
        if (_recipient == address(0)) revert IrysNativeOFTAdapter__ZeroAddress();

        if (totalEscrowed < _amount) {
            revert IrysNativeOFTAdapter__InsufficientEscrow(totalEscrowed, _amount);
        }

        unchecked {
            totalEscrowed -= _amount;
        }

        (bool success,) = payable(_recipient).call{ value: _amount }("");
        if (success) {
            emit CreditSucceeded(_recipient, _amount, _origin);
        } else {
            claimable[_recipient] += _amount;
            totalClaimable += _amount;
            emit CreditQueued(_recipient, _amount, _origin);
        }
    }

    // ============ Pausable ============

    function pause() external onlyOwner {
        if (shutdown) revert IrysNativeOFTAdapter__Shutdown();
        _pause();
    }

    function unpause() external onlyOwner {
        if (shutdown) revert IrysNativeOFTAdapter__Shutdown();
        if (emergencyUnlockTime != 0) revert IrysNativeOFTAdapter__EmergencyActive();
        _unpause();
    }

    // ============ Claim ============

    function _executeClaim(address _from, address payable _to) internal returns (uint256 amount) {
        amount = claimable[_from];
        if (amount == 0) revert IrysNativeOFTAdapter__NothingToClaim();

        claimable[_from] = 0;
        if (totalClaimable < amount) {
            revert IrysNativeOFTAdapter__EscrowInvariantBroken(address(this).balance, totalObligations());
        }
        unchecked {
            totalClaimable -= amount;
        }

        (bool success,) = _to.call{ value: amount }("");
        if (!success) revert IrysNativeOFTAdapter__ClaimTransferFailed();
    }

    function claim() external nonReentrant {
        if (shutdown) revert IrysNativeOFTAdapter__Shutdown();
        uint256 amount = _executeClaim(msg.sender, payable(msg.sender));
        emit Claimed(msg.sender, amount);
    }

    function claimFor(address _recipient) external nonReentrant {
        if (shutdown) revert IrysNativeOFTAdapter__Shutdown();
        uint256 amount = _executeClaim(_recipient, payable(_recipient));
        emit Claimed(_recipient, amount);
    }

    function claimTo(address payable _to) external nonReentrant {
        if (shutdown) revert IrysNativeOFTAdapter__Shutdown();
        if (_to == address(0)) revert IrysNativeOFTAdapter__ZeroAddress();
        uint256 amount = _executeClaim(msg.sender, _to);
        emit ClaimedTo(msg.sender, _to, amount);
    }

    // ============ Escrow Management ============

    function seedEscrow() external payable onlyOwner {
        if (shutdown) revert IrysNativeOFTAdapter__Shutdown();
        if (msg.value == 0) revert IrysNativeOFTAdapter__ZeroSeedAmount();
        totalEscrowed += msg.value;
        emit EscrowSeeded(msg.sender, msg.value);
    }

    function surplusBalance() public view returns (uint256) {
        uint256 obligations = totalObligations();
        uint256 bal = address(this).balance;
        if (bal <= obligations) return 0;
        return bal - obligations;
    }

    function sweepSurplus(uint256 _amount) external onlyOwner nonReentrant {
        uint256 surplus = surplusBalance();
        if (_amount > surplus) {
            revert IrysNativeOFTAdapter__InsufficientSurplus(surplus, _amount);
        }

        address payable recipient = payable(owner());
        (bool success,) = recipient.call{ value: _amount }("");
        if (!success) revert IrysNativeOFTAdapter__SweepFailed();

        emit SurplusSwept(recipient, _amount);
    }

    // ============ View Functions ============

    function lockedBalance() external view returns (uint256) {
        return totalObligations();
    }

    function totalObligations() public view returns (uint256) {
        return totalEscrowed + totalClaimable;
    }

    function backingBalance() public view returns (uint256) {
        return address(this).balance;
    }

    function isFullyBacked() external view returns (bool) {
        return address(this).balance >= totalObligations();
    }

    // ============ Two-Step Ownership ============

    function pendingOwner() public view virtual returns (address) {
        return _pendingOwner;
    }

    function transferOwnership(address newOwner) public virtual override onlyOwner {
        if (newOwner == address(0)) revert IrysNativeOFTAdapter__ZeroAddress();
        if (_pendingOwner != address(0)) {
            emit OwnershipTransferCanceled();
        }
        _pendingOwner = newOwner;
        emit OwnershipTransferStarted(owner(), newOwner);
    }

    function acceptOwnership() public virtual {
        if (msg.sender != _pendingOwner) revert IrysNativeOFTAdapter__NotPendingOwner();
        delete _pendingOwner;
        _transferOwnership(msg.sender);
    }

    function cancelOwnershipTransfer() public virtual onlyOwner {
        delete _pendingOwner;
        emit OwnershipTransferCanceled();
    }

    function renounceOwnership() public view override onlyOwner {
        revert IrysNativeOFTAdapter__RenounceOwnershipDisabled();
    }

    // ============ Upgrade ============

    function _authorizeUpgrade(address newImplementation) internal view override onlyOwner {
        if (newImplementation == address(0)) revert IrysNativeOFTAdapter__ZeroAddress();
        if (newImplementation.code.length == 0) revert IrysNativeOFTAdapter__InvalidImplementation();
    }

    // ============ Emergency Withdrawal ============

    function emergencyTimelockDuration() public pure virtual returns (uint256) {
        return 2 days;
    }

    function initiateEmergencyWithdrawal() external onlyOwner {
        if (shutdown) revert IrysNativeOFTAdapter__Shutdown();
        if (emergencyUnlockTime != 0) revert IrysNativeOFTAdapter__EmergencyActive();
        _pausedBeforeEmergency = paused();
        emergencyUnlockTime = block.timestamp + emergencyTimelockDuration();
        if (!_pausedBeforeEmergency) _pause();
        emit EmergencyWithdrawalInitiated(msg.sender, emergencyUnlockTime);
    }

    function cancelEmergencyWithdrawal() external onlyOwner {
        if (shutdown) revert IrysNativeOFTAdapter__Shutdown();
        if (emergencyUnlockTime == 0) revert IrysNativeOFTAdapter__EmergencyNotActive();
        delete emergencyUnlockTime;
        if (!_pausedBeforeEmergency) _unpause();
        delete _pausedBeforeEmergency;
        emit EmergencyWithdrawalCanceled(msg.sender);
    }

    function emergencyWithdraw() external onlyOwner nonReentrant {
        if (emergencyUnlockTime == 0) revert IrysNativeOFTAdapter__EmergencyNotActive();
        if (block.timestamp < emergencyUnlockTime) {
            revert IrysNativeOFTAdapter__EmergencyNotReady(block.timestamp, emergencyUnlockTime);
        }

        uint256 amount = address(this).balance;
        address payable recipient = payable(owner());

        shutdown = true;
        totalEscrowed = 0;
        totalClaimable = 0;
        delete emergencyUnlockTime;

        (bool success,) = recipient.call{ value: amount }("");
        if (!success) revert IrysNativeOFTAdapter__EmergencyWithdrawFailed();

        emit EmergencyWithdrawalExecuted(recipient, amount);
    }

    function isEmergencyActive() external view returns (bool) {
        return emergencyUnlockTime != 0;
    }
}
