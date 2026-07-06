// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { Test } from "forge-std/Test.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import { IndexVault } from "src/IndexVault.sol";
import { AssetRegistry } from "src/AssetRegistry.sol";
import { MarketCapMethodology } from "src/methodology/MarketCapMethodology.sol";
import { ISupplyOracle } from "src/interfaces/ISupplyOracle.sol";
import { GPv2Order } from "src/libraries/GPv2Order.sol";
import { Rebalancer } from "src/rebalancer/Rebalancer.sol";
import { MockAggregator } from "test/mocks/MockAggregator.sol";
import { MockSupplyOracle } from "test/mocks/MockSupplyOracle.sol";

interface ICoWSettlement {
    function domainSeparator() external view returns (bytes32);
    function vaultRelayer() external view returns (address);
}

/// @notice Mainnet-fork proof: the rebalancer reconstructs the exact EIP-712
/// digest the real GPv2Settlement verifies against, and binds to the real
/// relayer. This is the make-or-break check that our order encoding hashes
/// byte-for-byte to what CoW verifies on-chain. Requires a mainnet RPC; run with
/// `forge test --match-path '*RebalancerFork*'` against the `mainnet` endpoint.
contract RebalancerForkTest is Test {
    // Canonical CoW deployments (same address across chains).
    address internal constant SETTLEMENT = 0x9008D19f58AAbD9eD0D60971565AA8510560ab41;
    address internal constant RELAYER = 0xC92E8bdf79f0507f65a392b0ab4667716BFE0110;
    address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;

    uint48 internal constant HEARTBEAT = 1 days;
    uint256 internal constant SLIPPAGE_BPS = 100;

    AssetRegistry internal registry;
    Rebalancer internal rebalancer;

    function setUp() public {
        vm.createSelectFork("mainnet");

        registry = new AssetRegistry(address(this));
        registry.setUsdcFeed(USDC, address(new MockAggregator(8, 1e8)), HEARTBEAT);
        registry.registerAsset(WETH, address(new MockAggregator(8, 2000e8)), HEARTBEAT);

        MockSupplyOracle supplyOracle = new MockSupplyOracle();
        MarketCapMethodology methodology =
            new MarketCapMethodology(registry, ISupplyOracle(address(supplyOracle)), address(this));

        IndexVault vault = new IndexVault(IERC20(USDC), registry, makeAddr("keeper"), address(this));

        rebalancer = new Rebalancer(
            vault, methodology, registry, USDC, SETTLEMENT, makeAddr("keeper"), SLIPPAGE_BPS, 1 hours, 7 days, 200, 500
        );
    }

    /// @notice The rebalancer bound to the real settlement's domain and relayer.
    function test_Fork_BindsRealDomainAndRelayer() public view {
        bytes32 real = ICoWSettlement(SETTLEMENT).domainSeparator();
        assertEq(rebalancer.DOMAIN_SEPARATOR(), real, "rebalancer domain separator != real settlement");
        assertEq(rebalancer.RELAYER(), RELAYER, "rebalancer relayer != real vault relayer");
        assertEq(ICoWSettlement(SETTLEMENT).vaultRelayer(), RELAYER, "unexpected real relayer");
    }

    /// @notice The digest the rebalancer computes equals the digest computed from
    /// the real settlement's domain separator: our order encoding hashes
    /// byte-for-byte to what CoW verifies on-chain.
    function test_Fork_DigestMatchesRealSettlement() public view {
        GPv2Order.Data memory order =
            rebalancer.buildSellOrder(WETH, 1e18, uint32(block.timestamp + 1 hours), bytes32("epoch1"));

        bytes32 viaRebalancer = rebalancer.orderDigest(order);
        bytes32 viaRealDomain = GPv2Order.hash(order, ICoWSettlement(SETTLEMENT).domainSeparator());

        assertEq(viaRebalancer, viaRealDomain, "rebalancer digest != real-domain digest");
    }

    /// @notice The independently recomputed EIP-712 domain separator (chainId 1,
    /// verifyingContract = settlement, name "Gnosis Protocol", version "v2")
    /// matches what the live contract returns.
    function test_Fork_DomainSeparatorFormula() public view {
        bytes32 expected = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("Gnosis Protocol"),
                keccak256("v2"),
                block.chainid,
                SETTLEMENT
            )
        );
        assertEq(ICoWSettlement(SETTLEMENT).domainSeparator(), expected, "domain formula mismatch");
        assertEq(block.chainid, 1, "not forking mainnet");
    }
}
