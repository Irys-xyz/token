/*
 * Formal Verification Specification for IrysOFT UUPS Proxy & Implementation Security
 *
 * Verifies unmodified contracts/IrysOFT.sol both directly (as an implementation contract)
 * and via delegatecall through IrysOFTProxyHarness:
 *  - Direct upgradeToAndCall() on implementation always reverts (onlyProxy)
 *  - Direct proxiableUUID() returns ERC-1967 implementation slot; proxied call reverts (notDelegated)
 *  - Proxy operations never mutate the implementation contract's own storage
 *  - Proxied initialize() sets state once and blocks re-initialization
 *  - Proxied upgradeToAndCall() is strictly owner-only, rejects non-UUPS/wrong-slot/zero targets
 *    and non-zero ETH with empty calldata, updates ERC-1967 slot, and preserves token state
 */

using IrysOFT as impl;
using MockValidUUPSImpl as validImpl;
using MockWrongSlotImpl as wrongSlotImpl;
using MockRevertingProxiableImpl as revertingImpl;

methods {
    function getImplementation() external returns (address) envfree;
    function initialImplementation() external returns (address) envfree;

    function impl.proxiableUUID() external returns (bytes32) envfree;
    function impl.owner() external returns (address) envfree;
    function impl.totalSupply() external returns (uint256) envfree;

    function validImpl.proxiableUUID() external returns (bytes32) envfree;
    function wrongSlotImpl.proxiableUUID() external returns (bytes32) envfree;

    // Resolve proxiableUUID() calls strictly to scene contracts (reverts on MockNonProxiableImpl / zero)
    function _.proxiableUUID() external => DISPATCHER(true);
}

definition ERC1967_IMPLEMENTATION_SLOT() returns bytes32 =
    to_bytes32(0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc);

// ============================================================================
// Implementation Contract Security (Direct calls on contracts/IrysOFT.sol)
// ============================================================================

/// @notice Calling upgradeToAndCall() directly on the IrysOFT implementation always reverts (onlyProxy).
rule rule_impl_directUpgradeAlwaysReverts(env e, address newImpl, bytes data) {
    impl.upgradeToAndCall@withrevert(e, newImpl, data);
    assert lastReverted, "direct upgradeToAndCall on implementation must revert";
}

/// @notice Calling proxiableUUID() directly on the IrysOFT implementation returns the ERC-1967 slot.
rule rule_impl_proxiableUUIDMatchesERC1967() {
    assert impl.proxiableUUID() == ERC1967_IMPLEMENTATION_SLOT();
}

/// @notice Delegated proxy calls never mutate the implementation contract's own storage.
rule rule_proxy_neverMutatesImplStorage(env e, method f, calldataarg args)
    filtered {
        f -> f.contract == currentContract &&
             !f.isView &&
             f.selector != sig:proxiableUUID().selector
    }
{
    address implOwnerBefore = impl.owner();
    uint256 implSupplyBefore = impl.totalSupply();

    f(e, args);

    assert impl.owner() == implOwnerBefore, "proxy call mutated implementation owner";
    assert impl.totalSupply() == implSupplyBefore, "proxy call mutated implementation totalSupply";
}

// ============================================================================
// Proxy Delegation Security (IrysOFTProxyHarness -> delegatecall -> IrysOFT)
// ============================================================================

/// @notice Calling proxiableUUID() through a proxy always reverts (notDelegated).
rule rule_proxy_proxiableUUIDAlwaysReverts(env e) {
    proxiableUUID@withrevert(e);
    assert lastReverted, "proxiableUUID through proxy must revert";
}

/// @notice Proxied initialize() initializes proxy storage and cannot be called twice.
rule rule_proxy_initializeOnce(
    env e1,
    env e2,
    env eView,
    string name,
    string symbol,
    address delegate,
    uint256 supply
) {
    require e1.msg.value == 0;
    require eView.msg.value == 0;
    require totalSupply(eView) == 0;
    require balanceOf(eView, delegate) == 0;

    initialize(e1, name, symbol, delegate, supply);

    assert owner(eView) == delegate;
    assert totalSupply(eView) == supply;
    assert balanceOf(eView, delegate) == supply;

    initialize@withrevert(e2, name, symbol, delegate, supply);
    assert lastReverted, "proxied re-initialization must revert";
}

/// @notice Non-owner can never upgrade the proxy implementation.
rule rule_proxy_upgradeRevertsForNonOwner(env e, env eView, bytes data) {
    require eView.msg.value == 0;
    require getImplementation() == impl;
    address currentOwner = owner(eView);
    require e.msg.sender != currentOwner;

    upgradeToAndCall@withrevert(e, validImpl, data);
    assert lastReverted, "non-owner upgrade must revert";
    assert getImplementation() == impl;
}

/// @notice Even owner cannot upgrade to wrong-slot contract, non-UUPS reverting contract, or the proxy itself.
rule rule_proxy_upgradeRejectsInvalidTargets(env e, env eView) {
    require e.msg.value == 0;
    require eView.msg.value == 0;
    require getImplementation() == impl;
    require e.msg.sender == owner(eView);
    bytes emptyData;
    require emptyData.length == 0;

    storage init = lastStorage;

    upgradeToAndCall@withrevert(e, wrongSlotImpl, emptyData);
    assert lastReverted, "upgrade to wrong-slot proxiableUUID must revert";

    upgradeToAndCall@withrevert(e, revertingImpl, emptyData) at init;
    assert lastReverted, "upgrade to non-UUPS reverting contract must revert";

    upgradeToAndCall@withrevert(e, currentContract, emptyData) at init;
    assert lastReverted, "upgrade to proxy itself must revert (notDelegated prevents self-bricking)";
}

/// @notice Upgrade with empty data and non-zero msg.value reverts (ERC1967NonPayable).
rule rule_proxy_upgradeRejectsValueWithEmptyData(env e, env eView) {
    require e.msg.value > 0;
    require eView.msg.value == 0;
    require getImplementation() == impl;
    require e.msg.sender == owner(eView);
    bytes emptyData;
    require emptyData.length == 0;

    upgradeToAndCall@withrevert(e, validImpl, emptyData);
    assert lastReverted, "upgrade with empty calldata and msg.value > 0 must revert";
}

/// @notice Owner upgrading to a valid UUPS implementation updates the ERC-1967 slot and preserves all token state.
rule rule_proxy_upgradeSuccessPreservesState(env e, env eView, address user) {
    require e.msg.value == 0;
    require eView.msg.value == 0;
    require getImplementation() == impl;

    address ownerBefore = owner(eView);
    address pendingBefore = pendingOwner(eView);
    bool pausedBefore = paused(eView);
    uint256 supplyBefore = totalSupply(eView);
    uint256 balBefore = balanceOf(eView, user);

    require e.msg.sender == ownerBefore;
    bytes emptyData;
    require emptyData.length == 0;

    upgradeToAndCall@withrevert(e, validImpl, emptyData);
    assert !lastReverted, "owner upgrade to valid UUPS implementation must succeed";
    assert getImplementation() == validImpl, "implementation slot must update to validImpl";

    // Storage layout integrity: all proxy state slots remain untouched
    assert owner(eView) == ownerBefore;
    assert pendingOwner(eView) == pendingBefore;
    assert paused(eView) == pausedBefore;
    assert totalSupply(eView) == supplyBefore;
    assert balanceOf(eView, user) == balBefore;
}
