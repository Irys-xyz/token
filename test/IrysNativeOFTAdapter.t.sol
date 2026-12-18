// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import { IrysNativeOFTAdapter } from "../contracts/IrysNativeOFTAdapter.sol";
import { IrysOFT } from "../contracts/IrysOFT.sol";
import { IrysNativeOFTAdapterTestableV2 } from "../contracts/mocks/IrysNativeOFTAdapterTestableV2.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { Initializable } from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import { PausableUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import { TestHelperOz5 } from "@layerzerolabs/test-devtools-evm-foundry/contracts/TestHelperOz5.sol";
import { EndpointV2Mock } from "@layerzerolabs/test-devtools-evm-foundry/contracts/mocks/EndpointV2Mock.sol";
import { OptionsBuilder } from "@layerzerolabs/oapp-evm/contracts/oapp/libs/OptionsBuilder.sol";
import { SendParam, MessagingFee, MessagingReceipt, OFTReceipt } from "@layerzerolabs/oft-evm/contracts/interfaces/IOFT.sol";
import { Origin } from "@layerzerolabs/oapp-evm/contracts/oapp/interfaces/IOAppReceiver.sol";
import { OFTMsgCodec } from "@layerzerolabs/oft-evm/contracts/libs/OFTMsgCodec.sol";
import { Test, Vm } from "forge-std/Test.sol";

contract ToggleableRecipient {
    bool public rejectEth = true;

    function setRejectEth(bool _reject) external {
        rejectEth = _reject;
    }

    function redirectClaim(IrysNativeOFTAdapter adapter, address payable to) external {
        adapter.claimTo(to);
    }

    function selfClaim(IrysNativeOFTAdapter adapter) external {
        adapter.claim();
    }

    receive() external payable {
        if (rejectEth) revert("REJECT_ETH");
    }
}

contract ReenteringRecipient {
    IrysNativeOFTAdapter public immutable adapter;
    bool public attemptedReentry;

    constructor(IrysNativeOFTAdapter _adapter) {
        adapter = _adapter;
    }

    function redirectClaim(address payable to) external {
        adapter.claimTo(to);
    }

    receive() external payable {
        attemptedReentry = true;
        // Re-entering any nonReentrant entrypoint inside lzReceive must revert.
        adapter.claim();
    }
}

contract RevertingOwner {
    function accept(IrysNativeOFTAdapter adapter) external {
        adapter.acceptOwnership();
    }

    function sweep(IrysNativeOFTAdapter adapter, uint256 amount) external {
        adapter.sweepSurplus(amount);
    }

    function initiateEmergency(IrysNativeOFTAdapter adapter) external {
        adapter.initiateEmergencyWithdrawal();
    }

    function executeEmergency(IrysNativeOFTAdapter adapter) external {
        adapter.emergencyWithdraw();
    }

    receive() external payable {
        revert("OWNER_REJECTS_ETH");
    }
}

contract IrysNativeOFTAdapterTest is TestHelperOz5 {
    using OptionsBuilder for bytes;

    uint32 private constant A_EID = 1;
    uint32 private constant B_EID = 2;
    uint256 private constant REMOTE_INITIAL_SUPPLY = 1_000_000 ether;
    uint256 private constant INITIAL_ESCROW = 100 ether;

    IrysNativeOFTAdapter private adapter;
    IrysNativeOFTAdapter private adapterImpl;
    IrysOFT private remoteOFT;

    address private owner = makeAddr("owner");
    address private userA = makeAddr("userA");
    address private userB = makeAddr("userB");
    address private attacker = makeAddr("attacker");

    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferCanceled();
    event CreditSucceeded(address indexed recipient, uint256 amount, uint32 srcEid);
    event CreditQueued(address indexed recipient, uint256 amount, uint32 srcEid);
    event Claimed(address indexed recipient, uint256 amount);
    event ClaimedTo(address indexed claimant, address indexed to, uint256 amount);
    event EscrowSeeded(address indexed sender, uint256 amount);
    event SurplusSwept(address indexed to, uint256 amount);
    event UnescrowedDeposit(address indexed sender, uint256 amount);
    event EmergencyWithdrawalInitiated(address indexed initiator, uint256 unlockTime);
    event EmergencyWithdrawalCanceled(address indexed canceler);
    event EmergencyWithdrawalExecuted(address indexed to, uint256 amount);

    function setUp() public virtual override {
        vm.deal(owner, 10_000 ether);
        vm.deal(userA, 10_000 ether);
        vm.deal(userB, 10_000 ether);
        vm.deal(attacker, 10_000 ether);

        super.setUp();
        setUpEndpoints(2, LibraryType.UltraLightNode);

        adapterImpl = new IrysNativeOFTAdapter(address(endpoints[A_EID]));
        bytes memory adapterInit = abi.encodeWithSelector(IrysNativeOFTAdapter.initialize.selector, owner);
        ERC1967Proxy adapterProxy = new ERC1967Proxy(address(adapterImpl), adapterInit);
        adapter = IrysNativeOFTAdapter(payable(address(adapterProxy)));

        IrysOFT remoteImpl = new IrysOFT(address(endpoints[B_EID]));
        bytes memory remoteInit = abi.encodeWithSelector(
            IrysOFT.initialize.selector,
            "Irys",
            "IRYS",
            owner,
            REMOTE_INITIAL_SUPPLY
        );
        ERC1967Proxy remoteProxy = new ERC1967Proxy(address(remoteImpl), remoteInit);
        remoteOFT = IrysOFT(address(remoteProxy));

        vm.startPrank(owner);
        adapter.setPeer(B_EID, addressToBytes32(address(remoteOFT)));
        remoteOFT.setPeer(A_EID, addressToBytes32(address(adapter)));
        adapter.seedEscrow{ value: INITIAL_ESCROW }();
        remoteOFT.transfer(userB, INITIAL_ESCROW);
        vm.stopPrank();
    }

    function _defaultOptions() internal pure returns (bytes memory) {
        return OptionsBuilder.newOptions().addExecutorLzReceiveOption(200_000, 0);
    }

    function _sendFromRemote(address sender, address recipient, uint256 amount) internal {
        bytes memory options = _defaultOptions();
        SendParam memory sendParam = SendParam({
            dstEid: A_EID,
            to: addressToBytes32(recipient),
            amountLD: amount,
            minAmountLD: amount,
            extraOptions: options,
            composeMsg: "",
            oftCmd: ""
        });
        MessagingFee memory fee = remoteOFT.quoteSend(sendParam, false);

        vm.prank(sender);
        remoteOFT.send{ value: fee.nativeFee }(sendParam, fee, payable(sender));
    }

    function _assertCreditQueuedEmitted(Vm.Log[] memory logs, address recipient, uint256 amount, uint32 srcEid) internal view {
        bytes32 topic0 = keccak256("CreditQueued(address,uint256,uint32)");
        bytes32 expectedRecipient = bytes32(uint256(uint160(recipient)));
        bytes memory expectedData = abi.encode(amount, srcEid);
        for (uint256 i = 0; i < logs.length; i++) {
            if (
                logs[i].emitter == address(adapter) &&
                logs[i].topics.length == 2 &&
                logs[i].topics[0] == topic0 &&
                logs[i].topics[1] == expectedRecipient &&
                keccak256(logs[i].data) == keccak256(expectedData)
            ) {
                return;
            }
        }
        assertTrue(false, "CreditQueued event not emitted");
    }

    function _bridgeFromRemote(address sender, address recipient, uint256 amount) internal {
        _sendFromRemote(sender, recipient, amount);
        verifyPackets(A_EID, addressToBytes32(address(adapter)));
    }

    // ============ Initialization & Upgrade ============

    function test_constructor_and_initializer_guards() public {
        vm.expectRevert(IrysNativeOFTAdapter.IrysNativeOFTAdapter__ZeroAddress.selector);
        new IrysNativeOFTAdapter(address(0));

        vm.expectRevert(Initializable.InvalidInitialization.selector);
        adapterImpl.initialize(owner);

        bytes memory zeroInit = abi.encodeWithSelector(IrysNativeOFTAdapter.initialize.selector, address(0));
        vm.expectRevert(IrysNativeOFTAdapter.IrysNativeOFTAdapter__ZeroAddress.selector);
        new ERC1967Proxy(address(adapterImpl), zeroInit);
    }

    function test_upgrade_validation_and_state_preservation() public {
        IrysNativeOFTAdapterTestableV2 v2Impl = new IrysNativeOFTAdapterTestableV2(address(endpoints[A_EID]));

        vm.expectRevert();
        vm.prank(attacker);
        adapter.upgradeToAndCall(address(v2Impl), "");

        vm.expectRevert(IrysNativeOFTAdapter.IrysNativeOFTAdapter__ZeroAddress.selector);
        vm.prank(owner);
        adapter.upgradeToAndCall(address(0), "");

        vm.expectRevert(IrysNativeOFTAdapter.IrysNativeOFTAdapter__InvalidImplementation.selector);
        vm.prank(owner);
        adapter.upgradeToAndCall(userA, "");

        uint256 escrowedBefore = adapter.totalEscrowed();
        vm.prank(owner);
        adapter.upgradeToAndCall(address(v2Impl), "");

        assertEq(IrysNativeOFTAdapterTestableV2(payable(address(adapter))).version(), "2.0.0");
        assertEq(adapter.totalEscrowed(), escrowedBefore);
        assertEq(adapter.owner(), owner);
    }

    // ============ Two-Step Ownership & Delegate Rotation ============

    function test_two_step_ownership_rotates_delegate() public {
        address newOwner = makeAddr("newOwner");
        EndpointV2Mock ep = EndpointV2Mock(address(endpoints[A_EID]));
        assertEq(ep.delegates(address(adapter)), owner);

        vm.expectEmit(true, true, false, false);
        emit OwnershipTransferStarted(owner, newOwner);
        vm.prank(owner);
        adapter.transferOwnership(newOwner);

        assertEq(adapter.owner(), owner);
        assertEq(adapter.pendingOwner(), newOwner);

        vm.expectRevert(IrysNativeOFTAdapter.IrysNativeOFTAdapter__NotPendingOwner.selector);
        vm.prank(attacker);
        adapter.acceptOwnership();

        vm.prank(newOwner);
        adapter.acceptOwnership();

        assertEq(adapter.owner(), newOwner);
        assertEq(adapter.pendingOwner(), address(0));
        assertEq(ep.delegates(address(adapter)), newOwner);
    }

    function test_transfer_ownership_replacement_cancel_and_renounce() public {
        address first = makeAddr("first");
        address second = makeAddr("second");

        vm.expectRevert(IrysNativeOFTAdapter.IrysNativeOFTAdapter__ZeroAddress.selector);
        vm.prank(owner);
        adapter.transferOwnership(address(0));

        vm.prank(owner);
        adapter.transferOwnership(first);

        vm.expectEmit(false, false, false, false);
        emit OwnershipTransferCanceled();
        vm.expectEmit(true, true, false, false);
        emit OwnershipTransferStarted(owner, second);
        vm.prank(owner);
        adapter.transferOwnership(second);
        assertEq(adapter.pendingOwner(), second);

        vm.expectEmit(false, false, false, false);
        emit OwnershipTransferCanceled();
        vm.prank(owner);
        adapter.cancelOwnershipTransfer();
        assertEq(adapter.pendingOwner(), address(0));

        vm.expectRevert(IrysNativeOFTAdapter.IrysNativeOFTAdapter__RenounceOwnershipDisabled.selector);
        vm.prank(owner);
        adapter.renounceOwnership();
    }

    // ============ Bridge Send & Roundtrip Escrow Conservation ============

    function testFuzz_roundtrip_conserves_escrow(uint96 rawAmount) public {
        uint256 rate = adapter.decimalConversionRate();
        uint256 amount = bound(uint256(rawAmount), rate, 500 ether);
        uint256 cleanAmount = (amount / rate) * rate;

        bytes memory options = _defaultOptions();
        SendParam memory outParam = SendParam({
            dstEid: B_EID,
            to: addressToBytes32(userA),
            amountLD: amount,
            minAmountLD: cleanAmount,
            extraOptions: options,
            composeMsg: "",
            oftCmd: ""
        });
        MessagingFee memory outFee = adapter.quoteSend(outParam, false);

        uint256 escrowBefore = adapter.totalEscrowed();
        uint256 userABalanceBefore = userA.balance;

        vm.prank(userA);
        (, OFTReceipt memory receipt) = adapter.send{ value: outFee.nativeFee + cleanAmount }(
            outParam,
            outFee,
            payable(userA)
        );
        verifyPackets(B_EID, addressToBytes32(address(remoteOFT)));

        assertEq(receipt.amountSentLD, cleanAmount);
        assertEq(receipt.amountReceivedLD, cleanAmount);
        assertEq(adapter.totalEscrowed(), escrowBefore + cleanAmount);
        assertEq(remoteOFT.balanceOf(userA), cleanAmount);
        assertTrue(adapter.isFullyBacked());

        // Bridge the exact received amount back to userA on native chain.
        SendParam memory backParam = SendParam({
            dstEid: A_EID,
            to: addressToBytes32(userA),
            amountLD: cleanAmount,
            minAmountLD: cleanAmount,
            extraOptions: options,
            composeMsg: "",
            oftCmd: ""
        });
        MessagingFee memory backFee = remoteOFT.quoteSend(backParam, false);

        vm.prank(userA);
        remoteOFT.send{ value: backFee.nativeFee }(backParam, backFee, payable(userA));
        verifyPackets(A_EID, addressToBytes32(address(adapter)));

        assertEq(adapter.totalEscrowed(), escrowBefore);
        assertEq(adapter.totalObligations(), escrowBefore);
        assertEq(adapter.lockedBalance(), escrowBefore);
        assertEq(remoteOFT.balanceOf(userA), 0);
        assertEq(userA.balance, userABalanceBefore - outFee.nativeFee - backFee.nativeFee);
        assertTrue(adapter.isFullyBacked());
    }

    function test_send_reverts_on_incorrect_msg_value_and_pause() public {
        uint256 amount = 1 ether;
        SendParam memory sendParam = SendParam({
            dstEid: B_EID,
            to: addressToBytes32(userA),
            amountLD: amount,
            minAmountLD: amount,
            extraOptions: _defaultOptions(),
            composeMsg: "",
            oftCmd: ""
        });
        MessagingFee memory fee = adapter.quoteSend(sendParam, false);
        uint256 required = fee.nativeFee + amount;

        vm.expectRevert(
            abi.encodeWithSelector(
                IrysNativeOFTAdapter.IrysNativeOFTAdapter__IncorrectMessageValue.selector,
                required - 1,
                required
            )
        );
        vm.prank(userA);
        adapter.send{ value: required - 1 }(sendParam, fee, payable(userA));

        vm.expectRevert(
            abi.encodeWithSelector(
                IrysNativeOFTAdapter.IrysNativeOFTAdapter__IncorrectMessageValue.selector,
                required + 1,
                required
            )
        );
        vm.prank(userA);
        adapter.send{ value: required + 1 }(sendParam, fee, payable(userA));

        vm.prank(owner);
        adapter.pause();

        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        vm.prank(userA);
        adapter.send{ value: required }(sendParam, fee, payable(userA));
    }

    // ============ Inbound Credit, Claim Queue & Reentrancy ============

    function test_credit_queues_on_reverting_recipient_and_redirects_via_claimTo() public {
        ToggleableRecipient stuck = new ToggleableRecipient();
        uint256 amount = 5 ether;

        _sendFromRemote(userB, address(stuck), amount);
        vm.recordLogs();
        verifyPackets(A_EID, addressToBytes32(address(adapter)));
        _assertCreditQueuedEmitted(vm.getRecordedLogs(), address(stuck), amount, B_EID);

        assertEq(adapter.totalEscrowed(), INITIAL_ESCROW - amount);
        assertEq(adapter.totalClaimable(), amount);
        assertEq(adapter.claimable(address(stuck)), amount);
        assertEq(adapter.lockedBalance(), INITIAL_ESCROW);
        assertTrue(adapter.isFullyBacked());

        vm.expectRevert(IrysNativeOFTAdapter.IrysNativeOFTAdapter__ClaimTransferFailed.selector);
        stuck.selfClaim(adapter);

        vm.expectRevert(IrysNativeOFTAdapter.IrysNativeOFTAdapter__ClaimTransferFailed.selector);
        adapter.claimFor(address(stuck));

        vm.expectRevert(IrysNativeOFTAdapter.IrysNativeOFTAdapter__ZeroAddress.selector);
        stuck.redirectClaim(adapter, payable(address(0)));

        address payable recovery = payable(makeAddr("recovery"));
        vm.expectEmit(true, true, false, true);
        emit ClaimedTo(address(stuck), recovery, amount);
        stuck.redirectClaim(adapter, recovery);

        assertEq(recovery.balance, amount);
        assertEq(adapter.claimable(address(stuck)), 0);
        assertEq(adapter.totalClaimable(), 0);
        assertEq(adapter.lockedBalance(), INITIAL_ESCROW - amount);
        assertTrue(adapter.isFullyBacked());
    }

    function test_claim_and_claimFor_succeed_after_recipient_unblocks() public {
        ToggleableRecipient recipient = new ToggleableRecipient();
        uint256 amount = 2 ether;

        _bridgeFromRemote(userB, address(recipient), amount);
        recipient.setRejectEth(false);

        vm.expectEmit(true, false, false, true);
        emit Claimed(address(recipient), amount);
        vm.prank(userA);
        adapter.claimFor(address(recipient));

        assertEq(address(recipient).balance, amount);
        assertEq(adapter.totalClaimable(), 0);

        vm.expectRevert(IrysNativeOFTAdapter.IrysNativeOFTAdapter__NothingToClaim.selector);
        adapter.claimFor(address(recipient));

        // Second credit claimed directly via claim().
        recipient.setRejectEth(true);
        _bridgeFromRemote(userB, address(recipient), amount);
        recipient.setRejectEth(false);

        vm.expectEmit(true, false, false, true);
        emit Claimed(address(recipient), amount);
        recipient.selfClaim(adapter);
        assertEq(address(recipient).balance, 2 * amount);
    }

    function test_credit_reentrancy_blocked_by_lzReceive_guard_and_queued() public {
        ReenteringRecipient reenterer = new ReenteringRecipient(adapter);
        uint256 amount = 3 ether;

        _sendFromRemote(userB, address(reenterer), amount);
        vm.recordLogs();
        verifyPackets(A_EID, addressToBytes32(address(adapter)));
        _assertCreditQueuedEmitted(vm.getRecordedLogs(), address(reenterer), amount, B_EID);

        // The inner call reverted so attemptedReentry rolled back and funds were safely queued.
        assertFalse(reenterer.attemptedReentry());
        assertEq(address(reenterer).balance, 0);
        assertEq(adapter.claimable(address(reenterer)), amount);
        assertEq(adapter.totalClaimable(), amount);
        assertTrue(adapter.isFullyBacked());

        address payable payout = payable(makeAddr("reentererPayout"));
        reenterer.redirectClaim(payout);
        assertEq(payout.balance, amount);
        assertEq(adapter.totalClaimable(), 0);
    }

    function test_credit_reverts_when_escrow_insufficient() public {
        uint256 tooMuch = INITIAL_ESCROW + 1 ether;
        uint64 amountSD = uint64(tooMuch / adapter.decimalConversionRate());
        bytes memory message = abi.encodePacked(addressToBytes32(userA), amountSD);
        Origin memory origin = Origin({ srcEid: B_EID, sender: addressToBytes32(address(remoteOFT)), nonce: 1 });

        vm.expectRevert(
            abi.encodeWithSelector(
                IrysNativeOFTAdapter.IrysNativeOFTAdapter__InsufficientEscrow.selector,
                INITIAL_ESCROW,
                tooMuch
            )
        );
        vm.prank(address(endpoints[A_EID]));
        adapter.lzReceive(origin, keccak256("insufficient"), message, address(this), "");
    }

    function test_composed_receive_delivers_native_inline_and_queues_compose() public {
        uint256 amount = 4 ether;
        bytes memory options = OptionsBuilder
            .newOptions()
            .addExecutorLzReceiveOption(250_000, 0)
            .addExecutorLzComposeOption(0, 100_000, 0);
        bytes memory composePayload = hex"deadbeef";

        SendParam memory sendParam = SendParam({
            dstEid: A_EID,
            to: addressToBytes32(userA),
            amountLD: amount,
            minAmountLD: amount,
            extraOptions: options,
            composeMsg: composePayload,
            oftCmd: ""
        });
        MessagingFee memory fee = remoteOFT.quoteSend(sendParam, false);

        uint256 balanceBefore = userA.balance;
        vm.prank(userB);
        (MessagingReceipt memory msgReceipt,) = remoteOFT.send{ value: fee.nativeFee }(
            sendParam,
            fee,
            payable(userB)
        );
        verifyPackets(A_EID, addressToBytes32(address(adapter)));

        // Native value is pushed inline during _credit before compose execution.
        assertEq(userA.balance, balanceBefore + amount);
        assertEq(adapter.totalEscrowed(), INITIAL_ESCROW - amount);

        EndpointV2Mock ep = EndpointV2Mock(address(endpoints[A_EID]));
        bytes32 composeHash = ep.composeQueue(address(adapter), userA, msgReceipt.guid, 0);
        assertTrue(composeHash != bytes32(0));
    }

    // ============ Escrow Seeding, Unescrowed Receive & Surplus Sweep ============

    function test_seedEscrow_and_unescrowed_receive_accounting() public {
        vm.expectRevert(IrysNativeOFTAdapter.IrysNativeOFTAdapter__ZeroSeedAmount.selector);
        vm.prank(owner);
        adapter.seedEscrow{ value: 0 }();

        vm.expectRevert();
        vm.prank(attacker);
        adapter.seedEscrow{ value: 1 ether }();

        vm.expectEmit(true, false, false, true);
        emit UnescrowedDeposit(userA, 7 ether);
        vm.prank(userA);
        (bool sent,) = address(adapter).call{ value: 7 ether }("");
        assertTrue(sent);

        assertEq(adapter.totalEscrowed(), INITIAL_ESCROW);
        assertEq(adapter.surplusBalance(), 7 ether);

        vm.expectRevert(
            abi.encodeWithSelector(
                IrysNativeOFTAdapter.IrysNativeOFTAdapter__InsufficientSurplus.selector,
                7 ether,
                7 ether + 1
            )
        );
        vm.prank(owner);
        adapter.sweepSurplus(7 ether + 1);

        uint256 ownerBefore = owner.balance;
        vm.expectEmit(true, false, false, true);
        emit SurplusSwept(owner, 7 ether);
        vm.prank(owner);
        adapter.sweepSurplus(7 ether);

        assertEq(owner.balance, ownerBefore + 7 ether);
        assertEq(adapter.surplusBalance(), 0);
        assertTrue(adapter.isFullyBacked());
    }

    function testFuzz_sweepSurplus_never_dips_into_obligations(
        uint96 extraSeed,
        uint96 unescrowed,
        uint96 sweepAttempt
    ) public {
        uint256 seedAmt = bound(uint256(extraSeed), 1, 1_000 ether);
        uint256 extraAmt = bound(uint256(unescrowed), 0, 1_000 ether);
        uint256 sweepAmt = bound(uint256(sweepAttempt), 0, 2_000 ether);

        vm.prank(owner);
        adapter.seedEscrow{ value: seedAmt }();

        if (extraAmt > 0) {
            vm.prank(userA);
            (bool ok,) = address(adapter).call{ value: extraAmt }("");
            assertTrue(ok);
        }

        uint256 surplus = adapter.surplusBalance();
        assertEq(surplus, extraAmt);

        if (sweepAmt > surplus) {
            vm.expectRevert(
                abi.encodeWithSelector(
                    IrysNativeOFTAdapter.IrysNativeOFTAdapter__InsufficientSurplus.selector,
                    surplus,
                    sweepAmt
                )
            );
            vm.prank(owner);
            adapter.sweepSurplus(sweepAmt);
        } else {
            vm.prank(owner);
            adapter.sweepSurplus(sweepAmt);
            assertEq(adapter.surplusBalance(), surplus - sweepAmt);
        }

        assertTrue(adapter.isFullyBacked());
        assertGe(adapter.backingBalance(), adapter.totalObligations());
    }

    function test_sweep_and_emergency_revert_when_owner_rejects_eth() public {
        RevertingOwner badOwner = new RevertingOwner();

        vm.prank(owner);
        adapter.transferOwnership(address(badOwner));
        badOwner.accept(adapter);

        vm.prank(userA);
        (bool ok,) = address(adapter).call{ value: 1 ether }("");
        assertTrue(ok);

        vm.expectRevert(IrysNativeOFTAdapter.IrysNativeOFTAdapter__SweepFailed.selector);
        badOwner.sweep(adapter, 1 ether);

        badOwner.initiateEmergency(adapter);
        vm.warp(block.timestamp + adapter.emergencyTimelockDuration());

        vm.expectRevert(IrysNativeOFTAdapter.IrysNativeOFTAdapter__EmergencyWithdrawFailed.selector);
        badOwner.executeEmergency(adapter);
    }

    // ============ Emergency Withdrawal & Shutdown Lifecycle ============

    function test_emergency_cancel_restores_prior_pause_state() public {
        // Case 1: unpaused -> initiate -> cancel -> unpaused
        assertFalse(adapter.paused());
        vm.prank(owner);
        adapter.initiateEmergencyWithdrawal();
        assertTrue(adapter.paused());
        assertTrue(adapter.isEmergencyActive());

        vm.expectRevert(IrysNativeOFTAdapter.IrysNativeOFTAdapter__EmergencyActive.selector);
        vm.prank(owner);
        adapter.unpause();

        vm.expectRevert(IrysNativeOFTAdapter.IrysNativeOFTAdapter__EmergencyActive.selector);
        vm.prank(owner);
        adapter.initiateEmergencyWithdrawal();

        vm.prank(owner);
        adapter.cancelEmergencyWithdrawal();
        assertFalse(adapter.paused());
        assertFalse(adapter.isEmergencyActive());

        // Case 2: paused -> initiate -> cancel -> remains paused
        vm.prank(owner);
        adapter.pause();
        assertTrue(adapter.paused());

        vm.prank(owner);
        adapter.initiateEmergencyWithdrawal();
        assertTrue(adapter.paused());

        vm.prank(owner);
        adapter.cancelEmergencyWithdrawal();
        assertTrue(adapter.paused());
        assertFalse(adapter.isEmergencyActive());

        // Owner can now manually unpause once emergency is cleared.
        vm.prank(owner);
        adapter.unpause();
        assertFalse(adapter.paused());
    }

    function test_emergency_withdraw_drains_and_permanently_shuts_down() public {
        // Queue a claim before emergency to confirm shutdown blocks stale claimable[] entries.
        ToggleableRecipient stuck = new ToggleableRecipient();
        _bridgeFromRemote(userB, address(stuck), 5 ether);
        stuck.setRejectEth(false);

        vm.expectRevert(IrysNativeOFTAdapter.IrysNativeOFTAdapter__EmergencyNotActive.selector);
        vm.prank(owner);
        adapter.emergencyWithdraw();

        vm.expectRevert(IrysNativeOFTAdapter.IrysNativeOFTAdapter__EmergencyNotActive.selector);
        vm.prank(owner);
        adapter.cancelEmergencyWithdrawal();

        uint256 expectedUnlock = block.timestamp + 2 days;
        assertEq(adapter.emergencyTimelockDuration(), 2 days);

        vm.expectEmit(true, false, false, true);
        emit EmergencyWithdrawalInitiated(owner, expectedUnlock);
        vm.prank(owner);
        adapter.initiateEmergencyWithdrawal();

        vm.expectRevert(
            abi.encodeWithSelector(
                IrysNativeOFTAdapter.IrysNativeOFTAdapter__EmergencyNotReady.selector,
                block.timestamp,
                expectedUnlock
            )
        );
        vm.prank(owner);
        adapter.emergencyWithdraw();

        vm.warp(expectedUnlock);
        uint256 ownerBefore = owner.balance;
        uint256 adapterBalance = address(adapter).balance;

        vm.expectEmit(true, false, false, true);
        emit EmergencyWithdrawalExecuted(owner, adapterBalance);
        vm.prank(owner);
        adapter.emergencyWithdraw();

        assertEq(owner.balance, ownerBefore + adapterBalance);
        assertEq(address(adapter).balance, 0);
        assertTrue(adapter.shutdown());
        assertEq(adapter.totalEscrowed(), 0);
        assertEq(adapter.totalClaimable(), 0);
        assertEq(adapter.emergencyUnlockTime(), 0);

        // Even if ETH is force-sent after shutdown, every mutator reverts except sweepSurplus.
        vm.prank(userA);
        (bool ok,) = address(adapter).call{ value: 10 ether }("");
        assertTrue(ok);

        SendParam memory sendParam = SendParam({
            dstEid: B_EID,
            to: addressToBytes32(userA),
            amountLD: 1 ether,
            minAmountLD: 1 ether,
            extraOptions: _defaultOptions(),
            composeMsg: "",
            oftCmd: ""
        });
        MessagingFee memory fee = MessagingFee({ nativeFee: 0, lzTokenFee: 0 });

        vm.expectRevert(IrysNativeOFTAdapter.IrysNativeOFTAdapter__Shutdown.selector);
        vm.prank(userA);
        adapter.send{ value: 1 ether }(sendParam, fee, payable(userA));

        vm.expectRevert(IrysNativeOFTAdapter.IrysNativeOFTAdapter__Shutdown.selector);
        vm.prank(owner);
        adapter.seedEscrow{ value: 1 ether }();

        vm.expectRevert(IrysNativeOFTAdapter.IrysNativeOFTAdapter__Shutdown.selector);
        vm.prank(owner);
        adapter.pause();

        vm.expectRevert(IrysNativeOFTAdapter.IrysNativeOFTAdapter__Shutdown.selector);
        vm.prank(owner);
        adapter.unpause();

        vm.expectRevert(IrysNativeOFTAdapter.IrysNativeOFTAdapter__Shutdown.selector);
        vm.prank(owner);
        adapter.initiateEmergencyWithdrawal();

        vm.expectRevert(IrysNativeOFTAdapter.IrysNativeOFTAdapter__Shutdown.selector);
        vm.prank(owner);
        adapter.cancelEmergencyWithdrawal();

        // Stale claimable[stuck] entry is permanently inert.
        assertEq(adapter.claimable(address(stuck)), 5 ether);
        vm.expectRevert(IrysNativeOFTAdapter.IrysNativeOFTAdapter__Shutdown.selector);
        stuck.selfClaim(adapter);

        vm.expectRevert(IrysNativeOFTAdapter.IrysNativeOFTAdapter__Shutdown.selector);
        adapter.claimFor(address(stuck));

        vm.expectRevert(IrysNativeOFTAdapter.IrysNativeOFTAdapter__Shutdown.selector);
        stuck.redirectClaim(adapter, payable(userA));

        // Inbound lzReceive also reverts with Shutdown.
        bytes memory msgBody = abi.encodePacked(
            addressToBytes32(userA),
            uint64(1 ether / adapter.decimalConversionRate())
        );
        Origin memory origin = Origin({ srcEid: B_EID, sender: addressToBytes32(address(remoteOFT)), nonce: 99 });
        vm.expectRevert(IrysNativeOFTAdapter.IrysNativeOFTAdapter__Shutdown.selector);
        vm.prank(address(endpoints[A_EID]));
        adapter.lzReceive(origin, keccak256("post-shutdown"), msgBody, address(this), "");

        // sweepSurplus intentionally stays open to recover post-shutdown force-sent funds.
        uint256 ownerBeforeSweep = owner.balance;
        vm.prank(owner);
        adapter.sweepSurplus(10 ether);
        assertEq(owner.balance, ownerBeforeSweep + 10 ether);
        assertEq(address(adapter).balance, 0);
    }
}

// ============ Stateful Invariant Test ============

contract AdapterInvariantHandler is Test {
    using OptionsBuilder for bytes;

    IrysNativeOFTAdapter public immutable adapter;
    address public immutable endpoint;
    address public immutable owner;
    uint32 public immutable remoteEid;
    bytes32 public immutable remotePeer;
    ToggleableRecipient public immutable stuckRecipient;

    address[] public users;
    uint64 public inboundNonce;

    constructor(
        IrysNativeOFTAdapter _adapter,
        address _endpoint,
        address _owner,
        uint32 _remoteEid,
        bytes32 _remotePeer
    ) {
        adapter = _adapter;
        endpoint = _endpoint;
        owner = _owner;
        remoteEid = _remoteEid;
        remotePeer = _remotePeer;
        stuckRecipient = new ToggleableRecipient();

        users.push(makeAddr("invUser0"));
        users.push(makeAddr("invUser1"));
        users.push(makeAddr("invUser2"));
        for (uint256 i = 0; i < users.length; i++) {
            vm.deal(users[i], 100_000 ether);
        }
        vm.deal(owner, 100_000 ether);
    }

    function seedEscrow(uint96 rawAmount) external {
        if (adapter.shutdown()) return;
        uint256 amount = bound(uint256(rawAmount), 1, 100 ether);
        vm.prank(owner);
        adapter.seedEscrow{ value: amount }();
    }

    function sendOut(uint256 userIdx, uint96 rawAmount) external {
        if (adapter.shutdown() || adapter.paused()) return;
        uint256 rate = adapter.decimalConversionRate();
        uint256 amount = bound(uint256(rawAmount), rate, 50 ether);
        uint256 clean = (amount / rate) * rate;
        address user = users[userIdx % users.length];

        SendParam memory sendParam = SendParam({
            dstEid: remoteEid,
            to: bytes32(uint256(uint160(user))),
            amountLD: clean,
            minAmountLD: clean,
            extraOptions: OptionsBuilder.newOptions().addExecutorLzReceiveOption(200_000, 0),
            composeMsg: "",
            oftCmd: ""
        });
        MessagingFee memory fee = adapter.quoteSend(sendParam, false);
        vm.prank(user);
        adapter.send{ value: fee.nativeFee + clean }(sendParam, fee, payable(user));
    }

    function creditInbound(uint256 userIdx, uint96 rawAmount, bool useRevertingRecipient) external {
        if (adapter.shutdown() || adapter.paused()) return;
        uint256 escrowed = adapter.totalEscrowed();
        uint256 rate = adapter.decimalConversionRate();
        if (escrowed < rate) return;

        uint256 maxClean = (escrowed / rate) * rate;
        uint256 amount = (bound(uint256(rawAmount), rate, maxClean) / rate) * rate;
        address recipient = useRevertingRecipient ? address(stuckRecipient) : users[userIdx % users.length];

        inboundNonce++;
        Origin memory origin = Origin({ srcEid: remoteEid, sender: remotePeer, nonce: inboundNonce });
        bytes memory message = abi.encodePacked(bytes32(uint256(uint160(recipient))), uint64(amount / rate));
        bytes32 guid = keccak256(abi.encodePacked(inboundNonce, recipient, amount));

        vm.prank(endpoint);
        adapter.lzReceive(origin, guid, message, address(this), "");
    }

    function claimQueued(uint256 userIdx) external {
        if (adapter.shutdown()) return;
        if (adapter.claimable(address(stuckRecipient)) == 0) return;
        address payable dest = payable(users[userIdx % users.length]);
        stuckRecipient.redirectClaim(adapter, dest);
    }

    function directDeposit(uint256 userIdx, uint96 rawAmount) external {
        uint256 amount = bound(uint256(rawAmount), 1, 20 ether);
        address user = users[userIdx % users.length];
        vm.prank(user);
        (bool ok,) = address(adapter).call{ value: amount }("");
        require(ok, "direct deposit failed");
    }

    function sweepSurplus(uint96 rawAmount) external {
        uint256 surplus = adapter.surplusBalance();
        if (surplus == 0) return;
        uint256 amount = bound(uint256(rawAmount), 0, surplus);
        vm.prank(owner);
        adapter.sweepSurplus(amount);
    }

    function togglePause() external {
        if (adapter.shutdown() || adapter.isEmergencyActive()) return;
        bool isPaused = adapter.paused();
        vm.prank(owner);
        if (isPaused) {
            adapter.unpause();
        } else {
            adapter.pause();
        }
    }

    function initiateOrCancelEmergency() external {
        if (adapter.shutdown()) return;
        bool isEmergency = adapter.isEmergencyActive();
        vm.prank(owner);
        if (isEmergency) {
            adapter.cancelEmergencyWithdrawal();
        } else {
            adapter.initiateEmergencyWithdrawal();
        }
    }

    function executeEmergencyIfReady() external {
        if (adapter.shutdown() || !adapter.isEmergencyActive()) return;
        vm.warp(adapter.emergencyUnlockTime());
        vm.prank(owner);
        adapter.emergencyWithdraw();
    }
}

contract IrysNativeOFTAdapterInvariantTest is TestHelperOz5 {
    uint32 private constant A_EID = 1;
    uint32 private constant B_EID = 2;

    IrysNativeOFTAdapter private adapter;
    AdapterInvariantHandler private handler;
    address private owner = makeAddr("invOwner");

    function setUp() public virtual override {
        vm.deal(owner, 100_000 ether);
        super.setUp();
        setUpEndpoints(2, LibraryType.UltraLightNode);

        IrysNativeOFTAdapter impl = new IrysNativeOFTAdapter(address(endpoints[A_EID]));
        bytes memory initData = abi.encodeWithSelector(IrysNativeOFTAdapter.initialize.selector, owner);
        ERC1967Proxy proxy = new ERC1967Proxy(address(impl), initData);
        adapter = IrysNativeOFTAdapter(payable(address(proxy)));

        bytes32 remotePeer = addressToBytes32(makeAddr("remoteOFT"));
        vm.startPrank(owner);
        adapter.setPeer(B_EID, remotePeer);
        adapter.seedEscrow{ value: 50 ether }();
        vm.stopPrank();

        handler = new AdapterInvariantHandler(adapter, address(endpoints[A_EID]), owner, B_EID, remotePeer);
        targetContract(address(handler));
    }

    function invariant_fullyBacked() public view {
        assertTrue(adapter.isFullyBacked());
        assertGe(adapter.backingBalance(), adapter.totalObligations());
    }

    function invariant_lockedMatchesObligations() public view {
        assertEq(adapter.lockedBalance(), adapter.totalObligations());
        assertEq(adapter.totalObligations(), adapter.totalEscrowed() + adapter.totalClaimable());
    }

    function invariant_shutdownZeroesAccounting() public view {
        if (adapter.shutdown()) {
            assertEq(adapter.totalEscrowed(), 0);
            assertEq(adapter.totalClaimable(), 0);
            assertEq(adapter.emergencyUnlockTime(), 0);
            assertEq(adapter.surplusBalance(), adapter.backingBalance());
        }
    }
}
