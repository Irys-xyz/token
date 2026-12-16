/*
 * Formal Verification Specification for contracts/IrysOFT.sol
 *
 * Covers:
 *  - ERC-20 solvency (sum of balances == totalSupply) and zero-address invariants
 *  - Initialization input validation, zero-supply allowance, and single-use lock
 *  - Two-step ownership transfer, cancellation, and disabled renouncement
 *  - Pausable emergency stop across transfers, burns, mints, and cross-chain ops
 *  - Fixed-supply conservation (only initialize / OFT send / OFT lzReceive mutate supply)
 *  - LayerZero OFT decimal conversion, dust removal, send/lzReceive accounting, and PreCrime safety
 *  - Owner-only access control across all administrative entrypoints
 */

using EndpointV2Mock as ep;

methods {
    // IrysOFT / ERC20 / Ownable / Pausable / OFT envfree views
    function owner() external returns (address) envfree;
    function pendingOwner() external returns (address) envfree;
    function paused() external returns (bool) envfree;
    function name() external returns (string) envfree;
    function symbol() external returns (string) envfree;
    function totalSupply() external returns (uint256) envfree;
    function balanceOf(address) external returns (uint256) envfree;
    function allowance(address, address) external returns (uint256) envfree;
    function decimals() external returns (uint8) envfree;
    function sharedDecimals() external returns (uint8) envfree;
    function decimalConversionRate() external returns (uint256) envfree;
    function token() external returns (address) envfree;
    function approvalRequired() external returns (bool) envfree;
    function endpoint() external returns (address) envfree;
    function peers(uint32) external returns (bytes32) envfree;
    function isPeer(uint32, bytes32) external returns (bool) envfree;
    function msgInspector() external returns (address) envfree;
    function preCrime() external returns (address) envfree;
    function oApp() external returns (address) envfree;
    function oftVersion() external returns (bytes4, uint64) envfree;
    function oAppVersion() external returns (uint64, uint64) envfree;
    function nextNonce(uint32, bytes32) external returns (uint64) envfree;

    // Harness pure/view helpers
    function harness_initializedVersion() external returns (uint64) envfree;
    function harness_isInitializing() external returns (bool) envfree;
    function harness_removeDust(uint256) external returns (uint256) envfree;
    function harness_toSD(uint256) external returns (uint64) envfree;
    function harness_toLD(uint64) external returns (uint256) envfree;
    function harness_debitView(uint256, uint256, uint32) external returns (uint256, uint256) envfree;
    function harness_stringLength(string) external returns (uint256) envfree;
    function harness_bytes32ToAddress(bytes32) external returns (address) envfree;
    function harness_addressToBytes32(address) external returns (bytes32) envfree;
    function harness_decodeSendTo(bytes) external returns (address) envfree;
    function harness_decodeAmountSD(bytes) external returns (uint64) envfree;
    function harness_isComposed(bytes) external returns (bool) envfree;
    function harness_expectedImplementationSlotConst() external returns (bytes32) envfree;

    // Linked EndpointV2Mock views
    function ep.delegates(address) external returns (address) envfree;
    function ep.sendCount() external returns (uint256) envfree;
    function ep.composeCount() external returns (uint256) envfree;
    function ep.lastComposeTo() external returns (address) envfree;
    function ep.lzToken() external returns (address) envfree;

    // External callback summaries for optional LayerZero hooks
    function _.inspect(bytes, bytes) external => NONDET;
    function _.buildSimulationResult() external => NONDET;
    function _.transferFrom(address, address, uint256) external => NONDET;
    function _.proxiableUUID() external => NONDET;
}

// ============================================================================
// Ghosts & Hooks (ERC-7201 OpenZeppelin ERC20Storage._balances)
// ============================================================================

// ERC20StorageLocation = keccak256(abi.encode(uint256(keccak256("openzeppelin.storage.ERC20")) - 1)) & ~bytes32(uint256(0xff))
// _balances is at offset 0 of ERC20Storage.
ghost mathint sumOfBalances {
    init_state axiom sumOfBalances == 0;
}

hook Sstore currentContract.(slot 0x52c63247e1f47db19d5ce0460030c497f067ca4cebf71ba98eeadabe20bace00)[KEY address account] uint256 newVal (uint256 oldVal) {
    sumOfBalances = sumOfBalances + newVal - oldVal;
}

hook Sload uint256 val currentContract.(slot 0x52c63247e1f47db19d5ce0460030c497f067ca4cebf71ba98eeadabe20bace00)[KEY address account] {
    require sumOfBalances >= to_mathint(val);
}

// Helper filter: exclude harness-only views & internal-only self call
definition isHarnessView(method f) returns bool =
    f.selector == sig:harness_initializedVersion().selector ||
    f.selector == sig:harness_isInitializing().selector ||
    f.selector == sig:harness_removeDust(uint256).selector ||
    f.selector == sig:harness_toSD(uint256).selector ||
    f.selector == sig:harness_toLD(uint64).selector ||
    f.selector == sig:harness_debitView(uint256,uint256,uint32).selector ||
    f.selector == sig:harness_stringLength(string).selector ||
    f.selector == sig:harness_bytes32ToAddress(bytes32).selector ||
    f.selector == sig:harness_addressToBytes32(address).selector ||
    f.selector == sig:harness_decodeSendTo(bytes).selector ||
    f.selector == sig:harness_decodeAmountSD(bytes).selector ||
    f.selector == sig:harness_isComposed(bytes).selector ||
    f.selector == sig:harness_implementationSlot().selector ||
    f.selector == sig:harness_expectedImplementationSlotConst().selector;

definition isExcludedFromGenericParametric(method f) returns bool =
    isHarnessView(f) ||
    f.selector == sig:upgradeToAndCall(address,bytes).selector ||
    f.selector == sig:lzReceiveAndRevert(IrysOFTHarness.InboundPacket[]).selector ||
    f.selector == sig:lzReceiveSimulate(IrysOFTHarness.Origin,bytes32,bytes,address,bytes).selector;

definition isMutatingExternal(method f) returns bool =
    !f.isView && !isExcludedFromGenericParametric(f);

definition isAlwaysRevertingWhenPaused(method f) returns bool =
    f.selector == sig:transfer(address,uint256).selector ||
    f.selector == sig:transferFrom(address,address,uint256).selector ||
    f.selector == sig:send(IrysOFTHarness.SendParam,IrysOFTHarness.MessagingFee,address).selector ||
    f.selector == sig:lzReceive(IrysOFTHarness.Origin,bytes32,bytes,address,bytes).selector ||
    f.selector == sig:pause().selector;

// ============================================================================
// Invariants
// ============================================================================

/// @notice Sum of all account balances always equals totalSupply().
invariant inv_solvency_sumOfBalancesEqualsTotalSupply()
    sumOfBalances == to_mathint(totalSupply())
    filtered { f -> !isExcludedFromGenericParametric(f) }
    {
        preserved with (env e) {
            require e.msg.sender != currentContract;
        }
    }

/// @notice Address zero can never hold a token balance.
invariant inv_zeroAddressBalanceIsZero()
    balanceOf(0) == 0
    filtered { f -> !isExcludedFromGenericParametric(f) }
    {
        preserved with (env e) {
            require e.msg.sender != currentContract;
        }
    }

/// @notice Once initialized (version == 1), owner can never become address(0).
invariant inv_initializedHasNonZeroOwner()
    harness_initializedVersion() == 1 => owner() != 0
    filtered { f -> !isExcludedFromGenericParametric(f) }
    {
        preserved with (env e) {
            require e.msg.sender != 0;
            require e.msg.sender != currentContract;
        }
    }

/// @notice An unowned contract cannot have a pending owner.
invariant inv_unownedHasNoPendingOwner()
    owner() == 0 => pendingOwner() == 0
    filtered { f -> !isExcludedFromGenericParametric(f) }
    {
        preserved with (env e) {
            require e.msg.sender != 0;
            require e.msg.sender != currentContract;
        }
    }

/// @notice Core OFT configuration constants remain immutable across all calls.
invariant inv_oftConstants()
    decimals() == 18 &&
    sharedDecimals() == 6 &&
    decimalConversionRate() == 1000000000000 &&
    token() == currentContract &&
    !approvalRequired() &&
    endpoint() == ep
    filtered { f -> !isExcludedFromGenericParametric(f) }

/// @notice Implementation constructor locks initializers at type(uint64).max so bare implementation cannot be initialized.
invariant inv_implementationLockedAfterConstruction()
    harness_initializedVersion() == max_uint64
    filtered {
        f -> !isExcludedFromGenericParametric(f) &&
             f.selector != sig:initialize(string,string,address,uint256).selector
    }

// ============================================================================
// Initialization Rules
// ============================================================================

/// @notice initialize() reverts on zero delegate, oversized supply, invalid name, or invalid symbol.
rule rule_initialize_inputValidation(
    env e,
    string _name,
    string _symbol,
    address _delegate,
    uint256 _totalSupply
) {
    uint256 nameLen = harness_stringLength(_name);
    uint256 symbolLen = harness_stringLength(_symbol);

    bool invalidInput =
        _delegate == 0 ||
        _totalSupply > max_uint256 / 2 ||
        nameLen == 0 || nameLen > 50 ||
        symbolLen == 0 || symbolLen > 20;

    require invalidInput;

    initialize@withrevert(e, _name, _symbol, _delegate, _totalSupply);
    assert lastReverted, "initialize must revert on invalid parameters";
}

/// @notice Successful initialize() sets owner, endpoint delegate, supply, balance, and initialized version.
rule rule_initialize_successState(
    env e,
    string _name,
    string _symbol,
    address _delegate,
    uint256 _totalSupply
) {
    require !paused();
    require totalSupply() == 0;
    require balanceOf(_delegate) == 0;

    initialize(e, _name, _symbol, _delegate, _totalSupply);

    assert owner() == _delegate;
    assert owner() != 0;
    assert ep.delegates(currentContract) == _delegate;
    assert !paused();
    assert harness_initializedVersion() == 1;
    assert !harness_isInitializing();
    assert totalSupply() == _totalSupply;
    assert balanceOf(_delegate) == _totalSupply;
}

/// @notice Zero initial supply is explicitly allowed for destination-chain deployments.
rule rule_initialize_zeroSupplyAllowed(
    env e,
    string _name,
    string _symbol,
    address _delegate
) {
    require e.msg.value == 0;
    require harness_initializedVersion() == 0;
    require !harness_isInitializing();
    require !paused();
    require _delegate != 0;
    uint256 nameLen = harness_stringLength(_name);
    uint256 symbolLen = harness_stringLength(_symbol);
    require nameLen >= 1 && nameLen <= 50;
    require symbolLen >= 1 && symbolLen <= 20;
    require harness_stringLength(name()) == 0;
    require harness_stringLength(symbol()) == 0;
    require totalSupply() == 0;
    require balanceOf(_delegate) == 0;

    initialize@withrevert(e, _name, _symbol, _delegate, 0);
    assert !lastReverted, "initialize with 0 totalSupply must succeed";
    assert owner() == _delegate;
    assert totalSupply() == 0;
    assert balanceOf(_delegate) == 0;
}

/// @notice Once initialized, initialize() cannot be called a second time.
rule rule_initialize_cannotBeCalledTwice(
    env e1,
    env e2,
    string name1,
    string symbol1,
    address delegate1,
    uint256 supply1,
    string name2,
    string symbol2,
    address delegate2,
    uint256 supply2
) {
    initialize(e1, name1, symbol1, delegate1, supply1);
    initialize@withrevert(e2, name2, symbol2, delegate2, supply2);
    assert lastReverted, "re-initialization must revert";
}

/// @notice On a deployed implementation contract (initializers disabled by constructor), initialize() always reverts.
rule rule_initialize_revertsWhenDisabled(
    env e,
    string _name,
    string _symbol,
    address _delegate,
    uint256 _totalSupply
) {
    requireInvariant inv_implementationLockedAfterConstruction();
    initialize@withrevert(e, _name, _symbol, _delegate, _totalSupply);
    assert lastReverted, "initialize must revert on implementation with disabled initializers";
}

// ============================================================================
// Two-Step Ownership & Renouncement Rules
// ============================================================================

/// @notice renounceOwnership() is permanently disabled and always reverts.
rule rule_renounceOwnership_alwaysReverts(env e) {
    renounceOwnership@withrevert(e);
    assert lastReverted, "renounceOwnership must always revert";
}

/// @notice transferOwnership() sets pendingOwner without changing owner, and rejects non-owner or address(0).
rule rule_transferOwnership_twoStep(env e, address newOwner) {
    address ownerBefore = owner();
    address pendingBefore = pendingOwner();

    transferOwnership@withrevert(e, newOwner);
    bool reverted = lastReverted;

    if (e.msg.sender != ownerBefore || newOwner == 0) {
        assert reverted, "transferOwnership must revert for non-owner or zero address";
    }
    if (!reverted) {
        assert owner() == ownerBefore, "transferOwnership must not immediately change owner";
        assert pendingOwner() == newOwner, "transferOwnership must set pendingOwner";
    } else {
        assert owner() == ownerBefore && pendingOwner() == pendingBefore;
    }
}

/// @notice acceptOwnership() transfers ownership strictly to pendingOwner and clears pendingOwner.
rule rule_acceptOwnership_completesTransfer(env e) {
    require e.msg.sender != 0;
    address ownerBefore = owner();
    address pendingBefore = pendingOwner();

    acceptOwnership@withrevert(e);
    bool reverted = lastReverted;

    if (e.msg.sender != pendingBefore) {
        assert reverted, "only pendingOwner may accept ownership";
    }
    if (!reverted) {
        assert owner() == pendingBefore;
        assert pendingOwner() == 0;
    } else {
        assert owner() == ownerBefore && pendingOwner() == pendingBefore;
    }
}

/// @notice cancelOwnershipTransfer() clears pendingOwner without changing owner, and is owner-only.
rule rule_cancelOwnershipTransfer_clearsPending(env e) {
    address ownerBefore = owner();

    cancelOwnershipTransfer@withrevert(e);
    bool reverted = lastReverted;

    assert (e.msg.sender != ownerBefore) => reverted, "only owner may cancel ownership transfer";
    assert !reverted => (owner() == ownerBefore && pendingOwner() == 0);
}

/// @notice Owner can only change via initialize() or acceptOwnership().
rule rule_onlyInitializeOrAcceptCanChangeOwner(env e, method f, calldataarg args)
    filtered { f -> isMutatingExternal(f) }
{
    require e.msg.sender != currentContract;
    address ownerBefore = owner();
    address pendingBefore = pendingOwner();

    f(e, args);

    address ownerAfter = owner();
    assert ownerAfter != ownerBefore => (
        f.selector == sig:initialize(string,string,address,uint256).selector ||
        (f.selector == sig:acceptOwnership().selector && e.msg.sender == pendingBefore && ownerAfter == pendingBefore)
    ), "unexpected function modified owner";
}

/// @notice pendingOwner can only change via transferOwnership, cancelOwnershipTransfer, or acceptOwnership.
rule rule_onlyOwnershipFunctionsChangePendingOwner(env e, method f, calldataarg args)
    filtered { f -> isMutatingExternal(f) }
{
    require e.msg.sender != currentContract;
    address ownerBefore = owner();
    address pendingBefore = pendingOwner();

    f(e, args);

    assert pendingOwner() != pendingBefore => (
        (f.selector == sig:transferOwnership(address).selector && e.msg.sender == ownerBefore) ||
        (f.selector == sig:cancelOwnershipTransfer().selector && e.msg.sender == ownerBefore) ||
        (f.selector == sig:acceptOwnership().selector && e.msg.sender == pendingBefore)
    ), "unexpected function modified pendingOwner";
}

// ============================================================================
// Pausable Emergency Stop Rules
// ============================================================================

/// @notice pause() and unpause() enforce owner-only access and strict state transitions.
rule rule_pause_unpause_lifecycle(env e) {
    address ownerBefore = owner();
    bool pausedBefore = paused();

    storage init = lastStorage;

    pause@withrevert(e);
    bool pauseReverted = lastReverted;
    assert (e.msg.sender != ownerBefore || pausedBefore) => pauseReverted,
        "pause must revert for non-owner or when already paused";
    assert !pauseReverted => paused(), "pause must set paused=true";

    unpause@withrevert(e) at init;
    bool unpauseReverted = lastReverted;
    assert (e.msg.sender != ownerBefore || !pausedBefore) => unpauseReverted,
        "unpause must revert for non-owner or when not paused";
    assert !unpauseReverted => !paused(), "unpause must set paused=false";
}

/// @notice Only owner via pause() or unpause() can change paused().
rule rule_onlyOwnerCanChangePaused(env e, method f, calldataarg args)
    filtered { f -> isMutatingExternal(f) }
{
    require e.msg.sender != currentContract;
    address ownerBefore = owner();
    bool pausedBefore = paused();

    f(e, args);

    assert paused() != pausedBefore => (
        e.msg.sender == ownerBefore &&
        (f.selector == sig:pause().selector || f.selector == sig:unpause().selector)
    ), "unexpected paused state transition";
}

/// @notice When paused, no non-reverting contract function can modify totalSupply() or any account's balance.
///         (transfer, transferFrom, send, lzReceive are proved to always revert when paused below.)
rule rule_pausedFreezesAllBalancesAndSupply(env e, method f, calldataarg args, address user)
    filtered { f -> isMutatingExternal(f) && !isAlwaysRevertingWhenPaused(f) }
{
    require e.msg.sender != currentContract;
    require paused();

    uint256 supplyBefore = totalSupply();
    uint256 balBefore = balanceOf(user);

    f(e, args);

    assert totalSupply() == supplyBefore, "totalSupply changed while paused";
    assert balanceOf(user) == balBefore, "balance changed while paused";
}

/// @notice When paused, transfer, transferFrom, send, and lzReceive all revert.
rule rule_pausedBlocksCoreTokenAndBridgeOps(
    env e,
    address from,
    address to,
    uint256 amount,
    IrysOFTHarness.SendParam sendParam,
    IrysOFTHarness.MessagingFee fee,
    address refund,
    IrysOFTHarness.Origin origin,
    bytes32 guid,
    bytes message,
    address executor,
    bytes extraData
) {
    require paused();
    storage init = lastStorage;

    transfer@withrevert(e, to, amount);
    assert lastReverted, "transfer must revert when paused";

    transferFrom@withrevert(e, from, to, amount) at init;
    assert lastReverted, "transferFrom must revert when paused";

    send@withrevert(e, sendParam, fee, refund) at init;
    assert lastReverted, "OFT send must revert when paused";

    lzReceive@withrevert(e, origin, guid, message, executor, extraData) at init;
    assert lastReverted, "OFT lzReceive must revert when paused";
}

// ============================================================================
// ERC-20 Accounting Rules
// ============================================================================

/// @notice transfer() enforces exact balance deltas, preserves totalSupply and third-party balances.
rule rule_transfer_integrity(env e, address to, uint256 amount, address other) {
    require e.msg.sender != 0;
    require other != e.msg.sender && other != to;
    requireInvariant inv_solvency_sumOfBalancesEqualsTotalSupply();

    uint256 fromBefore = balanceOf(e.msg.sender);
    uint256 toBefore = balanceOf(to);
    uint256 otherBefore = balanceOf(other);
    uint256 supplyBefore = totalSupply();

    transfer@withrevert(e, to, amount);
    bool reverted = lastReverted;

    assert (paused() || to == 0 || fromBefore < amount) => reverted,
        "transfer must revert when paused, zero recipient, or insufficient balance";
    assert !reverted => (
        totalSupply() == supplyBefore &&
        balanceOf(other) == otherBefore &&
        (e.msg.sender == to
            ? balanceOf(e.msg.sender) == fromBefore
            : (to_mathint(balanceOf(e.msg.sender)) == to_mathint(fromBefore) - to_mathint(amount) &&
               to_mathint(balanceOf(to)) == to_mathint(toBefore) + to_mathint(amount)))
    ), "transfer balance accounting mismatch";
}

/// @notice transferFrom() enforces allowance spending (with infinite allowance preservation) and exact balance deltas.
rule rule_transferFrom_integrity(env e, address from, address to, uint256 amount, address other) {
    require other != from && other != to;
    requireInvariant inv_solvency_sumOfBalancesEqualsTotalSupply();

    uint256 fromBefore = balanceOf(from);
    uint256 toBefore = balanceOf(to);
    uint256 otherBefore = balanceOf(other);
    uint256 allowBefore = allowance(from, e.msg.sender);
    uint256 supplyBefore = totalSupply();

    transferFrom@withrevert(e, from, to, amount);
    bool reverted = lastReverted;

    assert (paused() || from == 0 || to == 0 || allowBefore < amount || fromBefore < amount) => reverted,
        "transferFrom must revert on paused, zero addr, insufficient allowance or balance";
    assert !reverted => (
        totalSupply() == supplyBefore &&
        balanceOf(other) == otherBefore &&
        (from == to
            ? balanceOf(from) == fromBefore
            : (to_mathint(balanceOf(from)) == to_mathint(fromBefore) - to_mathint(amount) &&
               to_mathint(balanceOf(to)) == to_mathint(toBefore) + to_mathint(amount))) &&
        (allowBefore == max_uint256
            ? allowance(from, e.msg.sender) == max_uint256
            : to_mathint(allowance(from, e.msg.sender)) == to_mathint(allowBefore) - to_mathint(amount))
    ), "transferFrom balance or allowance accounting mismatch";
}

/// @notice approve() updates only the targeted allowance and rejects zero spender.
rule rule_approve_integrity(env e, address spender, uint256 value, address otherOwner, address otherSpender) {
    require e.msg.sender != 0;
    require otherOwner != e.msg.sender || otherSpender != spender;

    uint256 otherAllowBefore = allowance(otherOwner, otherSpender);
    uint256 supplyBefore = totalSupply();

    approve@withrevert(e, spender, value);
    bool reverted = lastReverted;

    assert (spender == 0) => reverted, "approve must revert for zero spender";
    assert !reverted => (
        allowance(e.msg.sender, spender) == value &&
        allowance(otherOwner, otherSpender) == otherAllowBefore &&
        totalSupply() == supplyBefore
    ), "approve state mismatch";
}

// ============================================================================
// Supply Conservation & Bridge-Only Mint/Burn Rules
// ============================================================================

/// @notice Only initialize, OFT send (burn), and OFT lzReceive (mint) can modify totalSupply().
rule rule_onlyBridgeOrInitChangesTotalSupply(env e, method f, calldataarg args)
    filtered { f -> isMutatingExternal(f) }
{
    require e.msg.sender != currentContract;
    requireInvariant inv_solvency_sumOfBalancesEqualsTotalSupply();
    uint256 supplyBefore = totalSupply();

    f(e, args);

    uint256 supplyAfter = totalSupply();
    assert supplyAfter > supplyBefore => (
        f.selector == sig:initialize(string,string,address,uint256).selector ||
        (f.selector == sig:lzReceive(IrysOFTHarness.Origin,bytes32,bytes,address,bytes).selector &&
            e.msg.sender == endpoint())
    ), "unauthorized totalSupply increase";

    assert supplyAfter < supplyBefore => (
        f.selector == sig:send(IrysOFTHarness.SendParam,IrysOFTHarness.MessagingFee,address).selector
    ), "unauthorized totalSupply decrease";
}

/// @notice PreCrime lzReceiveAndRevert() MUST always revert so simulated mints never persist.
rule rule_lzReceiveAndRevert_alwaysReverts(env e, IrysOFTHarness.InboundPacket[] packets) {
    lzReceiveAndRevert@withrevert(e, packets);
    assert lastReverted, "lzReceiveAndRevert must always revert";
}

/// @notice PreCrime lzReceiveSimulate() cannot be called externally by any address other than self.
rule rule_lzReceiveSimulate_onlySelf(
    env e,
    IrysOFTHarness.Origin origin,
    bytes32 guid,
    bytes message,
    address executor,
    bytes extraData
) {
    require e.msg.sender != currentContract;
    lzReceiveSimulate@withrevert(e, origin, guid, message, executor, extraData);
    assert lastReverted, "lzReceiveSimulate must revert when caller != address(this)";
}

// ============================================================================
// LayerZero OFT Cross-Chain Semantics
// ============================================================================

/// @notice Dust removal and LD<->SD conversions preserve exact precision bounds and roundtrips.
rule rule_oftDecimalConversionIntegrity(uint256 amountLD, uint64 amountSD) {
    requireInvariant inv_oftConstants();
    uint256 rate = decimalConversionRate();
    assert rate == 1000000000000;

    uint256 cleaned = harness_removeDust(amountLD);
    assert cleaned <= amountLD;
    assert to_mathint(amountLD) - to_mathint(cleaned) < to_mathint(rate);
    assert cleaned % rate == 0;
    assert harness_removeDust(cleaned) == cleaned;

    // SD -> LD -> SD exact roundtrip for all uint64
    uint256 ldFromSD = harness_toLD(amountSD);
    assert to_mathint(ldFromSD) == to_mathint(amountSD) * to_mathint(rate);
    assert harness_toSD(ldFromSD) == amountSD;

    // LD -> SD -> LD equals removeDust whenever amountLD fits in uint64 shared decimals
    uint64 sd = harness_toSD@withrevert(amountLD);
    bool sdReverted = lastReverted;
    assert (amountLD / rate > max_uint64) <=> sdReverted, "toSD must revert iff SD overflows uint64";
    assert !sdReverted => (harness_toLD(sd) == cleaned), "toLD(toSD(x)) must equal removeDust(x)";
}

/// @notice OFT send() burns dust-cleaned amount from caller, decrements totalSupply, and dispatches to endpoint.
rule rule_oftSend_integrity(
    env e,
    IrysOFTHarness.SendParam sendParam,
    IrysOFTHarness.MessagingFee fee,
    address refundAddress,
    address other
) {
    require e.msg.sender != 0;
    require other != e.msg.sender;
    requireInvariant inv_oftConstants();
    requireInvariant inv_solvency_sumOfBalancesEqualsTotalSupply();

    uint256 senderBalBefore = balanceOf(e.msg.sender);
    uint256 otherBalBefore = balanceOf(other);
    uint256 supplyBefore = totalSupply();
    uint256 sendCountBefore = ep.sendCount();
    uint256 cleaned = harness_removeDust(sendParam.amountLD);
    bytes32 dstPeer = peers(sendParam.dstEid);

    IrysOFTHarness.MessagingReceipt msgReceipt;
    IrysOFTHarness.OFTReceipt oftReceipt;
    msgReceipt, oftReceipt = send@withrevert(e, sendParam, fee, refundAddress);
    bool reverted = lastReverted;

    assert (
        paused() ||
        dstPeer == to_bytes32(0) ||
        cleaned < sendParam.minAmountLD ||
        e.msg.value != fee.nativeFee ||
        senderBalBefore < cleaned ||
        cleaned / decimalConversionRate() > max_uint64
    ) => reverted, "send must revert on pause, missing peer, slippage, wrong native fee, insufficient balance, or SD overflow";

    assert !reverted => (
        oftReceipt.amountSentLD == cleaned &&
        oftReceipt.amountReceivedLD == cleaned &&
        to_mathint(balanceOf(e.msg.sender)) == to_mathint(senderBalBefore) - to_mathint(cleaned) &&
        to_mathint(totalSupply()) == to_mathint(supplyBefore) - to_mathint(cleaned) &&
        balanceOf(other) == otherBalBefore &&
        to_mathint(ep.sendCount()) == to_mathint(sendCountBefore) + 1
    ), "send accounting mismatch";
}

/// @notice OFT lzReceive() enforces endpoint + trusted peer + not paused, mints exact LD amount, and redirects address(0) to 0xdead.
rule rule_oftLzReceive_integrity(
    env e,
    IrysOFTHarness.Origin origin,
    bytes32 guid,
    bytes message,
    address executor,
    bytes extraData,
    address other
) {
    require message.length >= 40;
    requireInvariant inv_oftConstants();
    requireInvariant inv_solvency_sumOfBalancesEqualsTotalSupply();
    requireInvariant inv_zeroAddressBalanceIsZero();

    address rawTo = harness_decodeSendTo(message);
    address actualTo = rawTo == 0 ? 0x000000000000000000000000000000000000dEaD : rawTo;
    uint64 amtSD = harness_decodeAmountSD(message);
    uint256 amtLD = harness_toLD(amtSD);
    bool composed = harness_isComposed(message);

    require other != actualTo;

    uint256 toBalBefore = balanceOf(actualTo);
    uint256 otherBalBefore = balanceOf(other);
    uint256 supplyBefore = totalSupply();
    uint256 composeCountBefore = ep.composeCount();
    bytes32 trustedPeer = peers(origin.srcEid);

    lzReceive@withrevert(e, origin, guid, message, executor, extraData);
    bool reverted = lastReverted;

    assert (
        e.msg.sender != endpoint() ||
        trustedPeer == to_bytes32(0) ||
        trustedPeer != origin.sender ||
        paused()
    ) => reverted, "lzReceive must revert for unauthorized caller, untrusted peer, or paused state";

    assert !reverted => (
        to_mathint(balanceOf(actualTo)) == to_mathint(toBalBefore) + to_mathint(amtLD) &&
        to_mathint(totalSupply()) == to_mathint(supplyBefore) + to_mathint(amtLD) &&
        balanceOf(other) == otherBalBefore &&
        balanceOf(0) == 0 &&
        (composed
            ? (to_mathint(ep.composeCount()) == to_mathint(composeCountBefore) + 1 && ep.lastComposeTo() == rawTo)
            : ep.composeCount() == composeCountBefore)
    ), "lzReceive accounting mismatch";
}

// ============================================================================
// Access Control Rules
// ============================================================================

/// @notice Every owner-only administrative function reverts when called by a non-owner.
rule rule_ownerOnlyFunctions_revertForNonOwner(
    env e,
    address addr,
    uint32 eid,
    bytes32 peer,
    IrysOFTHarness.EnforcedOptionParam[] enforcedOpts
) {
    require e.msg.sender != owner();
    storage init = lastStorage;

    pause@withrevert(e);
    assert lastReverted, "pause must be owner-only";

    unpause@withrevert(e) at init;
    assert lastReverted, "unpause must be owner-only";

    transferOwnership@withrevert(e, addr) at init;
    assert lastReverted, "transferOwnership must be owner-only";

    cancelOwnershipTransfer@withrevert(e) at init;
    assert lastReverted, "cancelOwnershipTransfer must be owner-only";

    renounceOwnership@withrevert(e) at init;
    assert lastReverted, "renounceOwnership must revert";

    setPeer@withrevert(e, eid, peer) at init;
    assert lastReverted, "setPeer must be owner-only";

    setDelegate@withrevert(e, addr) at init;
    assert lastReverted, "setDelegate must be owner-only";

    setMsgInspector@withrevert(e, addr) at init;
    assert lastReverted, "setMsgInspector must be owner-only";

    setPreCrime@withrevert(e, addr) at init;
    assert lastReverted, "setPreCrime must be owner-only";

    setEnforcedOptions@withrevert(e, enforcedOpts) at init;
    assert lastReverted, "setEnforcedOptions must be owner-only";
}
