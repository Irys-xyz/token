/*
 * Formal Verification Specification for contracts/IrysNativeOFTAdapterV2.sol (Hyperlane V2 Lockbox)
 *
 * Verifies:
 *  - Native solvency invariant: balance >= totalEscrowed + totalClaimable across all calls
 *  - Claim-queue accounting: !shutdown => sum(claimable[u]) == totalClaimable
 *  - Emergency active implies paused; shutdown zeroes accounting and is permanently monotonic
 *  - Hyperlane transferRemote() CEI escrow conservation, fee check, zero-recipient/amount/pause/shutdown guards
 *  - Hyperlane handle() onlyMailbox + enrolled router + escrow conservation + pull-claim fallback
 *  - Claim, claimTo, sweepSurplus, 2-day emergencyWithdraw, cancelEmergency pause restoration,
 *    initializeV2 single-use owner guard, two-step ownership, and admin access control
 */

using HyperlaneMailboxMock as mb;

methods {
    function totalEscrowed() external returns (uint256) envfree;
    function totalClaimable() external returns (uint256) envfree;
    function claimable(address) external returns (uint256) envfree;
    function totalObligations() external returns (uint256) envfree;
    function lockedBalance() external returns (uint256) envfree;
    function backingBalance() external returns (uint256) envfree;
    function isFullyBacked() external returns (bool) envfree;
    function surplusBalance() external returns (uint256) envfree;
    function emergencyUnlockTime() external returns (uint256) envfree;
    function emergencyTimelockDuration() external returns (uint256) envfree;
    function isEmergencyActive() external returns (bool) envfree;
    function shutdown() external returns (bool) envfree;
    function paused() external returns (bool) envfree;
    function owner() external returns (address) envfree;
    function pendingOwner() external returns (address) envfree;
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

    function _.proxiableUUID() external => NONDET;
}

// ============================================================================
// Ghosts & Hooks (claimable mapping)
// ============================================================================

ghost mathint sumClaimable {
    init_state axiom sumClaimable == 0;
}

hook Sstore claimable[KEY address user] uint256 newVal (uint256 oldVal) {
    sumClaimable = sumClaimable + newVal - oldVal;
}

hook Sload uint256 val claimable[KEY address user] {
    require to_mathint(val) <= sumClaimable;
}

definition isHarnessView(method f) returns bool =
    f.selector == sig:harness_initializedVersion().selector ||
    f.selector == sig:harness_decodeRecipientAddr(bytes).selector ||
    f.selector == sig:harness_decodeAmount(bytes).selector ||
    f.selector == sig:harness_bytes32ToAddress(bytes32).selector;

definition isExcludedFromGeneric(method f) returns bool =
    isHarnessView(f) ||
    f.selector == sig:upgradeToAndCall(address,bytes).selector ||
    f.selector == sig:renounceOwnership().selector;

definition isShutdownBlockedMutator(method f) returns bool =
    f.selector == sig:transferRemote(uint32,bytes32,uint256).selector ||
    f.selector == sig:transferRemote(uint32,bytes32,uint256,bytes,address).selector ||
    f.selector == sig:handle(uint32,bytes32,bytes).selector ||
    f.selector == sig:seedEscrow().selector ||
    f.selector == sig:pause().selector ||
    f.selector == sig:unpause().selector ||
    f.selector == sig:claim().selector ||
    f.selector == sig:claimFor(address).selector ||
    f.selector == sig:claimTo(address).selector ||
    f.selector == sig:initiateEmergencyWithdrawal().selector ||
    f.selector == sig:cancelEmergencyWithdrawal().selector;

// ============================================================================
// Core Solvency & Accounting Invariants
// ============================================================================

/// @notice Core solvency invariant: contract native balance always covers totalEscrowed + totalClaimable.
invariant inv_fullyBacked()
    to_mathint(nativeBalances[currentContract]) >= to_mathint(totalEscrowed()) + to_mathint(totalClaimable())
    filtered { f -> !isExcludedFromGeneric(f) }
    {
        preserved with (env e) {
            require e.msg.sender != currentContract;
            require mailbox() == mb;
            require mb != currentContract;
        }
    }

/// @notice Before shutdown, totalClaimable() equals exact sum of individual claimable[user] entries.
invariant inv_sumClaimableEqualsTotalBeforeShutdown()
    !shutdown() => sumClaimable == to_mathint(totalClaimable())
    filtered { f -> !isExcludedFromGeneric(f) }
    {
        preserved with (env e) {
            require e.msg.sender != currentContract;
            require mailbox() == mb;
            require mb != currentContract;
            requireInvariant inv_fullyBacked();
        }
    }

/// @notice Active emergency withdrawal always implies paused().
invariant inv_emergencyActiveImpliesPaused()
    emergencyUnlockTime() != 0 => paused()
    filtered { f -> !isExcludedFromGeneric(f) }
    {
        preserved with (env e) {
            require e.msg.sender != currentContract;
        }
    }

/// @notice Once shutdown is latched, all escrow/claimable/emergency accounting is zeroed.
invariant inv_shutdownZeroesAccounting()
    shutdown() => (totalEscrowed() == 0 && totalClaimable() == 0 && emergencyUnlockTime() == 0)
    filtered { f -> !isExcludedFromGeneric(f) }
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
        f -> !isExcludedFromGeneric(f) &&
             f.selector != sig:initializeV2(address,address,uint32[],bytes32[],uint256[]).selector
    }

// ============================================================================
// Shutdown Permanence & Lockout Rules
// ============================================================================

/// @notice Shutdown is a permanent one-way latch across all callable non-upgrade functions.
rule rule_shutdownIsMonotonic(env e, method f, calldataarg args)
    filtered { f -> !f.isView && !isExcludedFromGeneric(f) && !isShutdownBlockedMutator(f) }
{
    require shutdown();
    require e.msg.sender != currentContract;

    f(e, args);

    assert shutdown(), "shutdown must never transition from true to false";
}

/// @notice Once shutdown is true, every mutating bridge, claim, escrow, pause, and emergency entrypoint reverts.
rule rule_shutdownBlocksMutatingOperations(
    env e,
    address recipient,
    uint32 domain,
    bytes32 b32,
    uint256 amount,
    bytes message,
    bytes hookMetadata,
    address customHook
) {
    require shutdown();
    storage init = lastStorage;

    pause@withrevert(e);
    assert lastReverted, "pause must revert after shutdown";

    unpause@withrevert(e) at init;
    assert lastReverted, "unpause must revert after shutdown";

    seedEscrow@withrevert(e) at init;
    assert lastReverted, "seedEscrow must revert after shutdown";

    claim@withrevert(e) at init;
    assert lastReverted, "claim must revert after shutdown";

    claimFor@withrevert(e, recipient) at init;
    assert lastReverted, "claimFor must revert after shutdown";

    claimTo@withrevert(e, recipient) at init;
    assert lastReverted, "claimTo must revert after shutdown";

    initiateEmergencyWithdrawal@withrevert(e) at init;
    assert lastReverted, "initiateEmergencyWithdrawal must revert after shutdown";

    cancelEmergencyWithdrawal@withrevert(e) at init;
    assert lastReverted, "cancelEmergencyWithdrawal must revert after shutdown";

    transferRemote@withrevert(e, domain, b32, amount) at init;
    assert lastReverted, "transferRemote must revert after shutdown";

    transferRemote@withrevert(e, domain, b32, amount, hookMetadata, customHook) at init;
    assert lastReverted, "5-arg transferRemote must revert after shutdown";

    handle@withrevert(e, domain, b32, message) at init;
    assert lastReverted, "handle must revert after shutdown";
}

// ============================================================================
// Hyperlane Native Bridging Rules
// ============================================================================

/// @notice transferRemote() enforces shutdown, pause, non-zero recipient/amount, enrolled router,
///         and msg.value >= amount + fee; on success increments totalEscrowed by exact amount and preserves backing.
rule rule_transferRemote_conservesEscrow(
    env e,
    uint32 destination,
    bytes32 recipient,
    uint256 amount
) {
    require e.msg.sender != currentContract;
    require mailbox() == mb && mb != currentContract;
    requireInvariant inv_fullyBacked();

    uint256 escrowedBefore = totalEscrowed();
    uint256 claimableBefore = totalClaimable();
    uint256 dispatchBefore = mb.dispatchCount();
    bytes32 dstRouter = routers(destination);
    uint256 fee = mb.quotedFee();
    address recipientAddr = harness_bytes32ToAddress(recipient);

    transferRemote@withrevert(e, destination, recipient, amount);
    bool reverted = lastReverted;

    assert (
        shutdown() ||
        paused() ||
        recipient == to_bytes32(0) ||
        recipientAddr == 0 ||
        amount == 0 ||
        dstRouter == to_bytes32(0) ||
        to_mathint(e.msg.value) < to_mathint(amount) + to_mathint(fee)
    ) => reverted, "transferRemote must revert on shutdown, pause, zero recipient/amount, missing router, or insufficient msg.value";

    assert !reverted => (
        to_mathint(totalEscrowed()) == to_mathint(escrowedBefore) + to_mathint(amount) &&
        totalClaimable() == claimableBefore &&
        to_mathint(nativeBalances[currentContract]) >= to_mathint(totalEscrowed()) + to_mathint(totalClaimable()) &&
        to_mathint(mb.dispatchCount()) == to_mathint(dispatchBefore) + 1
    ), "transferRemote escrow/backing conservation violated";
}

/// @notice 5-arg transferRemote() enforces the same shutdown, pause, recipient/amount, router, hook override,
///         and msg.value guards; on success increments totalEscrowed by exact amount and preserves backing.
rule rule_transferRemote5_conservesEscrow(
    env e,
    uint32 destination,
    bytes32 recipient,
    uint256 amount,
    bytes hookMetadata,
    address customHook
) {
    require e.msg.sender != currentContract;
    require mailbox() == mb && mb != currentContract;
    requireInvariant inv_fullyBacked();

    uint256 escrowedBefore = totalEscrowed();
    uint256 claimableBefore = totalClaimable();
    uint256 dispatchBefore = mb.dispatchCount();
    bytes32 dstRouter = routers(destination);
    uint256 fee = mb.quotedFee();
    address configuredHook = hook();
    address recipientAddr = harness_bytes32ToAddress(recipient);

    transferRemote@withrevert(e, destination, recipient, amount, hookMetadata, customHook);
    bool reverted = lastReverted;

    assert (
        shutdown() ||
        paused() ||
        recipient == to_bytes32(0) ||
        recipientAddr == 0 ||
        amount == 0 ||
        dstRouter == to_bytes32(0) ||
        to_mathint(e.msg.value) < to_mathint(amount) + to_mathint(fee) ||
        (configuredHook != 0 && customHook != 0 && customHook != configuredHook)
    ) => reverted, "5-arg transferRemote must revert on shutdown, pause, hook override, invalid args, or insufficient msg.value";

    assert !reverted => (
        to_mathint(totalEscrowed()) == to_mathint(escrowedBefore) + to_mathint(amount) &&
        totalClaimable() == claimableBefore &&
        to_mathint(nativeBalances[currentContract]) >= to_mathint(totalEscrowed()) + to_mathint(totalClaimable()) &&
        to_mathint(mb.dispatchCount()) == to_mathint(dispatchBefore) + 1
    ), "5-arg transferRemote escrow/backing conservation violated";
}

/// @notice handle() enforces onlyMailbox, configured ISM, enrolled router, shutdown/pause/length/escrow bounds;
///         on success decrements totalEscrowed by amount and either pays recipient directly or queues to claimable.
rule rule_handle_conservesObligations(
    env e,
    uint32 origin,
    bytes32 sender,
    bytes message
) {
    require mailbox() == mb && mb != currentContract;
    requireInvariant inv_fullyBacked();
    requireInvariant inv_sumClaimableEqualsTotalBeforeShutdown();

    if (message.length < 64) {
        handle@withrevert(e, origin, sender, message);
        assert lastReverted, "handle must revert on short TokenMessage";
    } else {
        address recipientAddr = harness_decodeRecipientAddr(message);
        uint256 amt = harness_decodeAmount(message);
        require recipientAddr != currentContract && recipientAddr != mb;

        uint256 escrowedBefore = totalEscrowed();
        uint256 totalClaimBefore = totalClaimable();
        uint256 userClaimBefore = claimable(recipientAddr);
        uint256 recipientBalBefore = nativeBalances[recipientAddr];
        bytes32 enrolledRouter = routers(origin);
        address ism = interchainSecurityModule();

        handle@withrevert(e, origin, sender, message);
        bool reverted = lastReverted;

        assert (
            e.msg.sender != mailbox() ||
            ism == 0 ||
            enrolledRouter == to_bytes32(0) ||
            enrolledRouter != sender ||
            shutdown() ||
            paused() ||
            recipientAddr == 0 ||
            amt == 0 ||
            escrowedBefore < amt
        ) => reverted, "handle must revert on unauthorized caller/router, unset ISM, shutdown, pause, zero args, or insufficient escrow";

        assert !reverted => (
            to_mathint(totalEscrowed()) == to_mathint(escrowedBefore) - to_mathint(amt) &&
            (
                (totalClaimable() == totalClaimBefore &&
                 claimable(recipientAddr) == userClaimBefore &&
                 to_mathint(nativeBalances[recipientAddr]) == to_mathint(recipientBalBefore) + to_mathint(amt)) ||
                (to_mathint(totalClaimable()) == to_mathint(totalClaimBefore) + to_mathint(amt) &&
                 to_mathint(claimable(recipientAddr)) == to_mathint(userClaimBefore) + to_mathint(amt) &&
                 nativeBalances[recipientAddr] == recipientBalBefore)
            ) &&
            to_mathint(nativeBalances[currentContract]) >= to_mathint(totalEscrowed()) + to_mathint(totalClaimable())
        ), "handle obligation conservation violated";
    }
}

// ============================================================================
// Claim, Surplus, Emergency & Admin Rules
// ============================================================================

/// @notice claim() and claimTo() zero claimable[sender], decrement totalClaimable, and transfer exact funds.
rule rule_claimConservesAccounting(env e) {
    require e.msg.sender != currentContract;
    requireInvariant inv_fullyBacked();
    requireInvariant inv_sumClaimableEqualsTotalBeforeShutdown();

    uint256 owed = claimable(e.msg.sender);
    uint256 totalBefore = totalClaimable();
    uint256 escrowedBefore = totalEscrowed();
    uint256 senderBalBefore = nativeBalances[e.msg.sender];

    claim(e);

    assert claimable(e.msg.sender) == 0;
    assert to_mathint(totalClaimable()) == to_mathint(totalBefore) - to_mathint(owed);
    assert totalEscrowed() == escrowedBefore;
    assert to_mathint(nativeBalances[e.msg.sender]) == to_mathint(senderBalBefore) + to_mathint(owed);
}

/// @notice sweepSurplus() cannot withdraw escrowed or claimable obligations.
rule rule_sweepSurplusConservesObligations(env e, uint256 amount) {
    require owner() != currentContract;
    requireInvariant inv_fullyBacked();

    uint256 escrowedBefore = totalEscrowed();
    uint256 claimableBefore = totalClaimable();
    uint256 surplusBefore = surplusBalance();

    sweepSurplus@withrevert(e, amount);
    bool reverted = lastReverted;

    assert (e.msg.sender != owner() || amount > surplusBefore) => reverted;
    assert !reverted => (
        totalEscrowed() == escrowedBefore &&
        totalClaimable() == claimableBefore &&
        to_mathint(nativeBalances[currentContract]) >= to_mathint(totalEscrowed()) + to_mathint(totalClaimable())
    );
}

/// @notice emergencyWithdraw() strictly enforces active emergency + 2-day timelock + owner payout + permanent shutdown.
rule rule_emergencyWithdrawEnforcesTimelockAndDrainsToOwner(env e) {
    require e.msg.sender != currentContract;
    require owner() != currentContract;

    uint256 unlockBefore = emergencyUnlockTime();
    uint256 balBefore = nativeBalances[currentContract];
    uint256 ownerBalBefore = nativeBalances[owner()];

    emergencyWithdraw@withrevert(e);
    bool reverted = lastReverted;

    assert (unlockBefore == 0 || e.block.timestamp < unlockBefore || e.msg.sender != owner()) => reverted;
    assert !reverted => (
        shutdown() &&
        totalEscrowed() == 0 &&
        totalClaimable() == 0 &&
        emergencyUnlockTime() == 0 &&
        nativeBalances[currentContract] == 0 &&
        to_mathint(nativeBalances[owner()]) == to_mathint(ownerBalBefore) + to_mathint(balBefore)
    );
}

/// @notice unpause() is blocked while an emergency withdrawal is active.
rule rule_unpauseBlockedDuringEmergency(env e) {
    require emergencyUnlockTime() != 0;
    unpause@withrevert(e);
    assert lastReverted, "unpause must revert while emergency is active";
}

/// @notice Initiating then canceling an emergency restores the exact prior pause state.
rule rule_cancelEmergencyRestoresPriorPauseState(env e1, env e2) {
    require e1.msg.sender == owner() && e2.msg.sender == owner();
    require !shutdown();
    require emergencyUnlockTime() == 0;

    bool pausedBefore = paused();
    initiateEmergencyWithdrawal(e1);
    assert paused();
    assert emergencyUnlockTime() != 0;

    cancelEmergencyWithdrawal(e2);
    assert emergencyUnlockTime() == 0;
    assert paused() == pausedBefore;
}

/// @notice initializeV2 reverts for non-owner, zero ISM, or re-invocation.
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

    if (e1.msg.sender != owner()) {
        initializeV2@withrevert(e1, _hook, _ism, _domains, _routers, _gasLimits);
        assert lastReverted, "initializeV2 must revert for non-owner";
    }

    initializeV2@withrevert(e1, _hook, 0, _domains, _routers, _gasLimits) at init;
    assert lastReverted, "initializeV2 must revert on zero ISM";

    initializeV2(e1, _hook, _ism, _domains, _routers, _gasLimits) at init;
    assert harness_initializedVersion() == 2;
    assert interchainSecurityModule() == _ism;

    initializeV2@withrevert(e2, _hook, _ism, _domains, _routers, _gasLimits);
    assert lastReverted, "initializeV2 cannot be called twice";
}

/// @notice renounceOwnership always reverts even for owner.
rule rule_renounceOwnershipAlwaysReverts(env e) {
    renounceOwnership@withrevert(e);
    assert lastReverted, "renounceOwnership must always revert";
}

/// @notice Non-owner cannot call any privileged admin entrypoint.
rule rule_onlyOwnerAdminFunctions(
    env e,
    address addr,
    uint32 domain,
    bytes32 router,
    uint256 gasLimit,
    uint256 amt
) {
    require e.msg.sender != owner();
    storage init = lastStorage;

    pause@withrevert(e);
    assert lastReverted;

    unpause@withrevert(e) at init;
    assert lastReverted;

    seedEscrow@withrevert(e) at init;
    assert lastReverted;

    sweepSurplus@withrevert(e, amt) at init;
    assert lastReverted;

    initiateEmergencyWithdrawal@withrevert(e) at init;
    assert lastReverted;

    cancelEmergencyWithdrawal@withrevert(e) at init;
    assert lastReverted;

    emergencyWithdraw@withrevert(e) at init;
    assert lastReverted;

    transferOwnership@withrevert(e, addr) at init;
    assert lastReverted;

    cancelOwnershipTransfer@withrevert(e) at init;
    assert lastReverted;

    setHook@withrevert(e, addr) at init;
    assert lastReverted;

    setInterchainSecurityModule@withrevert(e, addr) at init;
    assert lastReverted;

    enrollRemoteRouter@withrevert(e, domain, router) at init;
    assert lastReverted;

    unenrollRemoteRouter@withrevert(e, domain) at init;
    assert lastReverted;

    setDestinationGas@withrevert(e, domain, gasLimit) at init;
    assert lastReverted;
}
