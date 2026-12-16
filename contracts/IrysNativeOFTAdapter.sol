// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import { Initializable } from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import { PausableUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import { ReentrancyGuardUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/ReentrancyGuardUpgradeable.sol";
import { OFTCoreUpgradeable } from "@layerzerolabs/oft-evm-upgradeable/contracts/oft/OFTCoreUpgradeable.sol";
import { MessagingFee, MessagingReceipt, OFTReceipt, SendParam, OFTLimit, OFTFeeDetail } from "@layerzerolabs/oft-evm/contracts/interfaces/IOFT.sol";
import { Origin } from "@layerzerolabs/oapp-evm/contracts/oapp/interfaces/IOAppReceiver.sol";

/// @title IrysNativeOFTAdapter
/// @notice Adapter for bridging native L1 Irys tokens to remote chains via LayerZero
/// @dev Escrows native tokens when sending to remote chains, releases when receiving from remote chains.
///      This contract acts as the canonical token reservoir - all tokens on remote OFT chains
///      are backed by native tokens locked in this adapter.
/// @custom:oz-upgrades-unsafe-allow constructor
contract IrysNativeOFTAdapter is
    Initializable,
    PausableUpgradeable,
    ReentrancyGuardUpgradeable,
    UUPSUpgradeable,
    OFTCoreUpgradeable
{
    // ============ Constants ============

    /// @notice Native token decimals (18 for EVM chains)
    uint8 public constant NATIVE_DECIMALS = 18;

    // ============ State Variables ============

    /// @notice Address of the pending owner for two-step ownership transfer
    address private _pendingOwner;

    /// @notice Total native tokens escrowed (authoritative locked balance)
    /// @dev Use this instead of address(this).balance to avoid force-send attacks
    uint256 public totalEscrowed;

    /// @notice Claimable credits for recipients whose native transfer failed
    mapping(address => uint256) public claimable;

    /// @notice Total amount currently claimable across all recipients
    uint256 public totalClaimable;

    /// @notice Timestamp after which emergency withdrawal is allowed (0 = not initiated)
    /// @dev Set via initiateEmergencyWithdrawal(), cleared via cancelEmergencyWithdrawal()
    uint256 public emergencyUnlockTime;

    /// @notice True after emergencyWithdraw() executes; permanently disables mutating operations
    bool public shutdown;

    /// @notice Whether the contract was paused before emergency was initiated
    /// @dev Used by cancelEmergencyWithdrawal() to restore the prior pause state
    bool private _pausedBeforeEmergency;

    /// @notice Reserved storage gap for future upgrades
    /// @dev This allows adding new state variables without corrupting storage layout
    uint256[47] private __gap;

    // ============ Errors ============

    /// @notice Thrown when a zero address is provided where not allowed
    error IrysNativeOFTAdapter__ZeroAddress();

    /// @notice Thrown when attempting to renounce ownership (disabled)
    error IrysNativeOFTAdapter__RenounceOwnershipDisabled();

    /// @notice Thrown when acceptOwnership is called by non-pending owner
    error IrysNativeOFTAdapter__NotPendingOwner();

    /// @notice Thrown when upgrade target is not a valid contract
    error IrysNativeOFTAdapter__InvalidImplementation();

    /// @notice Thrown when msg.value doesn't match required amount (fee + bridged amount)
    error IrysNativeOFTAdapter__IncorrectMessageValue(uint256 provided, uint256 required);

    /// @notice Thrown when claim amount is zero
    error IrysNativeOFTAdapter__NothingToClaim();

    /// @notice Thrown when native transfer fails during claim
    error IrysNativeOFTAdapter__ClaimTransferFailed();

    /// @notice Thrown when seedEscrow is called with zero value
    error IrysNativeOFTAdapter__ZeroSeedAmount();

    /// @notice Thrown when _credit attempts to release more than escrowed
    error IrysNativeOFTAdapter__InsufficientEscrow(uint256 escrowed, uint256 requested);

    /// @notice Thrown when sweepSurplus requests more than available surplus
    error IrysNativeOFTAdapter__InsufficientSurplus(uint256 available, uint256 requested);

    /// @notice Thrown when sweepSurplus transfer fails
    error IrysNativeOFTAdapter__SweepFailed();

    /// @notice Thrown when emergency withdrawal is attempted before timelock expires
    error IrysNativeOFTAdapter__EmergencyNotReady(uint256 currentTime, uint256 unlockTime);

    /// @notice Thrown when emergency withdrawal is not active
    error IrysNativeOFTAdapter__EmergencyNotActive();

    /// @notice Thrown when emergency withdrawal transfer fails
    error IrysNativeOFTAdapter__EmergencyWithdrawFailed();

    /// @notice Thrown when a mutating operation is called after emergency withdrawal
    error IrysNativeOFTAdapter__Shutdown();

    /// @notice Thrown when unpause is called while emergency withdrawal is active
    error IrysNativeOFTAdapter__EmergencyActive();

    /// @notice Thrown when escrow backing invariant is violated after _lzSend
    error IrysNativeOFTAdapter__EscrowInvariantBroken(uint256 balance, uint256 obligations);

    // ============ Events ============

    /// @notice Emitted when ownership transfer is initiated
    /// @param previousOwner The current owner initiating the transfer
    /// @param newOwner The address that can accept ownership
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);

    /// @notice Emitted when a pending ownership transfer is canceled
    event OwnershipTransferCanceled();

    /// @notice Emitted when a credit transfer succeeds
    /// @param recipient The address that received the funds
    /// @param amount The amount credited
    /// @param srcEid The source endpoint ID
    event CreditSucceeded(address indexed recipient, uint256 amount, uint32 srcEid);

    /// @notice Emitted when a credit transfer fails and is queued for later claim
    /// @param recipient The intended recipient
    /// @param amount The amount queued
    /// @param srcEid The source endpoint ID
    event CreditQueued(address indexed recipient, uint256 amount, uint32 srcEid);

    /// @notice Emitted when a queued credit is claimed (claim or claimFor)
    /// @param recipient The address that received the claimed funds
    /// @param amount The amount claimed
    event Claimed(address indexed recipient, uint256 amount);

    /// @notice Emitted when a queued credit is claimed and redirected (claimTo)
    /// @param claimant The address whose claimable balance was consumed
    /// @param to The address that received the claimed funds
    /// @param amount The amount claimed
    event ClaimedTo(address indexed claimant, address indexed to, uint256 amount);

    /// @notice Emitted when escrow is seeded with native tokens
    /// @param sender The address that sent the tokens
    /// @param amount The amount of tokens seeded
    event EscrowSeeded(address indexed sender, uint256 amount);

    /// @notice Emitted when surplus funds are swept
    /// @param to The recipient of the surplus
    /// @param amount The amount swept
    event SurplusSwept(address indexed to, uint256 amount);

    /// @notice Emitted when emergency withdrawal is initiated
    /// @param initiator The owner who initiated the emergency
    /// @param unlockTime The timestamp when withdrawal becomes available
    event EmergencyWithdrawalInitiated(address indexed initiator, uint256 unlockTime);

    /// @notice Emitted when emergency withdrawal is canceled
    /// @param canceler The owner who canceled the emergency
    event EmergencyWithdrawalCanceled(address indexed canceler);

    /// @notice Emitted when emergency withdrawal is executed
    /// @param to The recipient of the withdrawn funds
    /// @param amount The total amount withdrawn
    event EmergencyWithdrawalExecuted(address indexed to, uint256 amount);

    /// @notice Emitted when native tokens arrive via receive() outside the escrow path
    /// @dev These funds are not tracked in totalEscrowed and appear as surplusBalance()
    /// @param sender The address that sent the tokens
    /// @param amount The amount received
    event UnescrowedDeposit(address indexed sender, uint256 amount);

    // ============ Constructor ============

    /// @notice Constructor sets immutable variables (decimals and LZ endpoint)
    /// @param _lzEndpoint The LayerZero endpoint address on this chain
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(address _lzEndpoint) OFTCoreUpgradeable(NATIVE_DECIMALS, _lzEndpoint) {
        if (_lzEndpoint == address(0)) revert IrysNativeOFTAdapter__ZeroAddress();
        _disableInitializers();
    }

    // ============ Initialization ============

    /// @notice Initializes the adapter with the owner/delegate address
    /// @param _delegate The address that will own the contract and configure OApp settings
    /// @dev Should be a Gnosis Safe or other multisig for production deployments
    function initialize(address _delegate) public initializer {
        if (_delegate == address(0)) revert IrysNativeOFTAdapter__ZeroAddress();

        __OFTCore_init(_delegate);
        __Ownable_init(_delegate);
        __UUPSUpgradeable_init();
        __Pausable_init();
        __ReentrancyGuard_init();
    }

    // ============ Receive ============

    /// @notice Allows the contract to receive native tokens
    /// @dev Required for receiving bridged tokens back from remote chains.
    ///      Funds arriving here are NOT escrowed — they become sweepable surplus.
    ///      Use seedEscrow() to add funds to the escrow accounting.
    receive() external payable {
        emit UnescrowedDeposit(msg.sender, msg.value);
    }

    // ============ Token Interface ============

    /// @notice Returns the address of the token (address(0) for native)
    /// @return The zero address indicating native token
    function token() public pure returns (address) {
        return address(0);
    }

    /// @notice Indicates whether approval is required to send
    /// @return false since native tokens don't require approval
    function approvalRequired() external pure returns (bool) {
        return false;
    }

    // ============ Receive Override ============

    /// @notice Guards the LZ receive path with nonReentrant
    /// @dev _credit makes a native value transfer via .call{value:} which hands execution
    ///      to the recipient. Although CEI ordering prevents state corruption, nonReentrant
    ///      closes the re-entry vector as defense in depth.
    ///      NOTE: If a recipient contract's receive() re-enters this adapter (e.g., auto-bridge
    ///      out, auto-claim), the call will revert due to the reentrancy lock. In that case
    ///      _credit queues the amount into claimable[] for later retrieval via claim/claimTo.
    function lzReceive(
        Origin calldata _origin,
        bytes32 _guid,
        bytes calldata _message,
        address _executor,
        bytes calldata _extraData
    ) public payable virtual override nonReentrant {
        super.lzReceive(_origin, _guid, _message, _executor, _extraData);
    }

    // ============ Send Override ============

    /// @notice Executes the send operation while ensuring correct native amount is sent
    /// @param _sendParam The parameters for the send operation
    /// @param _fee The calculated fee for the send() operation
    /// @param _refundAddress The address to receive any excess funds
    /// @return msgReceipt The receipt for the send operation
    /// @return oftReceipt The OFT receipt information
    /// @dev msg.value must equal exactly: _fee.nativeFee + amountSentLD (computed via _debitView)
    function send(
        SendParam calldata _sendParam,
        MessagingFee calldata _fee,
        address _refundAddress
    ) external payable virtual override nonReentrant returns (MessagingReceipt memory msgReceipt, OFTReceipt memory oftReceipt) {
        if (shutdown) revert IrysNativeOFTAdapter__Shutdown();
        // Fail fast if paused (saves gas vs discovering in _debit)
        if (paused()) revert EnforcedPause();

        // Compute exact debited amount
        (uint256 amountSentLD, uint256 amountReceivedLD) = _debitView(
            _sendParam.amountLD,
            _sendParam.minAmountLD,
            _sendParam.dstEid
        );

        uint256 requiredMsgValue = _fee.nativeFee + amountSentLD;
        if (msg.value != requiredMsgValue) {
            revert IrysNativeOFTAdapter__IncorrectMessageValue(msg.value, requiredMsgValue);
        }

        // Debit native tokens (records escrow, tokens already in contract via msg.value)
        _debit(msg.sender, _sendParam.amountLD, _sendParam.minAmountLD, _sendParam.dstEid);

        // Build the message and options
        (bytes memory message, bytes memory options) = _buildMsgAndOptions(_sendParam, amountReceivedLD);

        // Send via LayerZero
        msgReceipt = _lzSend(_sendParam.dstEid, message, options, _fee, _refundAddress);

        // Post-condition: escrow backing must hold after _lzSend forwards the fee
        uint256 obligations = totalObligations();
        if (address(this).balance < obligations) {
            revert IrysNativeOFTAdapter__EscrowInvariantBroken(address(this).balance, obligations);
        }

        // Formulate the OFT receipt
        oftReceipt = OFTReceipt(amountSentLD, amountReceivedLD);

        emit OFTSent(msgReceipt.guid, _sendParam.dstEid, msg.sender, amountSentLD, amountReceivedLD);
    }

    // ============ Quote Override ============

    /// @notice Provides the fee breakdown and settings for an OFT operation
    /// @param _sendParam The parameters for the send operation
    /// @return oftLimit The OFT limit information
    /// @return oftFeeDetails The details of OFT fees
    /// @return oftReceipt The OFT receipt information
    function quoteOFT(
        SendParam calldata _sendParam
    )
        external
        view
        virtual
        override
        returns (OFTLimit memory oftLimit, OFTFeeDetail[] memory oftFeeDetails, OFTReceipt memory oftReceipt)
    {
        oftLimit = OFTLimit(0, type(uint256).max);
        oftFeeDetails = new OFTFeeDetail[](0);

        (uint256 amountSentLD, uint256 amountReceivedLD) = _debitView(
            _sendParam.amountLD,
            _sendParam.minAmountLD,
            _sendParam.dstEid
        );
        oftReceipt = OFTReceipt(amountSentLD, amountReceivedLD);
    }

    // ============ Pausable ============

    /// @notice Pauses all bridge operations (lock/unlock)
    /// @dev Only callable by owner. Use in emergencies to halt bridging.
    function pause() external onlyOwner {
        if (shutdown) revert IrysNativeOFTAdapter__Shutdown();
        _pause();
    }

    /// @notice Unpauses bridge operations
    /// @dev Only callable by owner. Cannot unpause while emergency withdrawal is active —
    ///      use cancelEmergencyWithdrawal() instead, which clears the emergency and unpauses.
    function unpause() external onlyOwner {
        if (shutdown) revert IrysNativeOFTAdapter__Shutdown();
        if (emergencyUnlockTime != 0) revert IrysNativeOFTAdapter__EmergencyActive();
        _unpause();
    }

    // ============ Debit/Credit Overrides ============

    /// @notice Locks native tokens when bridging to a remote chain
    /// @dev Native tokens are already "locked" via msg.value in the overridden send()
    /// @param _amountLD The amount of tokens in local decimals
    /// @param _minAmountLD The minimum amount to send (slippage protection)
    /// @param _dstEid The destination endpoint ID
    /// @return amountSentLD The actual amount sent in local decimals
    /// @return amountReceivedLD The amount that will be received on the remote chain
    function _debit(
        address,
        uint256 _amountLD,
        uint256 _minAmountLD,
        uint32 _dstEid
    ) internal virtual override returns (uint256 amountSentLD, uint256 amountReceivedLD) {
        (amountSentLD, amountReceivedLD) = _debitView(_amountLD, _minAmountLD, _dstEid);

        // Verify the contract actually has enough balance to back this escrow increase.
        // balance includes msg.value already since we're in the same call frame.
        uint256 newObligations = totalObligations() + amountSentLD;
        if (address(this).balance < newObligations) {
            revert IrysNativeOFTAdapter__EscrowInvariantBroken(address(this).balance, newObligations);
        }

        totalEscrowed += amountSentLD;
    }

    /// @notice Unlocks native tokens when receiving from a remote chain
    /// @dev If native transfer fails, queues the credit for later claim instead of reverting
    /// @param _to The address to credit tokens to
    /// @param _amountLD The amount of tokens in local decimals
    /// @param _srcEid The source endpoint ID
    /// @return amountReceivedLD The actual amount received in local decimals
    function _credit(
        address _to,
        uint256 _amountLD,
        uint32 _srcEid
    ) internal virtual override returns (uint256 amountReceivedLD) {
        if (shutdown) revert IrysNativeOFTAdapter__Shutdown();
        if (paused()) revert EnforcedPause();
        if (_to == address(0)) revert IrysNativeOFTAdapter__ZeroAddress();

        // Guard against underflow with explicit check
        if (totalEscrowed < _amountLD) {
            revert IrysNativeOFTAdapter__InsufficientEscrow(totalEscrowed, _amountLD);
        }

        // Update escrow accounting (safe after bound check)
        unchecked {
            totalEscrowed -= _amountLD;
        }

        // Attempt native transfer
        (bool success,) = payable(_to).call{value: _amountLD}("");

        if (success) {
            emit CreditSucceeded(_to, _amountLD, _srcEid);
        } else {
            // Queue for later claim instead of reverting.
            // This path also triggers when the recipient's receive() re-enters this
            // adapter (e.g., auto-bridge), since lzReceive holds the reentrancy lock.
            claimable[_to] += _amountLD;
            totalClaimable += _amountLD;
            emit CreditQueued(_to, _amountLD, _srcEid);
        }

        return _amountLD;
    }

    /// @notice Overridden to relax the strict msg.value == _nativeFee check from OAppSender.
    /// @dev send() bundles the bridged amount and the LZ fee into a single msg.value,
    ///      so msg.value will always exceed _nativeFee. We still verify at-least-enough.
    /// @param _nativeFee The native fee to be paid
    /// @return nativeFee The amount of native currency paid
    function _payNative(uint256 _nativeFee) internal view override returns (uint256 nativeFee) {
        if (msg.value < _nativeFee) revert NotEnoughNative(msg.value);
        return _nativeFee;
    }

    // ============ Claim ============

    /// @notice Internal function to execute claim logic
    /// @param _from The address whose claimable balance to consume
    /// @param _to The address to send the funds to
    /// @return amount The amount that was claimed
    function _executeClaim(address _from, address payable _to) internal returns (uint256 amount) {
        amount = claimable[_from];
        if (amount == 0) revert IrysNativeOFTAdapter__NothingToClaim();

        claimable[_from] = 0;
        if (totalClaimable < amount) {
            revert IrysNativeOFTAdapter__EscrowInvariantBroken(address(this).balance, totalObligations());
        }
        unchecked { totalClaimable -= amount; }

        (bool success,) = _to.call{value: amount}("");
        if (!success) revert IrysNativeOFTAdapter__ClaimTransferFailed();
    }

    /// @notice Allows recipients to claim credits that failed during initial transfer
    /// @dev Uses nonReentrant to prevent reentrancy attacks on native transfer
    function claim() external nonReentrant {
        if (shutdown) revert IrysNativeOFTAdapter__Shutdown();
        uint256 amount = _executeClaim(msg.sender, payable(msg.sender));
        emit Claimed(msg.sender, amount);
    }

    /// @notice Allows claiming on behalf of another address (sends to that address)
    /// @param _recipient The address to claim for and send to
    /// @dev Uses nonReentrant to prevent reentrancy attacks on native transfer
    function claimFor(address _recipient) external nonReentrant {
        if (shutdown) revert IrysNativeOFTAdapter__Shutdown();
        uint256 amount = _executeClaim(_recipient, payable(_recipient));
        emit Claimed(_recipient, amount);
    }

    /// @notice Allows caller to claim their credits and redirect to a different address
    /// @param _to The address to send the claimed funds to
    /// @dev Useful when the original recipient is a contract that cannot receive native tokens,
    ///      or whose receive() re-enters this adapter (triggering the reentrancy guard) and
    ///      therefore has its credit queued instead of delivered inline.
    function claimTo(address payable _to) external nonReentrant {
        if (shutdown) revert IrysNativeOFTAdapter__Shutdown();
        if (_to == address(0)) revert IrysNativeOFTAdapter__ZeroAddress();
        uint256 amount = _executeClaim(msg.sender, _to);
        emit ClaimedTo(msg.sender, _to, amount);
    }

    // ============ Escrow Management ============

    /// @notice Seeds the escrow with native tokens to back existing remote OFT supply
    /// @dev Only callable by owner. Used to initialize escrow for pre-existing ERC20 tokens
    ///      on remote chains that need to be bridgeable back to this chain.
    ///
    ///      IMPORTANT: To pre-fund backing for remote supply, you MUST call this function.
    ///      Do NOT fund via plain transfer to receive() - that will become sweepable surplus,
    ///      not escrow. Only seedEscrow() increases totalEscrowed.
    function seedEscrow() external payable onlyOwner {
        if (shutdown) revert IrysNativeOFTAdapter__Shutdown();
        if (msg.value == 0) revert IrysNativeOFTAdapter__ZeroSeedAmount();
        totalEscrowed += msg.value;
        emit EscrowSeeded(msg.sender, msg.value);
    }

    /// @notice Returns the surplus balance (funds above obligations)
    /// @dev Surplus = balance - (escrowed + claimable). Can accumulate from force-sends.
    /// @return The amount of surplus funds available for sweeping
    function surplusBalance() public view returns (uint256) {
        uint256 obligations = totalObligations();
        uint256 bal = address(this).balance;
        if (bal <= obligations) return 0;
        return bal - obligations;
    }

    /// @notice Sweeps surplus funds to the owner
    /// @dev Only callable by owner. Only sweeps funds above obligations (escrow + claimable).
    ///      Intentionally NOT gated by shutdown — allows recovering force-sent dust after
    ///      emergency withdrawal drains the contract.
    /// @param _amount The amount to sweep (must be <= surplusBalance())
    function sweepSurplus(uint256 _amount) external onlyOwner nonReentrant {
        uint256 surplus = surplusBalance();
        if (_amount > surplus) {
            revert IrysNativeOFTAdapter__InsufficientSurplus(surplus, _amount);
        }

        address payable recipient = payable(owner());
        (bool success,) = recipient.call{value: _amount}("");
        if (!success) revert IrysNativeOFTAdapter__SweepFailed();

        emit SurplusSwept(recipient, _amount);
    }

    // ============ View Functions ============

    /// @notice Returns the total amount of native tokens locked in the adapter
    /// @dev Includes both active escrow and queued claims — funds in the claim queue
    ///      are still locked for users even though they've moved out of totalEscrowed.
    /// @return The total locked native tokens (totalEscrowed + totalClaimable)
    function lockedBalance() external view returns (uint256) {
        return totalObligations();
    }

    /// @notice Returns the total obligations (escrowed + claimable)
    /// @dev Useful for monitoring: backingBalance() should always >= totalObligations()
    /// @return The sum of totalEscrowed and totalClaimable
    function totalObligations() public view returns (uint256) {
        return totalEscrowed + totalClaimable;
    }

    /// @notice Returns the contract's native token balance
    /// @dev This is the actual balance, which should always be >= totalObligations()
    /// @return The contract's native balance
    function backingBalance() public view returns (uint256) {
        return address(this).balance;
    }

    /// @notice Returns whether the contract is fully backed (balance >= obligations)
    /// @dev Useful for monitoring dashboards and alerts. Should always return true.
    /// @return True if backing balance covers all obligations
    function isFullyBacked() external view returns (bool) {
        return address(this).balance >= totalObligations();
    }

    // ============ Two-Step Ownership ============

    /// @notice Returns the address of the pending owner
    /// @return The pending owner address, or zero if no transfer is pending
    function pendingOwner() public view virtual returns (address) {
        return _pendingOwner;
    }

    /// @notice Initiates ownership transfer to a new address
    /// @dev The new owner must call acceptOwnership() to complete the transfer.
    ///      Replaces any existing pending transfer.
    /// @param newOwner The address to transfer ownership to
    function transferOwnership(address newOwner) public virtual override onlyOwner {
        if (newOwner == address(0)) revert IrysNativeOFTAdapter__ZeroAddress();
        if (_pendingOwner != address(0)) {
            emit OwnershipTransferCanceled();
        }
        _pendingOwner = newOwner;
        emit OwnershipTransferStarted(owner(), newOwner);
    }

    /// @notice Completes the ownership transfer and rotates the LayerZero endpoint delegate
    /// @dev Can only be called by the pending owner. Automatically updates the endpoint
    ///      delegate so the old owner cannot retain endpoint-configuration authority.
    function acceptOwnership() public virtual {
        if (msg.sender != _pendingOwner) revert IrysNativeOFTAdapter__NotPendingOwner();
        delete _pendingOwner;
        _transferOwnership(msg.sender);
        setDelegate(msg.sender);
    }

    /// @notice Cancels a pending ownership transfer
    /// @dev Only callable by the current owner
    function cancelOwnershipTransfer() public virtual onlyOwner {
        delete _pendingOwner;
        emit OwnershipTransferCanceled();
    }

    /// @notice Renouncing ownership is disabled to prevent accidental lockout
    /// @dev Always reverts. Ownership must be transferred, not renounced.
    function renounceOwnership() public override onlyOwner {
        revert IrysNativeOFTAdapter__RenounceOwnershipDisabled();
    }

    // ============ Upgrade ============

    /// @notice Authorizes an upgrade to a new implementation
    /// @dev Validates that the new implementation is a non-zero address with code
    /// @param newImplementation The address of the new implementation contract
    function _authorizeUpgrade(address newImplementation) internal override onlyOwner {
        if (newImplementation == address(0)) revert IrysNativeOFTAdapter__ZeroAddress();
        if (newImplementation.code.length == 0) revert IrysNativeOFTAdapter__InvalidImplementation();
    }

    // ============ Emergency Withdrawal ============

    /// @notice Returns the emergency withdrawal timelock duration
    /// @dev Override in test contracts to reduce timelock for faster testing
    /// @return The timelock duration in seconds (2 days for production)
    function emergencyTimelockDuration() public pure virtual returns (uint256) {
        return 2 days;
    }

    /// @notice Initiates emergency withdrawal with a timelock
    /// @dev Pauses all bridging operations immediately. Can be canceled before timelock expires.
    ///      Use only when LayerZero endpoint is compromised or permanently unavailable.
    function initiateEmergencyWithdrawal() external onlyOwner {
        if (shutdown) revert IrysNativeOFTAdapter__Shutdown();
        if (emergencyUnlockTime != 0) revert IrysNativeOFTAdapter__EmergencyActive();
        _pausedBeforeEmergency = paused();
        emergencyUnlockTime = block.timestamp + emergencyTimelockDuration();
        if (!_pausedBeforeEmergency) _pause();
        emit EmergencyWithdrawalInitiated(msg.sender, emergencyUnlockTime);
    }

    /// @notice Cancels a pending emergency withdrawal and restores prior pause state
    /// @dev If the contract was paused before the emergency, it remains paused after cancel.
    function cancelEmergencyWithdrawal() external onlyOwner {
        if (shutdown) revert IrysNativeOFTAdapter__Shutdown();
        if (emergencyUnlockTime == 0) revert IrysNativeOFTAdapter__EmergencyNotActive();
        delete emergencyUnlockTime;
        if (!_pausedBeforeEmergency) _unpause();
        delete _pausedBeforeEmergency;
        emit EmergencyWithdrawalCanceled(msg.sender);
    }

    /// @notice Executes emergency withdrawal after timelock expires
    /// @dev Withdraws entire contract balance to the owner. Resets totalEscrowed and
    ///      totalClaimable but does NOT clear individual claimable[address] entries (mappings
    ///      cannot be iterated). This is safe because the contract is drained of all funds.
    ///      IMPORTANT: Do NOT re-fund this contract after emergency withdrawal. Individual
    ///      claimable entries from the prior epoch would become claimable against new funds.
    ///      Deploy a fresh proxy instead.
    function emergencyWithdraw() external onlyOwner nonReentrant {
        if (emergencyUnlockTime == 0) revert IrysNativeOFTAdapter__EmergencyNotActive();
        if (block.timestamp < emergencyUnlockTime) {
            revert IrysNativeOFTAdapter__EmergencyNotReady(block.timestamp, emergencyUnlockTime);
        }

        uint256 amount = address(this).balance;
        address payable recipient = payable(owner());

        // Permanently disable mutating operations
        shutdown = true;

        // Reset all accounting since we're withdrawing everything
        totalEscrowed = 0;
        totalClaimable = 0;
        delete emergencyUnlockTime;

        (bool success,) = recipient.call{value: amount}("");
        if (!success) revert IrysNativeOFTAdapter__EmergencyWithdrawFailed();

        emit EmergencyWithdrawalExecuted(recipient, amount);
    }

    /// @notice Returns whether emergency withdrawal is currently pending
    /// @return True if emergency has been initiated but not yet executed or canceled
    function isEmergencyActive() external view returns (bool) {
        return emergencyUnlockTime != 0;
    }
}
