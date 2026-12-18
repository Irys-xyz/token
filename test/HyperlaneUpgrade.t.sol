// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { Initializable } from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import { PausableUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import { OwnableUpgradeable } from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";

import { TestHelperOz5 } from "@layerzerolabs/test-devtools-evm-foundry/contracts/TestHelperOz5.sol";
import { OptionsBuilder } from "@layerzerolabs/oapp-evm/contracts/oapp/libs/OptionsBuilder.sol";
import { SendParam, MessagingFee } from "@layerzerolabs/oft-evm/contracts/interfaces/IOFT.sol";

import { IrysOFT } from "../contracts/IrysOFT.sol";
import { IrysNativeOFTAdapter } from "../contracts/IrysNativeOFTAdapter.sol";
import { IrysOFTV2 } from "../contracts/IrysOFTV2.sol";
import { IrysNativeOFTAdapterV2 } from "../contracts/IrysNativeOFTAdapterV2.sol";
import { RevertingMsgInspector } from "../contracts/RevertingMsgInspector.sol";
import { HyperlaneTokenRouterUpgradeable } from "../contracts/hyperlane/HyperlaneTokenRouterUpgradeable.sol";
import { Quote } from "../contracts/hyperlane/interfaces/ITokenBridge.sol";
import { StandardHookMetadata } from "../contracts/hyperlane/libs/StandardHookMetadata.sol";
import { TokenMessage } from "../contracts/hyperlane/libs/TokenMessage.sol";

import { MockHyperlaneMailbox, MockHyperlaneHook, MockHyperlaneIsm } from "./mocks/MockHyperlaneMailbox.sol";

contract RejectsNativeReceiver {
    bool public acceptNative;

    function setAccept(bool _accept) external {
        acceptNative = _accept;
    }

    function triggerClaimTo(IrysNativeOFTAdapterV2 adapter, address payable to) external {
        adapter.claimTo(to);
    }

    function triggerClaim(IrysNativeOFTAdapterV2 adapter) external {
        adapter.claim();
    }

    function sendWithCustomRefund(
        IrysNativeOFTAdapterV2 adapter,
        uint32 dst,
        bytes32 recipient,
        uint256 amount,
        uint256 gasLimit,
        address refundAddr,
        address hook
    ) external payable returns (bytes32) {
        bytes memory meta = StandardHookMetadata.formatMetadata(0, gasLimit, refundAddr);
        return adapter.transferRemote{ value: msg.value }(dst, recipient, amount, meta, hook);
    }

    receive() external payable {
        require(acceptNative, "REJECT_NATIVE");
    }
}

/// @title HyperlaneUpgradeTest
/// @notice End-to-end tests for V1->V2 in-place UUPS upgrade (Irys L1 lockbox + ETH OFT + BSC OFT),
///         RevertingMsgInspector zero-freeze LZ drain, 6-pathway Hyperlane bridging, and security invariants.
contract HyperlaneUpgradeTest is TestHelperOz5 {
    using OptionsBuilder for bytes;

    // LayerZero EIDs
    uint32 private constant LZ_IRYS_EID = 1;
    uint32 private constant LZ_ETH_EID = 2;
    uint32 private constant LZ_BSC_EID = 3;

    // Hyperlane Domains (canonical chain IDs)
    uint32 private constant HL_IRYS_DOMAIN = 3282;
    uint32 private constant HL_ETH_DOMAIN = 1;
    uint32 private constant HL_BSC_DOMAIN = 56;

    uint256 private constant DEFAULT_GAS = 200_000;

    address private safe = makeAddr("safe");
    address private alice = makeAddr("alice");
    address private bob = makeAddr("bob");
    address private attacker = makeAddr("attacker");

    // Live proxy addresses (stay constant across V1 -> V2 upgrade)
    address payable private irysProxyAddr;
    address private ethProxyAddr;
    address private bscProxyAddr;

    // Hyperlane infrastructure per chain
    MockHyperlaneMailbox private irysMailbox;
    MockHyperlaneMailbox private ethMailbox;
    MockHyperlaneMailbox private bscMailbox;

    MockHyperlaneHook private irysHook;
    MockHyperlaneHook private ethHook;
    MockHyperlaneHook private bscHook;

    MockHyperlaneIsm private irysIsm;
    MockHyperlaneIsm private ethIsm;
    MockHyperlaneIsm private bscIsm;

    RejectsNativeReceiver private stuckRecipient;

    function setUp() public override {
        super.setUp();
        setUpEndpoints(3, LibraryType.UltraLightNode);

        vm.deal(safe, 10_000 ether);
        vm.deal(alice, 1_000 ether);
        vm.deal(bob, 1_000 ether);
        vm.deal(attacker, 100 ether);

        // 1. Deploy V1 proxies (Irys lockbox + ETH OFT + BSC OFT)
        IrysNativeOFTAdapter irysV1Impl = new IrysNativeOFTAdapter(address(endpoints[LZ_IRYS_EID]));
        ERC1967Proxy irysProxy = new ERC1967Proxy(
            address(irysV1Impl),
            abi.encodeCall(IrysNativeOFTAdapter.initialize, (safe))
        );
        irysProxyAddr = payable(address(irysProxy));

        IrysOFT ethV1Impl = new IrysOFT(address(endpoints[LZ_ETH_EID]));
        ERC1967Proxy ethProxy = new ERC1967Proxy(
            address(ethV1Impl),
            abi.encodeCall(IrysOFT.initialize, ("Irys", "IRYS", safe, 1_000 ether))
        );
        ethProxyAddr = address(ethProxy);

        IrysOFT bscV1Impl = new IrysOFT(address(endpoints[LZ_BSC_EID]));
        ERC1967Proxy bscProxy = new ERC1967Proxy(
            address(bscV1Impl),
            abi.encodeCall(IrysOFT.initialize, ("Irys", "IRYS", safe, 500 ether))
        );
        bscProxyAddr = address(bscProxy);

        // Wire LayerZero V1 peers across all 3 chains and seed Irys escrow to match 1,500 ether remote supply
        vm.startPrank(safe);
        IrysNativeOFTAdapter(irysProxyAddr).seedEscrow{ value: 1_500 ether }();
        IrysNativeOFTAdapter(irysProxyAddr).setPeer(LZ_ETH_EID, addressToBytes32(ethProxyAddr));
        IrysNativeOFTAdapter(irysProxyAddr).setPeer(LZ_BSC_EID, addressToBytes32(bscProxyAddr));

        IrysOFT(ethProxyAddr).setPeer(LZ_IRYS_EID, addressToBytes32(irysProxyAddr));
        IrysOFT(ethProxyAddr).setPeer(LZ_BSC_EID, addressToBytes32(bscProxyAddr));

        IrysOFT(bscProxyAddr).setPeer(LZ_IRYS_EID, addressToBytes32(irysProxyAddr));
        IrysOFT(bscProxyAddr).setPeer(LZ_ETH_EID, addressToBytes32(ethProxyAddr));

        // Seed user balances & approvals prior to upgrade
        IrysOFT(ethProxyAddr).transfer(alice, 200 ether);
        IrysOFT(bscProxyAddr).transfer(bob, 100 ether);
        vm.stopPrank();

        vm.prank(alice);
        IrysOFT(ethProxyAddr).approve(bob, 50 ether);

        // 2. Deploy Hyperlane Mailboxes, Hooks, ISMs for all 3 domains
        irysIsm = new MockHyperlaneIsm();
        ethIsm = new MockHyperlaneIsm();
        bscIsm = new MockHyperlaneIsm();

        irysHook = new MockHyperlaneHook();
        ethHook = new MockHyperlaneHook();
        bscHook = new MockHyperlaneHook();

        irysMailbox = new MockHyperlaneMailbox(HL_IRYS_DOMAIN, address(irysIsm), address(irysHook));
        ethMailbox = new MockHyperlaneMailbox(HL_ETH_DOMAIN, address(ethIsm), address(ethHook));
        bscMailbox = new MockHyperlaneMailbox(HL_BSC_DOMAIN, address(bscIsm), address(bscHook));

        irysMailbox.addRemoteMailbox(HL_ETH_DOMAIN, ethMailbox);
        irysMailbox.addRemoteMailbox(HL_BSC_DOMAIN, bscMailbox);
        ethMailbox.addRemoteMailbox(HL_IRYS_DOMAIN, irysMailbox);
        ethMailbox.addRemoteMailbox(HL_BSC_DOMAIN, bscMailbox);
        bscMailbox.addRemoteMailbox(HL_IRYS_DOMAIN, irysMailbox);
        bscMailbox.addRemoteMailbox(HL_ETH_DOMAIN, ethMailbox);

        stuckRecipient = new RejectsNativeReceiver();
    }

    // ============ Helpers ============

    function _upgradeAllToV2() internal {
        IrysNativeOFTAdapterV2 irysV2Impl = new IrysNativeOFTAdapterV2(address(irysMailbox));
        IrysOFTV2 ethV2Impl = new IrysOFTV2(address(ethMailbox));
        IrysOFTV2 bscV2Impl = new IrysOFTV2(address(bscMailbox));

        uint32[] memory irysDomains = new uint32[](2);
        bytes32[] memory irysRouters = new bytes32[](2);
        uint256[] memory irysGas = new uint256[](2);
        irysDomains[0] = HL_ETH_DOMAIN;
        irysDomains[1] = HL_BSC_DOMAIN;
        irysRouters[0] = addressToBytes32(ethProxyAddr);
        irysRouters[1] = addressToBytes32(bscProxyAddr);
        irysGas[0] = DEFAULT_GAS;
        irysGas[1] = DEFAULT_GAS;

        uint32[] memory ethDomains = new uint32[](2);
        bytes32[] memory ethRouters = new bytes32[](2);
        uint256[] memory ethGas = new uint256[](2);
        ethDomains[0] = HL_IRYS_DOMAIN;
        ethDomains[1] = HL_BSC_DOMAIN;
        ethRouters[0] = addressToBytes32(irysProxyAddr);
        ethRouters[1] = addressToBytes32(bscProxyAddr);
        ethGas[0] = DEFAULT_GAS;
        ethGas[1] = DEFAULT_GAS;

        uint32[] memory bscDomains = new uint32[](2);
        bytes32[] memory bscRouters = new bytes32[](2);
        uint256[] memory bscGas = new uint256[](2);
        bscDomains[0] = HL_IRYS_DOMAIN;
        bscDomains[1] = HL_ETH_DOMAIN;
        bscRouters[0] = addressToBytes32(irysProxyAddr);
        bscRouters[1] = addressToBytes32(ethProxyAddr);
        bscGas[0] = DEFAULT_GAS;
        bscGas[1] = DEFAULT_GAS;

        vm.startPrank(safe);
        // Sever LZ peers before upgrading
        IrysNativeOFTAdapter(irysProxyAddr).setPeer(LZ_ETH_EID, bytes32(0));
        IrysNativeOFTAdapter(irysProxyAddr).setPeer(LZ_BSC_EID, bytes32(0));
        IrysOFT(ethProxyAddr).setPeer(LZ_IRYS_EID, bytes32(0));
        IrysOFT(ethProxyAddr).setPeer(LZ_BSC_EID, bytes32(0));
        IrysOFT(bscProxyAddr).setPeer(LZ_IRYS_EID, bytes32(0));
        IrysOFT(bscProxyAddr).setPeer(LZ_ETH_EID, bytes32(0));

        // Atomic UUPS upgrades + initializeV2
        IrysNativeOFTAdapter(irysProxyAddr).upgradeToAndCall(
            address(irysV2Impl),
            abi.encodeCall(
                IrysNativeOFTAdapterV2.initializeV2,
                (address(irysHook), address(irysIsm), irysDomains, irysRouters, irysGas)
            )
        );
        IrysOFT(ethProxyAddr).upgradeToAndCall(
            address(ethV2Impl),
            abi.encodeCall(
                IrysOFTV2.initializeV2,
                (address(ethHook), address(ethIsm), ethDomains, ethRouters, ethGas)
            )
        );
        IrysOFT(bscProxyAddr).upgradeToAndCall(
            address(bscV2Impl),
            abi.encodeCall(
                IrysOFTV2.initializeV2,
                (address(bscHook), address(bscIsm), bscDomains, bscRouters, bscGas)
            )
        );
        vm.stopPrank();
    }

    // ============ ERC-7201 Namespace Verification ============

    function test_erc7201NamespaceSlotMatchesFormula() public pure {
        bytes32 computed = keccak256(abi.encode(uint256(keccak256("irys.storage.HyperlaneRouter")) - 1)) &
            ~bytes32(uint256(0xff));
        assertEq(computed, 0xef1bd5351f6407f95d6511d09de1ce7952b5736368ed2ed3699452f215376300);

        // Verify StandardHookMetadata aligned encoding matches abi.encodePacked and stays within allocated 128 bytes
        uint256 fmpBefore;
        assembly {
            fmpBefore := mload(0x40)
            mstore(add(fmpBefore, 128), not(0))
        }
        bytes memory encoded = StandardHookMetadata.formatMetadata(123, 200_000, address(0xBEEF));
        uint256 fmpAfter;
        bytes32 sentinelAfter;
        assembly {
            fmpAfter := mload(0x40)
            sentinelAfter := mload(fmpAfter)
        }
        bytes memory packed = abi.encodePacked(uint16(1), uint256(123), uint256(200_000), address(0xBEEF));
        assertEq(encoded.length, 86);
        assertEq(keccak256(encoded), keccak256(packed));
        assertEq(fmpAfter - fmpBefore, 128);
        assertEq(sentinelAfter, bytes32(type(uint256).max));
    }

    // ============ Phase 5 Cutover: RevertingMsgInspector Drain Without Freeze ============

    function test_revertingMsgInspectorHaltsLzSendWithoutFreezingErc20OrInboundDrain() public {
        bytes memory options = OptionsBuilder.newOptions().addExecutorLzReceiveOption(200_000, 0);

        // 1. Alice starts an in-flight LZ transfer ETH -> Irys (to stuckRecipient so it queues into claimable!)
        SendParam memory inFlightParam = SendParam({
            dstEid: LZ_IRYS_EID,
            to: addressToBytes32(address(stuckRecipient)),
            amountLD: 10 ether,
            minAmountLD: 10 ether,
            extraOptions: options,
            composeMsg: "",
            oftCmd: ""
        });
        MessagingFee memory lzFee = IrysOFT(ethProxyAddr).quoteSend(inFlightParam, false);
        vm.prank(alice);
        IrysOFT(ethProxyAddr).send{ value: lzFee.nativeFee }(inFlightParam, lzFee, alice);

        // 2. Attach RevertingMsgInspector on ETH and Irys to halt new outbound LZ sends
        RevertingMsgInspector inspector = new RevertingMsgInspector();
        vm.startPrank(safe);
        IrysOFT(ethProxyAddr).setMsgInspector(address(inspector));
        IrysNativeOFTAdapter(irysProxyAddr).setMsgInspector(address(inspector));
        vm.stopPrank();

        // 3. New outbound LZ sends revert on both ETH OFT and Irys lockbox
        vm.prank(alice);
        vm.expectRevert(RevertingMsgInspector.OutboundBridgingHalted.selector);
        IrysOFT(ethProxyAddr).send{ value: lzFee.nativeFee }(inFlightParam, lzFee, alice);

        SendParam memory irysOutParam = SendParam({
            dstEid: LZ_ETH_EID,
            to: addressToBytes32(alice),
            amountLD: 5 ether,
            minAmountLD: 5 ether,
            extraOptions: options,
            composeMsg: "",
            oftCmd: ""
        });
        vm.prank(alice);
        vm.expectRevert(RevertingMsgInspector.OutboundBridgingHalted.selector);
        IrysNativeOFTAdapter(irysProxyAddr).send{ value: 5 ether + lzFee.nativeFee }(irysOutParam, lzFee, alice);

        // 4. ERC-20 transfers & transferFrom on ETH continue uninterrupted (zero DEX/CEX freeze!)
        vm.prank(alice);
        assertTrue(IrysOFT(ethProxyAddr).transfer(bob, 5 ether));
        assertEq(IrysOFT(ethProxyAddr).balanceOf(bob), 5 ether);

        // 5. In-flight LZ packet still delivers to Irys lockbox and queues in claimable[]
        verifyPackets(LZ_IRYS_EID, addressToBytes32(irysProxyAddr));
        assertEq(IrysNativeOFTAdapter(irysProxyAddr).claimable(address(stuckRecipient)), 10 ether);
        assertEq(IrysNativeOFTAdapter(irysProxyAddr).totalClaimable(), 10 ether);
        assertEq(IrysNativeOFTAdapter(irysProxyAddr).totalEscrowed(), 1_490 ether);

        // 6. Rollback works cleanly by clearing msgInspector
        vm.prank(safe);
        IrysOFT(ethProxyAddr).setMsgInspector(address(0));
        vm.prank(alice);
        IrysOFT(ethProxyAddr).send{ value: lzFee.nativeFee }(inFlightParam, lzFee, alice);
        verifyPackets(LZ_IRYS_EID, addressToBytes32(irysProxyAddr));
        assertEq(IrysNativeOFTAdapter(irysProxyAddr).claimable(address(stuckRecipient)), 20 ether);
    }

    // ============ In-Place V1 -> V2 State Preservation ============

    function test_inPlaceUpgradePreservesAllStateAcrossAllThreeProxies() public {
        // Create pending ownership transfers & a pre-upgrade queued claim on Irys lockbox
        bytes memory options = OptionsBuilder.newOptions().addExecutorLzReceiveOption(200_000, 0);
        SendParam memory toStuck = SendParam({
            dstEid: LZ_IRYS_EID,
            to: addressToBytes32(address(stuckRecipient)),
            amountLD: 12 ether,
            minAmountLD: 12 ether,
            extraOptions: options,
            composeMsg: "",
            oftCmd: ""
        });
        MessagingFee memory lzFee = IrysOFT(ethProxyAddr).quoteSend(toStuck, false);
        vm.prank(alice);
        IrysOFT(ethProxyAddr).send{ value: lzFee.nativeFee }(toStuck, lzFee, alice);
        verifyPackets(LZ_IRYS_EID, addressToBytes32(irysProxyAddr));

        address pendingCandidate = makeAddr("pendingCandidate");
        vm.startPrank(safe);
        IrysOFT(ethProxyAddr).transferOwnership(pendingCandidate);
        IrysNativeOFTAdapter(irysProxyAddr).transferOwnership(pendingCandidate);
        vm.stopPrank();

        // Snapshot pre-upgrade state
        uint256 ethSupplyBefore = IrysOFT(ethProxyAddr).totalSupply();
        uint256 ethAliceBefore = IrysOFT(ethProxyAddr).balanceOf(alice);
        uint256 ethAllowanceBefore = IrysOFT(ethProxyAddr).allowance(alice, bob);
        uint256 bscSupplyBefore = IrysOFT(bscProxyAddr).totalSupply();
        uint256 bscBobBefore = IrysOFT(bscProxyAddr).balanceOf(bob);
        uint256 irysEscrowBefore = IrysNativeOFTAdapter(irysProxyAddr).totalEscrowed();
        uint256 irysClaimableBefore = IrysNativeOFTAdapter(irysProxyAddr).totalClaimable();
        uint256 irysBalBefore = irysProxyAddr.balance;

        // Perform V1 -> V2 in-place upgrades
        _upgradeAllToV2();

        // Verify ETH IrysOFTV2 state preserved
        IrysOFTV2 ethV2 = IrysOFTV2(ethProxyAddr);
        assertEq(ethV2.name(), "Irys");
        assertEq(ethV2.symbol(), "IRYS");
        assertEq(ethV2.decimals(), 18);
        assertEq(ethV2.owner(), safe);
        assertEq(ethV2.pendingOwner(), pendingCandidate);
        assertFalse(ethV2.paused());
        assertEq(ethV2.totalSupply(), ethSupplyBefore);
        assertEq(ethV2.balanceOf(alice), ethAliceBefore);
        assertEq(ethV2.allowance(alice, bob), ethAllowanceBefore);
        assertEq(ethV2.token(), ethProxyAddr);
        assertEq(ethV2.localDomain(), HL_ETH_DOMAIN);
        assertEq(address(ethV2.mailbox()), address(ethMailbox));
        assertEq(address(ethV2.hook()), address(ethHook));
        assertEq(address(ethV2.interchainSecurityModule()), address(ethIsm));
        assertEq(ethV2.domains().length, 2);

        // Verify BSC IrysOFTV2 state preserved
        IrysOFTV2 bscV2 = IrysOFTV2(bscProxyAddr);
        assertEq(bscV2.name(), "Irys");
        assertEq(bscV2.symbol(), "IRYS");
        assertEq(bscV2.owner(), safe);
        assertEq(bscV2.totalSupply(), bscSupplyBefore);
        assertEq(bscV2.balanceOf(bob), bscBobBefore);

        // Verify Irys L1 IrysNativeOFTAdapterV2 state preserved
        IrysNativeOFTAdapterV2 irysV2 = IrysNativeOFTAdapterV2(irysProxyAddr);
        assertEq(irysV2.owner(), safe);
        assertEq(irysV2.pendingOwner(), pendingCandidate);
        assertFalse(irysV2.paused());
        assertFalse(irysV2.shutdown());
        assertEq(irysV2.totalEscrowed(), irysEscrowBefore);
        assertEq(irysV2.totalClaimable(), irysClaimableBefore);
        assertEq(irysV2.claimable(address(stuckRecipient)), 12 ether);
        assertEq(irysV2.backingBalance(), irysBalBefore);
        assertTrue(irysV2.isFullyBacked());
        assertEq(irysV2.token(), address(0));
        assertEq(irysV2.localDomain(), HL_IRYS_DOMAIN);

        // Pre-upgrade queued claim remains claimable via V2 claimTo()
        uint256 bobEthBefore = bob.balance;
        stuckRecipient.triggerClaimTo(irysV2, payable(bob));
        assertEq(bob.balance, bobEthBefore + 12 ether);
        assertEq(irysV2.totalClaimable(), 0);
        assertEq(irysV2.claimable(address(stuckRecipient)), 0);

        // Re-initializing V2 reverts
        uint32[] memory emptyD = new uint32[](0);
        bytes32[] memory emptyR = new bytes32[](0);
        uint256[] memory emptyG = new uint256[](0);
        vm.startPrank(safe);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        ethV2.initializeV2(address(ethHook), address(ethIsm), emptyD, emptyR, emptyG);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        irysV2.initializeV2(address(irysHook), address(irysIsm), emptyD, emptyR, emptyG);
        vm.stopPrank();
    }

    // ============ All 6 Directional Hyperlane Pathways + Full 18-Decimal Precision ============

    function test_allSixPathwaysWithFull18DecimalPrecision() public {
        _upgradeAllToV2();

        IrysNativeOFTAdapterV2 irysV2 = IrysNativeOFTAdapterV2(irysProxyAddr);
        IrysOFTV2 ethV2 = IrysOFTV2(ethProxyAddr);
        IrysOFTV2 bscV2 = IrysOFTV2(bscProxyAddr);

        // Sub-1e12 dust wei works seamlessly (no LayerZero sharedDecimals=6 truncation!)
        uint256 dustAmount = 1.234567890123456789 ether;

        // 1. Irys -> ETH
        {
            Quote[] memory irysToEthQuote = irysV2.quoteTransferRemote(HL_ETH_DOMAIN, addressToBytes32(alice), dustAmount);
            assertEq(irysToEthQuote.length, 1);
            assertEq(irysToEthQuote[0].token, address(0));
            assertEq(irysToEthQuote[0].amount, irysV2.quoteGasPayment(HL_ETH_DOMAIN) + dustAmount);

            uint256 aliceNativeBefore = alice.balance;
            uint256 ethAliceBefore = ethV2.balanceOf(alice);
            // Overpay by 0.5 ether to verify IGP refund back to alice
            vm.prank(alice);
            irysV2.transferRemote{ value: irysToEthQuote[0].amount + 0.5 ether }(
                HL_ETH_DOMAIN,
                addressToBytes32(alice),
                dustAmount
            );
            assertEq(alice.balance, aliceNativeBefore - irysToEthQuote[0].amount);
            irysMailbox.deliverNext();
            assertEq(ethV2.balanceOf(alice), ethAliceBefore + dustAmount);
            assertEq(ethV2.totalSupply() + bscV2.totalSupply(), irysV2.totalEscrowed());
        }

        // 2. ETH -> BSC
        {
            Quote[] memory ethToBscQuote = ethV2.quoteTransferRemote(HL_BSC_DOMAIN, addressToBytes32(bob), dustAmount);
            assertEq(ethToBscQuote.length, 2);
            assertEq(ethToBscQuote[0].token, address(0));
            assertEq(ethToBscQuote[1].token, ethProxyAddr);
            assertEq(ethToBscQuote[1].amount, dustAmount);

            uint256 bscBobBefore = bscV2.balanceOf(bob);
            vm.prank(alice);
            ethV2.transferRemote{ value: ethToBscQuote[0].amount }(HL_BSC_DOMAIN, addressToBytes32(bob), dustAmount);
            ethMailbox.deliverNext();
            assertEq(bscV2.balanceOf(bob), bscBobBefore + dustAmount);
            assertEq(ethV2.totalSupply() + bscV2.totalSupply(), irysV2.totalEscrowed());
        }

        // 3. BSC -> ETH
        {
            uint256 fee = bscV2.quoteGasPayment(HL_ETH_DOMAIN);
            vm.prank(bob);
            bscV2.transferRemote{ value: fee }(HL_ETH_DOMAIN, addressToBytes32(bob), dustAmount);
            bscMailbox.deliverNext();
            assertEq(ethV2.balanceOf(bob), dustAmount);
            assertEq(ethV2.totalSupply() + bscV2.totalSupply(), irysV2.totalEscrowed());
        }

        // 4. ETH -> Irys
        {
            uint256 fee = ethV2.quoteGasPayment(HL_IRYS_DOMAIN);
            uint256 bobNativeBefore = bob.balance;
            vm.prank(bob);
            ethV2.transferRemote{ value: fee }(HL_IRYS_DOMAIN, addressToBytes32(bob), dustAmount);
            ethMailbox.deliverNext();
            assertEq(bob.balance, bobNativeBefore - fee + dustAmount);
            assertEq(ethV2.totalSupply() + bscV2.totalSupply(), irysV2.totalEscrowed());
        }

        // 5. Irys -> BSC
        {
            uint256 fee = irysV2.quoteGasPayment(HL_BSC_DOMAIN);
            vm.prank(bob);
            irysV2.transferRemote{ value: fee + dustAmount }(HL_BSC_DOMAIN, addressToBytes32(alice), dustAmount);
            irysMailbox.deliverNext();
            assertEq(bscV2.balanceOf(alice), dustAmount);
            assertEq(ethV2.totalSupply() + bscV2.totalSupply(), irysV2.totalEscrowed());
        }

        // 6. BSC -> Irys
        {
            uint256 fee = bscV2.quoteGasPayment(HL_IRYS_DOMAIN);
            uint256 aliceNativeBefore = alice.balance;
            vm.prank(alice);
            bscV2.transferRemote{ value: fee }(HL_IRYS_DOMAIN, addressToBytes32(alice), dustAmount);
            bscMailbox.deliverNext();
            assertEq(alice.balance, aliceNativeBefore - fee + dustAmount);
            assertEq(ethV2.totalSupply() + bscV2.totalSupply(), irysV2.totalEscrowed());
            assertTrue(irysV2.isFullyBacked());
        }
    }

    // ============ Custom Hook Metadata Refund for Non-Payable Contract Callers ============

    function test_contractCallerWithoutReceiveCanSpecifyCustomRefundAddress() public {
        _upgradeAllToV2();
        IrysNativeOFTAdapterV2 irysV2 = IrysNativeOFTAdapterV2(irysProxyAddr);

        uint256 amount = 3 ether;
        uint256 fee = irysV2.quoteGasPayment(HL_ETH_DOMAIN);
        uint256 overpay = 0.25 ether;
        vm.deal(address(stuckRecipient), amount + fee + overpay);

        uint256 bobBefore = bob.balance;
        stuckRecipient.sendWithCustomRefund{ value: amount + fee + overpay }(
            irysV2,
            HL_ETH_DOMAIN,
            addressToBytes32(alice),
            amount,
            DEFAULT_GAS,
            bob,
            address(irysHook)
        );
        assertEq(bob.balance, bobBefore + overpay);
        assertTrue(irysV2.isFullyBacked());
    }

    // ============ Security Guards & Access Control ============

    function test_zeroRecipientAndZeroAmountRejectedOnTransferRemote() public {
        _upgradeAllToV2();
        IrysOFTV2 ethV2 = IrysOFTV2(ethProxyAddr);
        IrysNativeOFTAdapterV2 irysV2 = IrysNativeOFTAdapterV2(irysProxyAddr);

        uint256 ethFee = ethV2.quoteGasPayment(HL_IRYS_DOMAIN);
        uint256 irysFee = irysV2.quoteGasPayment(HL_ETH_DOMAIN);

        vm.startPrank(alice);
        // Zero bytes32 recipient
        vm.expectRevert(HyperlaneTokenRouterUpgradeable.HyperlaneRouter__ZeroRecipient.selector);
        ethV2.transferRemote{ value: ethFee }(HL_IRYS_DOMAIN, bytes32(0), 1 ether);

        // Non-zero upper 12 bytes with zero lower 20 bytes (would truncate to address(0) on EVM)
        bytes32 dirtyZeroAddr = bytes32(uint256(1) << 160);
        vm.expectRevert(HyperlaneTokenRouterUpgradeable.HyperlaneRouter__ZeroRecipient.selector);
        ethV2.transferRemote{ value: ethFee }(HL_IRYS_DOMAIN, dirtyZeroAddr, 1 ether);

        vm.expectRevert(HyperlaneTokenRouterUpgradeable.HyperlaneRouter__ZeroRecipient.selector);
        irysV2.transferRemote{ value: irysFee + 1 ether }(HL_ETH_DOMAIN, dirtyZeroAddr, 1 ether);

        // Zero amount
        vm.expectRevert(HyperlaneTokenRouterUpgradeable.HyperlaneRouter__ZeroAmount.selector);
        ethV2.transferRemote{ value: ethFee }(HL_IRYS_DOMAIN, addressToBytes32(bob), 0);

        vm.expectRevert(HyperlaneTokenRouterUpgradeable.HyperlaneRouter__ZeroAmount.selector);
        irysV2.transferRemote{ value: irysFee }(HL_ETH_DOMAIN, addressToBytes32(bob), 0);
        vm.stopPrank();
    }

    function test_handleAccessControlAndPauseAndShortMessage() public {
        _upgradeAllToV2();
        IrysOFTV2 ethV2 = IrysOFTV2(ethProxyAddr);
        IrysNativeOFTAdapterV2 irysV2 = IrysNativeOFTAdapterV2(irysProxyAddr);

        bytes memory validMsg = TokenMessage.format(addressToBytes32(alice), 1 ether);

        // Non-mailbox caller reverts
        vm.prank(attacker);
        vm.expectRevert(
            abi.encodeWithSelector(HyperlaneTokenRouterUpgradeable.HyperlaneRouter__NotMailbox.selector, attacker)
        );
        ethV2.handle(HL_IRYS_DOMAIN, addressToBytes32(irysProxyAddr), validMsg);

        // Wrong remote router reverts
        bytes32 badSender = addressToBytes32(attacker);
        vm.prank(address(ethMailbox));
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperlaneTokenRouterUpgradeable.HyperlaneRouter__InvalidRemoteRouter.selector,
                HL_IRYS_DOMAIN,
                badSender
            )
        );
        ethV2.handle(HL_IRYS_DOMAIN, badSender, validMsg);

        // Short malformed message reverts
        vm.prank(address(ethMailbox));
        vm.expectRevert(abi.encodeWithSelector(TokenMessage.TokenMessage__InvalidLength.selector, 32));
        ethV2.handle(HL_IRYS_DOMAIN, addressToBytes32(irysProxyAddr), abi.encodePacked(addressToBytes32(alice)));

        // Paused ETH OFT blocks handle() and transferRemote()
        vm.prank(safe);
        ethV2.pause();

        vm.prank(address(ethMailbox));
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        ethV2.handle(HL_IRYS_DOMAIN, addressToBytes32(irysProxyAddr), validMsg);

        uint256 ethFee = ethV2.quoteGasPayment(HL_IRYS_DOMAIN);
        vm.prank(alice);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        ethV2.transferRemote{ value: ethFee }(HL_IRYS_DOMAIN, addressToBytes32(alice), 1 ether);

        // Paused Irys adapter blocks handle() and transferRemote()
        vm.prank(safe);
        irysV2.pause();

        vm.prank(address(irysMailbox));
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        irysV2.handle(HL_ETH_DOMAIN, addressToBytes32(ethProxyAddr), validMsg);

        uint256 irysFee = irysV2.quoteGasPayment(HL_ETH_DOMAIN);
        vm.prank(alice);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        irysV2.transferRemote{ value: irysFee + 1 ether }(HL_ETH_DOMAIN, addressToBytes32(alice), 1 ether);
    }

    function test_v2AcceptOwnershipWithoutLayerZeroDelegateAndEmergencyShutdown() public {
        _upgradeAllToV2();
        IrysNativeOFTAdapterV2 irysV2 = IrysNativeOFTAdapterV2(irysProxyAddr);

        // Two-step ownership works without LayerZero setDelegate
        address newSafe = makeAddr("newSafe");
        vm.prank(safe);
        irysV2.transferOwnership(newSafe);
        vm.prank(newSafe);
        irysV2.acceptOwnership();
        assertEq(irysV2.owner(), newSafe);
        assertEq(irysV2.pendingOwner(), address(0));

        // 2-day timelocked emergency withdrawal + permanent shutdown
        vm.prank(newSafe);
        irysV2.initiateEmergencyWithdrawal();
        assertTrue(irysV2.paused());
        assertTrue(irysV2.isEmergencyActive());

        vm.warp(block.timestamp + 2 days);
        uint256 newSafeBefore = newSafe.balance;
        uint256 drained = irysProxyAddr.balance;
        vm.prank(newSafe);
        irysV2.emergencyWithdraw();
        assertTrue(irysV2.shutdown());
        assertEq(newSafe.balance, newSafeBefore + drained);
        assertEq(irysV2.totalEscrowed(), 0);
        assertEq(irysV2.totalClaimable(), 0);

        // Bridging blocked permanently after shutdown
        uint256 fee = irysV2.quoteGasPayment(HL_ETH_DOMAIN);
        vm.prank(alice);
        vm.expectRevert(IrysNativeOFTAdapterV2.IrysNativeOFTAdapter__Shutdown.selector);
        irysV2.transferRemote{ value: fee + 1 ether }(HL_ETH_DOMAIN, addressToBytes32(alice), 1 ether);
    }

    function test_v2ImplementationDirectInitAndNonOwnerUpgradeBlocked() public {
        IrysOFTV2 ethV2Impl = new IrysOFTV2(address(ethMailbox));
        IrysNativeOFTAdapterV2 irysV2Impl = new IrysNativeOFTAdapterV2(address(irysMailbox));
        uint32[] memory d = new uint32[](0);
        bytes32[] memory r = new bytes32[](0);
        uint256[] memory g = new uint256[](0);

        // Prank address(0) (owner on bare impl) so onlyOwner passes and _disableInitializers() is reached
        vm.prank(address(0));
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        ethV2Impl.initializeV2(address(ethHook), address(ethIsm), d, r, g);

        vm.prank(address(0));
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        irysV2Impl.initializeV2(address(irysHook), address(irysIsm), d, r, g);

        // Non-owner cannot upgrade live proxy
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, attacker));
        IrysOFT(ethProxyAddr).upgradeToAndCall(address(ethV2Impl), "");
    }

    function test_interchainSecurityModuleRejectsZeroAndCodelessAtInitAndUpdate() public {
        IrysOFTV2 ethV2Impl = new IrysOFTV2(address(ethMailbox));
        uint32[] memory noDomains = new uint32[](0);
        bytes32[] memory noRouters = new bytes32[](0);
        uint256[] memory noGas = new uint256[](0);
        vm.prank(safe);
        vm.expectRevert(HyperlaneTokenRouterUpgradeable.HyperlaneRouter__InvalidIsm.selector);
        IrysOFT(ethProxyAddr).upgradeToAndCall(
            address(ethV2Impl),
            abi.encodeCall(IrysOFTV2.initializeV2, (address(ethHook), address(0), noDomains, noRouters, noGas))
        );

        address codeless = makeAddr("codelessIsm");
        vm.prank(safe);
        vm.expectRevert(HyperlaneTokenRouterUpgradeable.HyperlaneRouter__InvalidIsm.selector);
        IrysOFT(ethProxyAddr).upgradeToAndCall(
            address(ethV2Impl),
            abi.encodeCall(IrysOFTV2.initializeV2, (address(ethHook), codeless, noDomains, noRouters, noGas))
        );

        _upgradeAllToV2();
        HyperlaneTokenRouterUpgradeable[2] memory routers = [
            HyperlaneTokenRouterUpgradeable(irysProxyAddr),
            HyperlaneTokenRouterUpgradeable(ethProxyAddr)
        ];
        address[2] memory initialIsms = [address(irysIsm), address(ethIsm)];

        for (uint256 i = 0; i < routers.length; ++i) {
            vm.startPrank(safe);
            vm.expectRevert(HyperlaneTokenRouterUpgradeable.HyperlaneRouter__InvalidIsm.selector);
            routers[i].setInterchainSecurityModule(address(0));
            vm.expectRevert(HyperlaneTokenRouterUpgradeable.HyperlaneRouter__InvalidIsm.selector);
            routers[i].setInterchainSecurityModule(codeless);
            vm.stopPrank();
            assertEq(address(routers[i].interchainSecurityModule()), initialIsms[i]);

            MockHyperlaneIsm replacement = new MockHyperlaneIsm();
            vm.prank(safe);
            routers[i].setInterchainSecurityModule(address(replacement));
            assertEq(address(routers[i].interchainSecurityModule()), address(replacement));
        }
    }

    // ============ Fuzz Test: Round-Trip Conservation Across All 3 Chains ============

    function testFuzz_roundTripConservation(uint96 rawAmount) public {
        _upgradeAllToV2();

        uint256 amount = bound(uint256(rawAmount), 1, 100 ether);
        IrysNativeOFTAdapterV2 irysV2 = IrysNativeOFTAdapterV2(irysProxyAddr);
        IrysOFTV2 ethV2 = IrysOFTV2(ethProxyAddr);
        IrysOFTV2 bscV2 = IrysOFTV2(bscProxyAddr);

        uint256 initialEscrow = irysV2.totalEscrowed();

        // Irys -> ETH
        uint256 f1 = irysV2.quoteGasPayment(HL_ETH_DOMAIN);
        vm.prank(alice);
        irysV2.transferRemote{ value: f1 + amount }(HL_ETH_DOMAIN, addressToBytes32(alice), amount);
        irysMailbox.deliverNext();

        // ETH -> BSC
        uint256 f2 = ethV2.quoteGasPayment(HL_BSC_DOMAIN);
        vm.prank(alice);
        ethV2.transferRemote{ value: f2 }(HL_BSC_DOMAIN, addressToBytes32(alice), amount);
        ethMailbox.deliverNext();

        // BSC -> Irys
        uint256 f3 = bscV2.quoteGasPayment(HL_IRYS_DOMAIN);
        vm.prank(alice);
        bscV2.transferRemote{ value: f3 }(HL_IRYS_DOMAIN, addressToBytes32(alice), amount);
        bscMailbox.deliverNext();

        assertEq(irysV2.totalEscrowed(), initialEscrow);
        assertEq(ethV2.totalSupply() + bscV2.totalSupply(), irysV2.totalEscrowed());
        assertTrue(irysV2.isFullyBacked());
    }

    function test_nonAtomicUpgradeBlocksEnrollAndHandleUntilIsmSet() public {
        IrysOFTV2 ethV2Impl = new IrysOFTV2(address(ethMailbox));
        vm.prank(safe);
        IrysOFT(ethProxyAddr).upgradeToAndCall(address(ethV2Impl), "");

        IrysOFTV2 ethV2 = IrysOFTV2(ethProxyAddr);
        vm.prank(safe);
        vm.expectRevert(HyperlaneTokenRouterUpgradeable.HyperlaneRouter__InvalidIsm.selector);
        ethV2.enrollRemoteRouter(HL_IRYS_DOMAIN, addressToBytes32(irysProxyAddr));

        bytes memory body = TokenMessage.format(addressToBytes32(alice), 1 ether);
        vm.prank(address(ethMailbox));
        vm.expectRevert(HyperlaneTokenRouterUpgradeable.HyperlaneRouter__InvalidIsm.selector);
        ethV2.handle(HL_IRYS_DOMAIN, addressToBytes32(irysProxyAddr), body);
    }

    function test_fiveArgTransferRemoteRespectsConfiguredHook() public {
        _upgradeAllToV2();
        IrysOFTV2 ethV2 = IrysOFTV2(ethProxyAddr);
        MockHyperlaneHook customHook = new MockHyperlaneHook();
        bytes memory meta = StandardHookMetadata.formatMetadata(0, DEFAULT_GAS, bob);
        uint256 fee = ethV2.quoteGasPayment(HL_IRYS_DOMAIN);

        // Passing address(0) falls back to configured hook()
        vm.prank(alice);
        ethV2.transferRemote{ value: fee }(HL_IRYS_DOMAIN, addressToBytes32(bob), 1 ether, meta, address(0));

        // Passing a different hook while hook() is configured reverts
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperlaneTokenRouterUpgradeable.HyperlaneRouter__HookOverrideNotAllowed.selector,
                address(customHook),
                address(ethHook)
            )
        );
        ethV2.transferRemote{ value: fee }(HL_IRYS_DOMAIN, addressToBytes32(bob), 1 ether, meta, address(customHook));

        // When router hook is cleared, EOA hook reverts and contract hook succeeds
        vm.prank(safe);
        ethV2.setHook(address(0));
        address eoa = makeAddr("eoaHook");
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(HyperlaneTokenRouterUpgradeable.HyperlaneRouter__InvalidContract.selector, eoa)
        );
        ethV2.transferRemote{ value: fee }(HL_IRYS_DOMAIN, addressToBytes32(bob), 1 ether, meta, eoa);

        vm.prank(alice);
        ethV2.transferRemote{ value: fee }(HL_IRYS_DOMAIN, addressToBytes32(bob), 1 ether, meta, address(customHook));
    }

    function test_routerConfigGuardsAndUnenroll() public {
        IrysOFTV2 ethV2Impl = new IrysOFTV2(address(ethMailbox));
        uint32[] memory d1 = new uint32[](1);
        d1[0] = HL_IRYS_DOMAIN;
        bytes32[] memory r0 = new bytes32[](0);
        uint256[] memory g1 = new uint256[](1);
        g1[0] = DEFAULT_GAS;

        vm.prank(safe);
        vm.expectRevert(HyperlaneTokenRouterUpgradeable.HyperlaneRouter__ArrayLengthMismatch.selector);
        IrysOFT(ethProxyAddr).upgradeToAndCall(
            address(ethV2Impl),
            abi.encodeCall(IrysOFTV2.initializeV2, (address(ethHook), address(ethIsm), d1, r0, g1))
        );

        _upgradeAllToV2();
        IrysOFTV2 ethV2 = IrysOFTV2(ethProxyAddr);
        address eoa = makeAddr("eoa");

        vm.startPrank(safe);
        vm.expectRevert(
            abi.encodeWithSelector(HyperlaneTokenRouterUpgradeable.HyperlaneRouter__SelfDomain.selector, HL_ETH_DOMAIN)
        );
        ethV2.enrollRemoteRouter(HL_ETH_DOMAIN, addressToBytes32(irysProxyAddr));

        vm.expectRevert(HyperlaneTokenRouterUpgradeable.HyperlaneRouter__ZeroRouter.selector);
        ethV2.enrollRemoteRouter(999, bytes32(0));

        vm.expectRevert(HyperlaneTokenRouterUpgradeable.HyperlaneRouter__ArrayLengthMismatch.selector);
        ethV2.enrollRemoteRouters(d1, r0);

        vm.expectRevert(
            abi.encodeWithSelector(HyperlaneTokenRouterUpgradeable.HyperlaneRouter__InvalidContract.selector, eoa)
        );
        ethV2.setHook(eoa);

        ethV2.setDestinationGas(HL_IRYS_DOMAIN, 300_000);
        assertEq(ethV2.destinationGas(HL_IRYS_DOMAIN), 300_000);

        ethV2.unenrollRemoteRouter(HL_IRYS_DOMAIN);
        assertEq(ethV2.routers(HL_IRYS_DOMAIN), bytes32(0));
        assertEq(ethV2.destinationGas(HL_IRYS_DOMAIN), 0);
        vm.stopPrank();

        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperlaneTokenRouterUpgradeable.HyperlaneRouter__NoRouterEnrolled.selector,
                HL_IRYS_DOMAIN
            )
        );
        ethV2.transferRemote{ value: 1 ether }(HL_IRYS_DOMAIN, addressToBytes32(bob), 1 ether);
    }

    function test_v2AdapterUnderpaymentInsufficientEscrowQueueAndShutdownHandle() public {
        _upgradeAllToV2();
        IrysNativeOFTAdapterV2 irysV2 = IrysNativeOFTAdapterV2(irysProxyAddr);
        uint256 fee = irysV2.quoteGasPayment(HL_ETH_DOMAIN);

        // Underpayment reverts
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(
                IrysNativeOFTAdapterV2.IrysNativeOFTAdapter__InsufficientMessageValue.selector,
                fee + 1 ether - 1,
                fee + 1 ether
            )
        );
        irysV2.transferRemote{ value: fee + 1 ether - 1 }(HL_ETH_DOMAIN, addressToBytes32(alice), 1 ether);

        // Insufficient escrow reverts
        uint256 escrowed = irysV2.totalEscrowed();
        uint256 tooMuch = escrowed + 1;
        bytes memory bigMsg = TokenMessage.format(addressToBytes32(alice), tooMuch);
        vm.prank(address(irysMailbox));
        vm.expectRevert(
            abi.encodeWithSelector(
                IrysNativeOFTAdapterV2.IrysNativeOFTAdapter__InsufficientEscrow.selector,
                escrowed,
                tooMuch
            )
        );
        irysV2.handle(HL_ETH_DOMAIN, addressToBytes32(ethProxyAddr), bigMsg);

        // V2-originated failed push queues to claimable[], then claimFor() / claim() succeed
        RejectsNativeReceiver receiver = new RejectsNativeReceiver();
        bytes memory qMsg = TokenMessage.format(addressToBytes32(address(receiver)), 2 ether);
        vm.prank(address(irysMailbox));
        irysV2.handle(HL_ETH_DOMAIN, addressToBytes32(ethProxyAddr), qMsg);
        assertEq(irysV2.claimable(address(receiver)), 2 ether);

        receiver.setAccept(true);
        irysV2.claimFor(address(receiver));
        assertEq(address(receiver).balance, 2 ether);
        assertEq(irysV2.claimable(address(receiver)), 0);

        receiver.setAccept(false);
        vm.prank(address(irysMailbox));
        irysV2.handle(HL_ETH_DOMAIN, addressToBytes32(ethProxyAddr), qMsg);
        receiver.setAccept(true);
        receiver.triggerClaim(irysV2);
        assertEq(address(receiver).balance, 4 ether);

        // handle() reverts after shutdown
        vm.prank(safe);
        irysV2.initiateEmergencyWithdrawal();
        vm.warp(block.timestamp + 2 days);
        vm.prank(safe);
        irysV2.emergencyWithdraw();
        vm.prank(address(irysMailbox));
        vm.expectRevert(IrysNativeOFTAdapterV2.IrysNativeOFTAdapter__Shutdown.selector);
        irysV2.handle(HL_ETH_DOMAIN, addressToBytes32(ethProxyAddr), qMsg);
    }

    function testFuzz_standardHookMetadataMatchesPackedAndStaysInBounds(
        uint256 msgVal,
        uint256 gasLim,
        address refund
    ) public pure {
        uint256 fmpBefore;
        assembly {
            fmpBefore := mload(0x40)
            mstore(add(fmpBefore, 128), not(0))
        }
        bytes memory encoded = StandardHookMetadata.formatMetadata(msgVal, gasLim, refund);
        bytes32 sentinelAfter;
        assembly {
            sentinelAfter := mload(mload(0x40))
        }
        assertEq(keccak256(encoded), keccak256(abi.encodePacked(uint16(1), msgVal, gasLim, refund)));
        assertEq(sentinelAfter, bytes32(type(uint256).max));
    }
}
