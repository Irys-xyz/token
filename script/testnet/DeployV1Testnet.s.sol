// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import { Script, console } from "forge-std/Script.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { IrysOFT } from "../../contracts/IrysOFT.sol";
import { IrysNativeOFTAdapter } from "../../contracts/IrysNativeOFTAdapter.sol";

/// @title DeployV1Testnet
/// @notice Deploys a fresh V1 LayerZero proxy on Sepolia (11155111), BSC Testnet (97), or Irys Testnet (1270)
///         to rehearse the full V1 -> RevertingMsgInspector -> Hyperlane V2 upgrade lifecycle.
contract DeployV1Testnet is Script {
    // Canonical LayerZero V2 Testnet Endpoints
    address internal constant LZ_SEPOLIA = 0x6EDCE65403992e310A62460808c4b910D972f10f;
    address internal constant LZ_BSC_TESTNET = 0x6EDCE65403992e310A62460808c4b910D972f10f;
    address internal constant LZ_IRYS_TESTNET = 0x3aCAAf60502791D199a5a5F0B173D78229eBFe32;

    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(pk);
        address owner = vm.envOr("OWNER_ADDRESS", deployer);
        uint256 chainId = block.chainid;

        if (chainId == 1270) {
            _deployAdapterV1(pk, owner);
        } else if (chainId == 11155111 || chainId == 97) {
            _deployOftV1(pk, owner, chainId);
        } else {
            revert("Unsupported testnet chainId (expected 1270, 11155111, or 97)");
        }
    }

    function _deployAdapterV1(uint256 pk, address owner) internal {
        address lzEndpoint = vm.envOr("LZ_ENDPOINT", LZ_IRYS_TESTNET);
        uint256 seedWei = vm.envOr("SEED_ESCROW_WEI", uint256(0.05 ether));

        vm.startBroadcast(pk);
        IrysNativeOFTAdapter impl = new IrysNativeOFTAdapter(lzEndpoint);
        ERC1967Proxy proxy = new ERC1967Proxy(
            address(impl),
            abi.encodeCall(IrysNativeOFTAdapter.initialize, (owner))
        );
        IrysNativeOFTAdapter adapter = IrysNativeOFTAdapter(payable(address(proxy)));
        if (seedWei > 0 && owner == vm.addr(pk)) {
            adapter.seedEscrow{ value: seedWei }();
        }
        vm.stopBroadcast();

        require(adapter.owner() == owner, "owner mismatch");
        require(adapter.isFullyBacked(), "not fully backed");

        console.log("KIND=ADAPTER_V1");
        console.log("CHAIN_ID=", block.chainid);
        console.log("PROXY=", address(proxy));
        console.log("IMPL=", address(impl));
        console.log("LZ_ENDPOINT=", lzEndpoint);
        console.log("OWNER=", owner);
        console.log("TOTAL_ESCROWED=", adapter.totalEscrowed());
    }

    function _deployOftV1(uint256 pk, address owner, uint256 chainId) internal {
        address defaultEndpoint = chainId == 11155111 ? LZ_SEPOLIA : LZ_BSC_TESTNET;
        address lzEndpoint = vm.envOr("LZ_ENDPOINT", defaultEndpoint);
        string memory tokenName = vm.envOr("TESTNET_TOKEN_NAME", string("Irys Testnet"));
        string memory tokenSymbol = vm.envOr("TESTNET_TOKEN_SYMBOL", string("tIRYS"));
        uint256 defaultSupply = chainId == 11155111 ? 1_000_000 ether : 0;
        uint256 supply = vm.envOr("TESTNET_TOTAL_SUPPLY", defaultSupply);

        vm.startBroadcast(pk);
        IrysOFT impl = new IrysOFT(lzEndpoint);
        ERC1967Proxy proxy = new ERC1967Proxy(
            address(impl),
            abi.encodeCall(IrysOFT.initialize, (tokenName, tokenSymbol, owner, supply))
        );
        IrysOFT oft = IrysOFT(address(proxy));
        vm.stopBroadcast();

        require(oft.owner() == owner, "owner mismatch");
        require(oft.totalSupply() == supply, "supply mismatch");

        console.log("KIND=OFT_V1");
        console.log("CHAIN_ID=", chainId);
        console.log("PROXY=", address(proxy));
        console.log("IMPL=", address(impl));
        console.log("LZ_ENDPOINT=", lzEndpoint);
        console.log("OWNER=", owner);
        console.log("TOTAL_SUPPLY=", oft.totalSupply());
    }
}
