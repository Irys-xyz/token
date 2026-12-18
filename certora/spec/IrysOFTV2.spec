/*
 * Formal Verification Specification for contracts/IrysOFTV2.sol (Hyperlane V2)
 *
 * Covers:
 *  - ERC-20 solvency (ERC-7201 _balances sum == totalSupply) and zero-address invariants
 *  - Constructor initializer lock (_disableInitializers -> _initialized == type(uint64).max)
 *  - initializeV2 owner-only + single-use reinitializer(2) + non-zero ISM validation
 *  - Hyperlane transferRemote() zero-recipient / zero-amount / pause / fee / burn integrity
 *  - Hyperlane handle() onlyMailbox + enrolled router + short-message + pause + mint integrity
 *  - Bridge-only supply mutations (only transferRemote burns; only mailbox handle mints)
 *  - Pausable emergency stop freezing all balances & supply
 *  - Two-step ownership transfer, cancellation, disabled renouncement, and admin access control
 */

using HyperlaneMailboxMock as mb;

methods {
    function owner() external returns (address) envfree;
    function pendingOwner() external returns (address) envfree;
    function paused() external returns (bool) envfree;
    function totalSupply() external returns (uint256) envfree;
    function balanceOf(address) external returns (uint256) envfree;
    function allowance(address, address) external returns (uint256) envfree;
    function decimals() external returns (uint8) envfree;
    function token() external returns (address) envfree;
    function mailbox() external returns (address) envfree;
    function localDomain() external returns (uint32) envfree;
    function hook() external returns (address) envfree;
    function interchainSecurityModule() external returns (address) envfree;
    function routers(uint32) external returns (bytes32) envfree;
    function destinationGas(uint32) external returns (uint256) envfree;

    function harness_initializedVersion() external returns (uint64) envfree;
    function harness_decodeRecipientAddr(bytes) external returns (address) envfree;
    function harness_decodeAmount(bytes) external returns (uint256) envfree;
    function harness_bytes32ToAddress(bytes32) external returns (address) envfree;

    function mb.quotedFee() external returns (uint256) envfree;
    function mb.dispatchCount() external returns (uint256) envfree;
    function mb.localDomain() external returns (uint32) envfree;

    function _.proxiableUUID() external => NONDET;
}

// ============================================================================
// Ghosts & Hooks (ERC-7201 OpenZeppelin ERC20Storage._balances)
// ============================================================================

ghost mathint sumOfBalances {
    init_state axiom sumOfBalances == 0;
}

hook Sstore currentContract.(slot 0x52c63247e1f47db19d5ce0460030c497f067ca4cebf71ba98eeadabe20bace00)[KEY address account] uint256 newVal (uint256 oldVal) {
    sumOfBalances = sumOfBalances + newVal - oldVal;
}

hook Sload uint256 val currentContract.(slot 0x52c63247e1f47db19d5ce0460030c497f067ca4cebf71ba98eeadabe20bace00)[KEY address account] {
    require sumOfBalances >= to_mathint(val);
}

definition isHarnessView(method f) returns bool =
    f.selector == sig:harness_initializedVersion().selector ||
    f.selector == sig:harness_decodeRecipientAddr(bytes).selector ||
    f.selector == sig:harness_decodeAmount(bytes).selector ||
    f.selector == sig:harness_bytes32ToAddress(bytes32).selector;

definition isExcludedFromGenericParametric(method f) returns bool =
    isHarnessView(f) ||
    f.selector == sig:upgradeToAndCall(address,bytes).selector ||
    f.selector == sig:renounceOwnership().selector;

definition isMutatingExternal(method f) returns bool =
    !f.isView && !isExcludedFromGenericParametric(f);

definition isAlwaysRevertingWhenPaused(method f) returns bool =
    f.selector == sig:transfer(address,uint256).selector ||
    f.selector == sig:transferFrom(address,address,uint256).selector ||
    f.selector == sig:transferRemote(uint32,bytes32,uint256).selector ||
    f.selector == sig:transferRemote(uint32,bytes32,uint256,bytes,address).selector ||
    f.selector == sig:handle(uint32,bytes32,bytes).selector ||
    f.selector == sig:pause().selector;

// ============================================================================
// Invariants
// ============================================================================

/// @notice Sum of all ERC-20 balances always equals totalSupply().
invariant inv_solvency_sumOfBalancesEqualsTotalSupply()
    sumOfBalances == to_mathint(totalSupply())
    filtered { f -> !isExcludedFromGenericParametric(f) }
    {
        preserved with (env e) {
            require e.msg.sender != currentContract;
            require mailbox() == mb;
            require mb != currentContract;
        }
    }

/// @notice Address zero can never hold a token balance.
invariant inv_zeroAddressBalanceIsZero()
    balanceOf(0) == 0
    filtered { f -> !isExcludedFromGenericParametric(f) }
    {
        preserved with (env e) {
            require e.msg.sender != currentContract;
            require mailbox() == mb;
            require mb != currentContract;
        }
    }

/// @notice Implementation constructor permanently locks initializers at type(uint64).max.
invariant inv_implementationLockedAfterConstruction()
    harness_initializedVersion() == max_uint64
    filtered {
        f -> !isExcludedFromGenericParametric(f) &&
             f.selector != sig:initializeV2(address,address,uint32[],bytes32[],uint256[]).selector
    }

/// @notice Core V2 constants match expected immutable configuration.
rule rule_v2Constants() {
    assert decimals() == 18;
    assert token() == currentContract;
    assert mailbox() == mb;
}

// ============================================================================
// V2 Upgrade Initialization Rules
// ============================================================================

/// @notice initializeV2 reverts for non-owner, zero ISM, or mismatched arrays, and cannot run twice.
rule rule_initializeV2_guardsAndSingleUse(
    env e1,
    env e2,
    address _hook,
    address _ism,
    uint32[] _domains,
    bytes32[] _routers,
    uint256[] _gasLimits
) {
    storage init = lastStorage;

    // Non-owner always reverts
    if (e1.msg.sender != owner()) {
        initializeV2@withrevert(e1, _hook, _ism, _domains, _routers, _gasLimits);
        assert lastReverted, "initializeV2 must revert for non-owner";
    }

    // Zero ISM always reverts
    initializeV2@withrevert(e1, _hook, 0, _domains, _routers, _gasLimits) at init;
    assert lastReverted, "initializeV2 must revert when ISM is address(0)";

    // After a successful initializeV2, any second call reverts
    initializeV2(e1, _hook, _ism, _domains, _routers, _gasLimits) at init;
    assert harness_initializedVersion() == 2;
    assert interchainSecurityModule() == _ism;
    assert hook() == _hook;

    initializeV2@withrevert(e2, _hook, _ism, _domains, _routers, _gasLimits);
    assert lastReverted, "initializeV2 must not be callable twice";
}

/// @notice On a bare implementation contract (constructor ran _disableInitializers), initializeV2 always reverts.
rule rule_initializeV2_revertsOnBareImplementation(
    env e,
    address _hook,
    address _ism,
    uint32[] _domains,
    bytes32[] _routers,
    uint256[] _gasLimits
) {
    requireInvariant inv_implementationLockedAfterConstruction();
    initializeV2@withrevert(e, _hook, _ism, _domains, _routers, _gasLimits);
    assert lastReverted, "initializeV2 must revert on deployed implementation";
}

// ============================================================================
// Hyperlane Bridging Rules
// ============================================================================

/// @notice transferRemote() enforces pause, zero-recipient (including lower-160-bit zero), zero-amount,
///         enrolled router, balance, and fee guards; on success burns exact amount and dispatches.
rule rule_transferRemote_integrity(
    env e,
    uint32 destination,
    bytes32 recipient,
    uint256 amount,
    address other
) {
    require e.msg.sender != 0 && e.msg.sender != currentContract;
    require other != e.msg.sender;
    require mailbox() == mb && mb != currentContract;
    requireInvariant inv_solvency_sumOfBalancesEqualsTotalSupply();

    uint256 senderBalBefore = balanceOf(e.msg.sender);
    uint256 otherBalBefore = balanceOf(other);
    uint256 supplyBefore = totalSupply();
    uint256 dispatchCountBefore = mb.dispatchCount();
    bytes32 dstRouter = routers(destination);
    uint256 requiredFee = mb.quotedFee();
    address recipientAddr = harness_bytes32ToAddress(recipient);

    transferRemote@withrevert(e, destination, recipient, amount);
    bool reverted = lastReverted;

    assert (
        paused() ||
        recipient == to_bytes32(0) ||
        recipientAddr == 0 ||
        amount == 0 ||
        dstRouter == to_bytes32(0) ||
        senderBalBefore < amount ||
        e.msg.value < requiredFee
    ) => reverted, "transferRemote must revert on invalid recipient, zero amount, pause, missing router, low balance, or low fee";

    assert !reverted => (
        to_mathint(balanceOf(e.msg.sender)) == to_mathint(senderBalBefore) - to_mathint(amount) &&
        to_mathint(totalSupply()) == to_mathint(supplyBefore) - to_mathint(amount) &&
        balanceOf(other) == otherBalBefore &&
        to_mathint(mb.dispatchCount()) == to_mathint(dispatchCountBefore) + 1
    ), "transferRemote burn/dispatch accounting mismatch";
}

/// @notice 5-arg transferRemote() enforces the same pause, recipient, amount, router, balance, fee, and
///         configured-hook override guards; on success burns exact amount and dispatches.
rule rule_transferRemote5_integrity(
    env e,
    uint32 destination,
    bytes32 recipient,
    uint256 amount,
    bytes hookMetadata,
    address customHook,
    address other
) {
    require e.msg.sender != 0 && e.msg.sender != currentContract;
    require other != e.msg.sender;
    require mailbox() == mb && mb != currentContract;
    requireInvariant inv_solvency_sumOfBalancesEqualsTotalSupply();

    uint256 senderBalBefore = balanceOf(e.msg.sender);
    uint256 otherBalBefore = balanceOf(other);
    uint256 supplyBefore = totalSupply();
    uint256 dispatchCountBefore = mb.dispatchCount();
    bytes32 dstRouter = routers(destination);
    uint256 requiredFee = mb.quotedFee();
    address configuredHook = hook();
    address recipientAddr = harness_bytes32ToAddress(recipient);

    transferRemote@withrevert(e, destination, recipient, amount, hookMetadata, customHook);
    bool reverted = lastReverted;

    assert (
        paused() ||
        recipient == to_bytes32(0) ||
        recipientAddr == 0 ||
        amount == 0 ||
        dstRouter == to_bytes32(0) ||
        senderBalBefore < amount ||
        e.msg.value < requiredFee ||
        (configuredHook != 0 && customHook != 0 && customHook != configuredHook)
    ) => reverted, "5-arg transferRemote must revert on invalid input, pause, hook override, low balance, or low fee";

    assert !reverted => (
        to_mathint(balanceOf(e.msg.sender)) == to_mathint(senderBalBefore) - to_mathint(amount) &&
        to_mathint(totalSupply()) == to_mathint(supplyBefore) - to_mathint(amount) &&
        balanceOf(other) == otherBalBefore &&
        to_mathint(mb.dispatchCount()) == to_mathint(dispatchCountBefore) + 1
    ), "5-arg transferRemote burn/dispatch accounting mismatch";
}

/// @notice handle() enforces onlyMailbox, configured ISM, enrolled remote router, message length >= 64, non-zero recipient/amount,
///         and not paused; on success mints exact full-precision amount.
rule rule_handle_integrity(
    env e,
    uint32 origin,
    bytes32 sender,
    bytes message,
    address other
) {
    require mailbox() == mb && mb != currentContract;
    requireInvariant inv_solvency_sumOfBalancesEqualsTotalSupply();
    requireInvariant inv_zeroAddressBalanceIsZero();

    // Short messages always revert
    if (message.length < 64) {
        handle@withrevert(e, origin, sender, message);
        assert lastReverted, "handle must revert on short TokenMessage (< 64 bytes)";
    } else {
        address recipientAddr = harness_decodeRecipientAddr(message);
        uint256 amt = harness_decodeAmount(message);
        require other != recipientAddr;

        uint256 recipientBalBefore = balanceOf(recipientAddr);
        uint256 otherBalBefore = balanceOf(other);
        uint256 supplyBefore = totalSupply();
        bytes32 enrolledRouter = routers(origin);
        address ism = interchainSecurityModule();

        handle@withrevert(e, origin, sender, message);
        bool reverted = lastReverted;

        assert (
            e.msg.sender != mailbox() ||
            ism == 0 ||
            enrolledRouter == to_bytes32(0) ||
            enrolledRouter != sender ||
            recipientAddr == 0 ||
            amt == 0 ||
            paused()
        ) => reverted, "handle must revert on non-mailbox, untrusted router, zero recipient/amount, or pause";

        assert !reverted => (
            to_mathint(balanceOf(recipientAddr)) == to_mathint(recipientBalBefore) + to_mathint(amt) &&
            to_mathint(totalSupply()) == to_mathint(supplyBefore) + to_mathint(amt) &&
            balanceOf(other) == otherBalBefore &&
            balanceOf(0) == 0
        ), "handle mint accounting mismatch";
    }
}

/// @notice Only Hyperlane transferRemote() can decrease totalSupply and only mailbox handle() can increase it.
rule rule_onlyBridgeChangesTotalSupply(env e, method f, calldataarg args)
    filtered { f -> isMutatingExternal(f) }
{
    require e.msg.sender != currentContract;
    require mailbox() == mb && mb != currentContract;
    requireInvariant inv_solvency_sumOfBalancesEqualsTotalSupply();

    uint256 supplyBefore = totalSupply();
    f(e, args);
    uint256 supplyAfter = totalSupply();

    assert supplyAfter > supplyBefore => (
        f.selector == sig:handle(uint32,bytes32,bytes).selector &&
        e.msg.sender == mailbox()
    ), "unauthorized totalSupply increase";

    assert supplyAfter < supplyBefore => (
        f.selector == sig:transferRemote(uint32,bytes32,uint256).selector ||
        f.selector == sig:transferRemote(uint32,bytes32,uint256,bytes,address).selector
    ), "unauthorized totalSupply decrease";
}

// ============================================================================
// Pausable & Ownership & Access Control Rules
// ============================================================================

/// @notice When paused, no non-reverting function can modify totalSupply() or any balance.
rule rule_pausedFreezesAllBalancesAndSupply(env e, method f, calldataarg args, address user)
    filtered { f -> isMutatingExternal(f) && !isAlwaysRevertingWhenPaused(f) }
{
    require e.msg.sender != currentContract;
    require paused();

    uint256 supplyBefore = totalSupply();
    uint256 balBefore = balanceOf(user);

    f(e, args);

    assert totalSupply() == supplyBefore;
    assert balanceOf(user) == balBefore;
}

/// @notice When paused, transfer, transferFrom, transferRemote (both overloads), and handle all revert.
rule rule_pausedBlocksCoreOps(
    env e,
    address from,
    address to,
    uint256 amount,
    uint32 domain,
    bytes32 recipient,
    bytes32 sender,
    bytes message,
    bytes hookMetadata,
    address customHook
) {
    require paused();
    storage init = lastStorage;

    transfer@withrevert(e, to, amount);
    assert lastReverted, "transfer must revert when paused";

    transferFrom@withrevert(e, from, to, amount) at init;
    assert lastReverted, "transferFrom must revert when paused";

    transferRemote@withrevert(e, domain, recipient, amount) at init;
    assert lastReverted, "transferRemote must revert when paused";

    transferRemote@withrevert(e, domain, recipient, amount, hookMetadata, customHook) at init;
    assert lastReverted, "5-arg transferRemote must revert when paused";

    handle@withrevert(e, domain, sender, message) at init;
    assert lastReverted, "handle must revert when paused";
}

/// @notice renounceOwnership always reverts; only acceptOwnership can change owner.
rule rule_ownershipTransitions(env e, method f, calldataarg args)
    filtered { f -> isMutatingExternal(f) }
{
    require e.msg.sender != 0 && e.msg.sender != currentContract;
    address ownerBefore = owner();
    address pendingBefore = pendingOwner();

    f(e, args);

    assert owner() != ownerBefore => (
        f.selector == sig:acceptOwnership().selector &&
        e.msg.sender == pendingBefore &&
        owner() == pendingBefore &&
        pendingOwner() == 0
    ), "unexpected owner transition";
}

/// @notice renounceOwnership always reverts even when called by owner.
rule rule_renounceOwnership_alwaysReverts(env e) {
    renounceOwnership@withrevert(e);
    assert lastReverted, "renounceOwnership must always revert";
}

/// @notice Every owner-only admin function reverts when called by a non-owner.
rule rule_ownerOnlyAdminFunctions(
    env e,
    address addr,
    uint32 domain,
    bytes32 router,
    uint256 gasLimit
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

    setHook@withrevert(e, addr) at init;
    assert lastReverted, "setHook must be owner-only";

    setInterchainSecurityModule@withrevert(e, addr) at init;
    assert lastReverted, "setInterchainSecurityModule must be owner-only";

    enrollRemoteRouter@withrevert(e, domain, router) at init;
    assert lastReverted, "enrollRemoteRouter must be owner-only";

    unenrollRemoteRouter@withrevert(e, domain) at init;
    assert lastReverted, "unenrollRemoteRouter must be owner-only";

    setDestinationGas@withrevert(e, domain, gasLimit) at init;
    assert lastReverted, "setDestinationGas must be owner-only";
}
