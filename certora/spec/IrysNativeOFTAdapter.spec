// Formal Verification Specification for IrysNativeOFTAdapter
// Verifies solvency, claim-queue accounting, shutdown latch, emergency timelock,
// pause-state restoration, access control, and delegate rotation.

using CertoraEndpointMock as endpointMock;

methods {
    // Adapter view functions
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
    function peers(uint32) external returns (bytes32) envfree;
    function endpoint() external returns (address) envfree;
    function decimalConversionRate() external returns (uint256) envfree;
    function token() external returns (address) envfree;
    function approvalRequired() external returns (bool) envfree;

    // Endpoint mock view functions
    function endpointMock.delegates(address) external returns (address) envfree;
    function endpointMock.nativeFee() external returns (uint256) envfree;

    // Optional msgInspector hook on OFTCoreUpgradeable: pure/no-state summary
    function _.inspect(bytes, bytes) external => NONDET;
}

// ============ Ghosts & Hooks ============

ghost mathint sumClaimable {
    init_state axiom sumClaimable == 0;
}

hook Sstore claimable[KEY address user] uint256 newVal (uint256 oldVal) {
    sumClaimable = sumClaimable + newVal - oldVal;
}

hook Sload uint256 val claimable[KEY address user] {
    require to_mathint(val) <= sumClaimable;
}

// ============ Filters ============

// upgradeToAndCall executes arbitrary delegatecall bytecode by design (UUPS);
// its authorization is verified separately in rule upgradeOnlyByOwner.
definition isUpgradeCall(method f) returns bool =
    f.selector == sig:upgradeToAndCall(address,bytes).selector;

// Methods that revert unconditionally in standard execution:
// - renounceOwnership always reverts (proved in renounceOwnershipAlwaysReverts)
// - lzReceiveAndRevert always reverts by design (LayerZero PreCrime simulation)
// - lzReceiveSimulate only succeeds when called by address(this) during lzReceiveAndRevert
definition isAlwaysReverting(method f) returns bool =
    f.selector == sig:renounceOwnership().selector
    || f.selector == sig:lzReceiveAndRevert(IrysNativeOFTAdapter.InboundPacket[]).selector
    || f.selector == sig:lzReceiveSimulate(IrysNativeOFTAdapter.Origin,bytes32,bytes,address,bytes).selector;

definition isShutdownBlockedMutator(method f) returns bool =
    f.selector == sig:send(IrysNativeOFTAdapter.SendParam,IrysNativeOFTAdapter.MessagingFee,address).selector
    || f.selector == sig:seedEscrow().selector
    || f.selector == sig:pause().selector
    || f.selector == sig:unpause().selector
    || f.selector == sig:claim().selector
    || f.selector == sig:claimFor(address).selector
    || f.selector == sig:claimTo(address).selector
    || f.selector == sig:initiateEmergencyWithdrawal().selector
    || f.selector == sig:cancelEmergencyWithdrawal().selector
    || f.selector == sig:lzReceive(IrysNativeOFTAdapter.Origin,bytes32,bytes,address,bytes).selector;

// ============ Core Solvency & Accounting Invariants ============

/// @notice Core solvency invariant: contract native balance always covers all obligations.
invariant fullyBacked()
    to_mathint(nativeBalances[currentContract]) >= to_mathint(totalEscrowed()) + to_mathint(totalClaimable())
    filtered { f -> !isUpgradeCall(f) && !isAlwaysReverting(f) }
    {
        preserved with (env e) {
            require e.msg.sender != currentContract;
            require endpoint() == endpointMock;
            require endpointMock != currentContract;
        }
    }

/// @notice lockedBalance() and totalObligations() always equal totalEscrowed() + totalClaimable().
rule lockedMatchesObligations() {
    assert to_mathint(lockedBalance()) == to_mathint(totalEscrowed()) + to_mathint(totalClaimable());
    assert to_mathint(totalObligations()) == to_mathint(totalEscrowed()) + to_mathint(totalClaimable());
}

/// @notice surplusBalance() equals max(0, balance - obligations).
rule surplusExact() {
    uint256 bal = nativeBalances[currentContract];
    uint256 obligations = totalObligations();
    assert bal > obligations => to_mathint(surplusBalance()) == to_mathint(bal) - to_mathint(obligations);
    assert bal <= obligations => surplusBalance() == 0;
}

/// @notice Before shutdown, totalClaimable() equals the exact sum of all individual claimable[user] entries.
///         (After shutdown, emergencyWithdraw zeroes totalClaimable while stale mapping entries become unreachable.)
invariant sumClaimableEqualsTotalBeforeShutdown()
    !shutdown() => sumClaimable == to_mathint(totalClaimable())
    filtered { f -> !isUpgradeCall(f) && !isAlwaysReverting(f) }
    {
        preserved with (env e) {
            require e.msg.sender != currentContract;
            require endpoint() == endpointMock;
            require endpointMock != currentContract;
            requireInvariant fullyBacked();
        }
    }

/// @notice Active emergency withdrawal always implies the adapter is paused.
invariant emergencyActiveImpliesPaused()
    emergencyUnlockTime() != 0 => paused()
    filtered { f -> !isUpgradeCall(f) && !isAlwaysReverting(f) }
    {
        preserved with (env e) {
            require e.msg.sender != currentContract;
        }
    }

/// @notice Once shutdown is latched, all escrow/claimable/emergency accounting is zeroed.
invariant shutdownZeroesAccounting()
    shutdown() => (totalEscrowed() == 0 && totalClaimable() == 0 && emergencyUnlockTime() == 0)
    filtered { f -> !isUpgradeCall(f) && !isAlwaysReverting(f) }
    {
        preserved with (env e) {
            require e.msg.sender != currentContract;
            require endpoint() == endpointMock;
            require endpointMock != currentContract;
        }
    }

// ============ Shutdown Permanence & Lockout Rules ============

/// @notice Shutdown is a permanent one-way latch across all callable non-upgrade functions.
///         (Mutators blocked by shutdown are proved to revert in shutdownBlocksMutatingOperations.)
rule shutdownIsMonotonic(method f) filtered { f -> !isUpgradeCall(f) && !isAlwaysReverting(f) && !isShutdownBlockedMutator(f) } {
    env e;
    calldataarg args;
    require shutdown();
    require e.msg.sender != currentContract;

    f(e, args);

    assert shutdown(), "shutdown must never transition from true to false";
}

/// @notice Once shutdown is true, every mutating bridge/claim/emergency entrypoint must revert.
rule shutdownBlocksMutatingOperations() {
    env e;
    require shutdown();

    // pause
    pause@withrevert(e);
    assert lastReverted, "pause must revert after shutdown";

    // unpause
    unpause@withrevert(e);
    assert lastReverted, "unpause must revert after shutdown";

    // seedEscrow
    seedEscrow@withrevert(e);
    assert lastReverted, "seedEscrow must revert after shutdown";

    // claim / claimFor / claimTo
    claim@withrevert(e);
    assert lastReverted, "claim must revert after shutdown";

    address recipient;
    claimFor@withrevert(e, recipient);
    assert lastReverted, "claimFor must revert after shutdown";

    address to;
    claimTo@withrevert(e, to);
    assert lastReverted, "claimTo must revert after shutdown";

    // emergency lifecycle
    initiateEmergencyWithdrawal@withrevert(e);
    assert lastReverted, "initiateEmergencyWithdrawal must revert after shutdown";

    cancelEmergencyWithdrawal@withrevert(e);
    assert lastReverted, "cancelEmergencyWithdrawal must revert after shutdown";

    // send
    IrysNativeOFTAdapter.SendParam sp;
    IrysNativeOFTAdapter.MessagingFee fee;
    address refund;
    send@withrevert(e, sp, fee, refund);
    assert lastReverted, "send must revert after shutdown";

    // lzReceive
    IrysNativeOFTAdapter.Origin origin;
    bytes32 guid;
    bytes message;
    address executor;
    bytes extraData;
    lzReceive@withrevert(e, origin, guid, message, executor, extraData);
    assert lastReverted, "lzReceive must revert after shutdown";
}

// ============ Emergency Withdrawal & Pause Rules ============

/// @notice unpause() is forbidden while an emergency withdrawal is active.
rule unpauseBlockedDuringEmergency() {
    env e;
    require emergencyUnlockTime() != 0;

    unpause@withrevert(e);
    assert lastReverted, "unpause must revert while emergency withdrawal is active";
}

/// @notice emergencyWithdraw() strictly enforces active emergency + timelock expiry + owner payout.
rule emergencyWithdrawEnforcesTimelockAndDrainsToOwner() {
    env e;
    require e.msg.sender != currentContract;
    require owner() != currentContract;

    uint256 unlockBefore = emergencyUnlockTime();
    uint256 balBefore = nativeBalances[currentContract];
    uint256 ownerBalBefore = nativeBalances[owner()];

    emergencyWithdraw@withrevert(e);
    bool reverted = lastReverted;

    assert unlockBefore == 0 => reverted, "must revert if emergency not active";
    assert e.block.timestamp < unlockBefore => reverted, "must revert before timelock expiry";
    assert e.msg.sender != owner() => reverted, "must revert for non-owner";

    assert !reverted => (
        shutdown()
        && totalEscrowed() == 0
        && totalClaimable() == 0
        && emergencyUnlockTime() == 0
        && nativeBalances[currentContract] == 0
        && to_mathint(nativeBalances[owner()]) == to_mathint(ownerBalBefore) + to_mathint(balBefore)
    ), "successful emergencyWithdraw must drain to owner and reset state";
}

/// @notice Initiating then canceling an emergency restores the exact prior pause state.
rule cancelEmergencyRestoresPriorPauseState() {
    env e1;
    env e2;
    require !shutdown();
    require emergencyUnlockTime() == 0;
    require e1.msg.sender == owner() && e2.msg.sender == owner();
    require e1.msg.value == 0 && e2.msg.value == 0;

    bool pausedBefore = paused();

    initiateEmergencyWithdrawal(e1);
    assert paused(), "initiate must pause";
    assert emergencyUnlockTime() == require_uint256(e1.block.timestamp + emergencyTimelockDuration());

    cancelEmergencyWithdrawal(e2);
    assert emergencyUnlockTime() == 0, "cancel must clear unlock time";
    assert paused() == pausedBefore, "cancel must restore prior pause state";
}

// ============ Access Control & Two-Step Ownership Rules ============

/// @notice Owner-gated functions revert for any non-owner caller.
rule onlyOwnerCanCallAdminFunctions() {
    env e;
    require e.msg.sender != owner();

    pause@withrevert(e);
    assert lastReverted;

    unpause@withrevert(e);
    assert lastReverted;

    seedEscrow@withrevert(e);
    assert lastReverted;

    uint256 amt;
    sweepSurplus@withrevert(e, amt);
    assert lastReverted;

    initiateEmergencyWithdrawal@withrevert(e);
    assert lastReverted;

    cancelEmergencyWithdrawal@withrevert(e);
    assert lastReverted;

    emergencyWithdraw@withrevert(e);
    assert lastReverted;

    address newOwner;
    transferOwnership@withrevert(e, newOwner);
    assert lastReverted;

    cancelOwnershipTransfer@withrevert(e);
    assert lastReverted;

    uint32 eid;
    bytes32 peer;
    setPeer@withrevert(e, eid, peer);
    assert lastReverted;

    address delegate;
    setDelegate@withrevert(e, delegate);
    assert lastReverted;
}

/// @notice UUPS upgrade authorization reverts for any non-owner or zero implementation.
rule upgradeOnlyByOwner() {
    env e;
    address newImpl;
    bytes data;

    require e.msg.sender != owner() || newImpl == 0;

    upgradeToAndCall@withrevert(e, newImpl, data);
    assert lastReverted, "upgradeToAndCall must revert for non-owner or zero impl";
}

/// @notice renounceOwnership() is permanently disabled.
rule renounceOwnershipAlwaysReverts() {
    env e;
    renounceOwnership@withrevert(e);
    assert lastReverted, "renounceOwnership must always revert";
}

/// @notice acceptOwnership() transfers ownership and rotates endpoint delegate atomically.
rule acceptOwnershipRotatesDelegate() {
    env e;
    require endpoint() == endpointMock;
    require e.msg.sender != currentContract;

    address pending = pendingOwner();
    acceptOwnership@withrevert(e);
    bool reverted = lastReverted;

    assert e.msg.sender != pending => reverted, "non-pending owner cannot accept";
    assert !reverted => (
        owner() == e.msg.sender
        && pendingOwner() == 0
        && endpointMock.delegates(currentContract) == e.msg.sender
    ), "acceptOwnership must update owner, clear pendingOwner, and rotate delegate";
}

// ============ Escrow, Claim & Sweep Conservation Rules ============

/// @notice sweepSurplus() cannot reduce obligations, cannot exceed surplus, and pays only owner.
rule sweepSurplusConservesObligations() {
    env e;
    uint256 amount;
    require e.msg.sender != currentContract;
    require owner() != currentContract;
    requireInvariant fullyBacked();

    uint256 escrowedBefore = totalEscrowed();
    uint256 claimableBefore = totalClaimable();
    uint256 surplusBefore = surplusBalance();
    uint256 ownerBalBefore = nativeBalances[owner()];
    uint256 contractBalBefore = nativeBalances[currentContract];

    sweepSurplus@withrevert(e, amount);
    bool reverted = lastReverted;

    assert amount > surplusBefore => reverted, "must revert if amount exceeds surplus";
    assert !reverted => (
        totalEscrowed() == escrowedBefore
        && totalClaimable() == claimableBefore
        && to_mathint(nativeBalances[currentContract]) == to_mathint(contractBalBefore) - to_mathint(amount)
        && to_mathint(nativeBalances[owner()]) == to_mathint(ownerBalBefore) + to_mathint(amount)
        && to_mathint(nativeBalances[currentContract]) >= to_mathint(totalObligations())
    ), "sweepSurplus must preserve obligations and transfer exact amount to owner";
}

/// @notice claim() transfers exact claimable[sender], zeroes it, and preserves escrow and solvency.
rule claimConservesAccounting() {
    env e;
    require e.msg.sender != currentContract;
    requireInvariant fullyBacked();
    requireInvariant sumClaimableEqualsTotalBeforeShutdown();

    uint256 escrowedBefore = totalEscrowed();
    uint256 totalClaimableBefore = totalClaimable();
    uint256 userClaimableBefore = claimable(e.msg.sender);
    uint256 userBalBefore = nativeBalances[e.msg.sender];
    uint256 contractBalBefore = nativeBalances[currentContract];

    claim(e);

    assert userClaimableBefore > 0;
    assert totalEscrowed() == escrowedBefore;
    assert claimable(e.msg.sender) == 0;
    assert to_mathint(totalClaimable()) == to_mathint(totalClaimableBefore) - to_mathint(userClaimableBefore);
    assert to_mathint(nativeBalances[e.msg.sender]) == to_mathint(userBalBefore) + to_mathint(userClaimableBefore);
    assert to_mathint(nativeBalances[currentContract]) == to_mathint(contractBalBefore) - to_mathint(userClaimableBefore);
    assert to_mathint(nativeBalances[currentContract]) >= to_mathint(totalObligations());
}

/// @notice claimTo(to) transfers exact claimable[sender] to `to`, rejects address(0), and preserves solvency.
rule claimToConservesAccounting() {
    env e;
    address to;
    require e.msg.sender != currentContract;
    require to != currentContract;
    requireInvariant fullyBacked();
    requireInvariant sumClaimableEqualsTotalBeforeShutdown();

    uint256 escrowedBefore = totalEscrowed();
    uint256 totalClaimableBefore = totalClaimable();
    uint256 userClaimableBefore = claimable(e.msg.sender);
    uint256 toBalBefore = nativeBalances[to];

    claimTo@withrevert(e, to);
    bool reverted = lastReverted;

    assert to == 0 => reverted, "claimTo must reject zero address";
    assert !reverted => (
        userClaimableBefore > 0
        && totalEscrowed() == escrowedBefore
        && claimable(e.msg.sender) == 0
        && to_mathint(totalClaimable()) == to_mathint(totalClaimableBefore) - to_mathint(userClaimableBefore)
        && to_mathint(nativeBalances[to]) == to_mathint(toBalBefore) + to_mathint(userClaimableBefore)
        && to_mathint(nativeBalances[currentContract]) >= to_mathint(totalObligations())
    ), "claimTo must conserve obligations and pay exact recipient";
}

/// @notice send() locks exact amountSentLD into escrow, requires exact msg.value, and preserves solvency.
rule sendConservesEscrow() {
    env e;
    IrysNativeOFTAdapter.SendParam sp;
    IrysNativeOFTAdapter.MessagingFee fee;
    address refund;

    require e.msg.sender != currentContract;
    require endpoint() == endpointMock;
    require endpointMock != currentContract;
    requireInvariant fullyBacked();

    uint256 escrowedBefore = totalEscrowed();
    uint256 claimableBefore = totalClaimable();

    IrysNativeOFTAdapter.MessagingReceipt msgReceipt;
    IrysNativeOFTAdapter.OFTReceipt oftReceipt;
    msgReceipt, oftReceipt = send(e, sp, fee, refund);

    assert to_mathint(e.msg.value) == to_mathint(fee.nativeFee) + to_mathint(oftReceipt.amountSentLD),
        "msg.value must equal nativeFee + amountSentLD";
    assert to_mathint(totalEscrowed()) == to_mathint(escrowedBefore) + to_mathint(oftReceipt.amountSentLD),
        "totalEscrowed must increase by amountSentLD";
    assert totalClaimable() == claimableBefore, "send must not change totalClaimable";
    assert to_mathint(nativeBalances[currentContract]) >= to_mathint(totalObligations()),
        "solvency must hold after send";
}

/// @notice lzReceive() enforces endpoint caller, decrements totalEscrowed, and preserves solvency.
///         Every successful delivery must land in one of three exact accounting outcomes:
///         (1) direct payout to external recipient,
///         (2) queued into totalClaimable when transfer fails / re-enters, or
///         (3) self-credit (_to == address(this)), where receive() succeeds and escrow converts into surplusBalance().
rule lzReceiveConservesObligations() {
    env e;
    IrysNativeOFTAdapter.Origin origin;
    bytes32 guid;
    bytes message;
    address executor;
    bytes extraData;

    require e.msg.sender != currentContract;
    require endpoint() == endpointMock;
    require endpointMock != currentContract;
    requireInvariant fullyBacked();

    uint256 escrowedBefore = totalEscrowed();
    uint256 claimableBefore = totalClaimable();
    uint256 balBefore = nativeBalances[currentContract];
    uint256 surplusBefore = surplusBalance();

    lzReceive@withrevert(e, origin, guid, message, executor, extraData);
    bool reverted = lastReverted;

    assert e.msg.sender != endpoint() => reverted, "non-endpoint caller must revert";
    assert !reverted => (
        totalEscrowed() <= escrowedBefore
        && (
            (totalClaimable() == claimableBefore
                && to_mathint(balBefore) - to_mathint(nativeBalances[currentContract])
                    == to_mathint(escrowedBefore) - to_mathint(totalEscrowed()) - to_mathint(e.msg.value))
            ||
            (to_mathint(totalClaimable()) - to_mathint(claimableBefore)
                == to_mathint(escrowedBefore) - to_mathint(totalEscrowed()))
            ||
            (totalClaimable() == claimableBefore
                && to_mathint(nativeBalances[currentContract]) == to_mathint(balBefore) + to_mathint(e.msg.value)
                && to_mathint(surplusBalance())
                    == to_mathint(surplusBefore) + (to_mathint(escrowedBefore) - to_mathint(totalEscrowed())) + to_mathint(e.msg.value))
        )
        && to_mathint(nativeBalances[currentContract]) >= to_mathint(totalObligations())
    ), "lzReceive must release, queue, or self-credit exact escrow delta and preserve solvency";
}
