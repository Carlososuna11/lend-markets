// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.36;

import {ORACLE_PRICE_SCALE} from "@lido-lend/src/libraries/ConstantsLib.sol";

import {LidoLendDeployer} from "../../script/lib/LidoLendDeployer.sol";
import {SettlementConfig} from "../../src/types/SettlementTypes.sol";

import {LidoLendSetup} from "../setup/LidoLendSetup.sol";
import {MarketActions} from "../setup/MarketActions.sol";
import {MockERC20, MockPriceOracle} from "../setup/Mocks.sol";
import {Market} from "../setup/Types.sol";

/// @notice The exit must degrade gracefully: for any mix of free liquidity, queue depth, request size and
///         iteration cap, `fallbackExit` either succeeds or reverts with a documented custom error. An
///         arithmetic panic (underflow / div-by-zero / out-of-bounds) on a healthy market is a bug.
contract LiveExitGracefulTest is LidoLendSetup {
    using MarketActions for Market;

    uint256 internal constant PRICE = 1.252e36;

    address internal lender;
    address internal borrower;
    address internal sink;
    address internal receiver;

    function setUp() public {
        MockERC20 loan = new MockERC20("Loan", "LOAN", 18);
        MockERC20 collateral = new MockERC20("Collateral", "COLL", 18);
        LidoLendDeployer.DeployConfig memory cfg =
            _defaultConfig(address(loan), address(collateral), address(collateral));
        cfg.lltv = 0.98e18;
        _deployProtocol(cfg);

        Market storage m = protocol.markets[0];
        MockPriceOracle(address(m.oracle)).setPrice(PRICE);
        m.setSettlementConfig(
            SettlementConfig({
                sliceFloorBps: 100, sliceFloorAssets: 10 ether, fullCutBelowCollateral: 10 ether, ltvStepBps: 100
            })
        );

        lender = _actor("lender");
        borrower = _actor("borrower");
        sink = _actor("sink");
        receiver = _actor("receiver");

        _fund(m.loanToken, lender, 1_000 ether);
        m.vaultDeposit(lender, 1_000 ether);
    }

    function testFuzz_exitRevertsGracefully(uint96 collSeed, uint96 borrowSeed, uint96 sinkSeed, uint256 sharesSeed, uint8 iters)
        public
    {
        Market storage m = protocol.markets[0];

        // A queue entry with a real, cuttable position.
        uint256 coll = bound(collSeed, 10 ether, 400 ether);
        _fund(m.collateralToken, borrower, coll);
        m.supplyCollateral(borrower, coll);
        m.activateCollateral();
        uint256 capacity = coll * PRICE / ORACLE_PRICE_SCALE * 0.98e18 / 1e18;
        m.borrow(borrower, bound(borrowSeed, 1 ether, capacity * 99 / 100));

        // Free liquidity from zero to nearly everything.
        {
            uint256 free = m.core.market(m.id).totalSupplyAssets - m.core.market(m.id).totalBorrowAssets;
            if (free > 1) {
                uint256 sinkColl = bound(sinkSeed, 500 ether, 2_000 ether);
                _fund(m.collateralToken, sink, sinkColl);
                m.supplyCollateral(sink, sinkColl);
                m.activateCollateral();
                uint256 sinkCap = sinkColl * PRICE / ORACLE_PRICE_SCALE * 0.98e18 / 1e18;
                uint256 toBorrow = uint256(sinkSeed) % (free);
                // Stay clear of the exact capacity, where the controller's floor rounding can tip the core check.
                if (toBorrow + 1e18 > sinkCap) toBorrow = sinkCap > 1e18 ? sinkCap - 1e18 : 0;
                if (toBorrow > 0) m.borrow(sink, toBorrow);
            }
        }

        uint256 shares = bound(sharesSeed, 1, m.vault.balanceOf(lender));
        (uint256 assetsBefore, uint256 supplyBefore) = (m.vault.totalAssets(), m.vault.totalSupply());
        uint256 maxIters = uint256(iters) % 6;

        vm.prank(lender);
        try m.vault.fallbackExit(shares, receiver, lender, maxIters) returns (
            uint256 sharesBurned, uint256, uint256 seized, uint256 canceled
        ) {
            assertLe(sharesBurned, shares, "burned more than asked");
            assertGe(
                m.vault.totalAssets() * supplyBefore,
                assetsBefore * m.vault.totalSupply(),
                "remaining holders never lose value"
            );
            if (canceled != 0) assertGt(seized, 0, "canceled debt must seize collateral");
        } catch (bytes memory err) {
            bytes4 sel = err.length >= 4 ? bytes4(err) : bytes4(0);
            // Documented failure modes only; 0x4e487b71 would be an arithmetic panic or a bad index.
            assertTrue(
                sel == bytes4(keccak256("ZeroShares()")) || sel == bytes4(keccak256("NothingSettled()"))
                    || sel == bytes4(keccak256("ZeroMorphoSupplyShares()"))
                    || sel == bytes4(keccak256("ExceededBalance(address,uint256,uint256)")),
                string(abi.encodePacked("unexpected revert selector ", sel))
            );
        }
    }
}
