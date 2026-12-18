// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.36;

import {ORACLE_PRICE_SCALE} from "@lido-lend/src/libraries/ConstantsLib.sol";

import {LidoLendDeployer} from "../../script/lib/LidoLendDeployer.sol";
import {SettlementConfig, SettlementSlice} from "../../src/types/SettlementTypes.sol";

import {LidoLendSetup} from "../setup/LidoLendSetup.sol";
import {MarketActions} from "../setup/MarketActions.sol";
import {MockERC20, MockPriceOracle} from "../setup/Mocks.sol";
import {Market} from "../setup/Types.sol";
import {Market as Mkt} from "@lido-lend/src/interfaces/IMorpho.sol";

/// @notice A settlement slice is capped by the position's debt, never by its collateral value. On an underwater
///         position the cut prices more collateral than the borrower still holds, so the core rejects the settle
///         (`settlement exceeds collateral`) and the whole exit reverts, liquid leg included. For the personal
///         policy this is unconditional on bad debt: bringing any target LTV below 100% needs a debt closure
///         above the collateral value. For the queue policy the same happens whenever the policy slice reaches
///         the whole debt (the deployment's `sliceFloorAssets = 10e18` and the full-close promotion do exactly
///         that for ordinary-sized positions).
contract BadDebtSliceTest is LidoLendSetup {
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
        // Live-shaped policy: 1% debt floor, 10-token absolute floor, 10-token full-close floor, 1% LTV step.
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

        _fund(m.collateralToken, borrower, 12 ether);
        m.supplyCollateral(borrower, 12 ether);
        m.activateCollateral();
        uint256 debt = 12 ether * PRICE / ORACLE_PRICE_SCALE * 0.98e18 / 1e18;
        m.borrow(borrower, debt);

        // Drain the free liquidity so an exit has to settle.
        _fund(m.collateralToken, sink, 2_000 ether);
        m.supplyCollateral(sink, 2_000 ether);
        m.activateCollateral();
        m.borrow(sink, 1_000 ether - debt - 1 ether);
    }

    /// Control: solvent position, personal LTV set, the exit cuts it and closes it out.
    function test_control_solventRootCloses() public {
        Market storage m = protocol.markets[0];
        vm.prank(borrower);
        m.controller.setSettlementLtv(0.5e18);

        vm.prank(lender);
        (uint256 burned,, uint256 seized, uint256 canceled) = m.vault.fallbackExit(500 ether, receiver, lender, 1);
        assertGt(burned, 0);
        assertGt(seized, 0);
        assertGt(canceled, 0);
    }

    /// Personal path: a borrower at a personal LTV who goes underwater can no longer be settled at all.
    function test_underwaterPersonalSettleReverts() public {
        Market storage m = protocol.markets[0];
        vm.prank(borrower);
        m.controller.setSettlementLtv(0.5e18);
        MockPriceOracle(address(m.oracle)).setPrice(PRICE * 70 / 100);

        address[] memory list = new address[](1);
        list[0] = borrower;
        vm.prank(lender);
        vm.expectRevert(bytes("settlement exceeds collateral"));
        m.vault.settle(500 ether, list, receiver, lender);
    }

    /// Queue path: no personal LTV at all, the 10-token absolute floor makes the root cut the whole debt of an
    /// ordinary small position, and the exit reverts as a whole.
    function test_underwaterRootSettleReverts() public {
        Market storage m = protocol.markets[0];
        MockPriceOracle(address(m.oracle)).setPrice(PRICE * 70 / 100);

        (address root, SettlementSlice memory slice) = m.controller.nextSettlementBorrower(0);
        assertEq(root, borrower, "root");
        assertEq(slice.borrowShares, m.core.position(m.id, borrower).borrowShares, "quoted cut is the whole debt");

        vm.prank(lender);
        vm.expectRevert(bytes("settlement exceeds collateral"));
        m.vault.fallbackExit(500 ether, receiver, lender, 1);
    }

    /// The settle revert unwinds the exit's liquid leg too: the lender gets no liquidity either, although a
    /// covered part of the request could have been paid out.
    function test_liquidLegIsUnwoundWithTheSettle() public {
        Market storage m = protocol.markets[0];
        MockPriceOracle(address(m.oracle)).setPrice(PRICE * 70 / 100);

        Mkt memory mk = m.core.market(m.id);
        uint256 free = uint256(mk.totalSupplyAssets) - uint256(mk.totalBorrowAssets);
        assertGt(free, 0, "some liquidity is free");
        assertLe(free, 1 ether, "but far less than the request");

        uint256 sharesBefore = m.vault.balanceOf(lender);
        uint256 cashBefore = m.loanToken.balanceOf(receiver);

        vm.prank(lender);
        try m.vault.fallbackExit(500 ether, receiver, lender, 1) {
            fail();
        } catch (bytes memory err) {
            bytes memory body = new bytes(err.length - 4);
            for (uint256 i; i < body.length; ++i) body[i] = err[i + 4];
            assertEq(abi.decode(body, (string)), "settlement exceeds collateral");
        }

        assertEq(m.vault.balanceOf(lender), sharesBefore, "no shares burned");
        assertEq(m.loanToken.balanceOf(receiver), cashBefore, "no liquidity paid out");
    }

    /// Cleanup exists: liquidation seizes all the collateral, socializes the bad debt and empties the queue
    /// entry, after which exits settle again.
    function test_liquidationClearsTheBlock() public {
        Market storage m = protocol.markets[0];
        MockPriceOracle(address(m.oracle)).setPrice(PRICE * 70 / 100);

        address keeper = _actor("keeper");
        _fund(m.loanToken, keeper, 100 ether);
        vm.prank(keeper);
        m.loanToken.approve(address(m.core), type(uint256).max);

        uint256 collateral = m.core.position(m.id, borrower).collateral;
        m.liquidateBadDebt(keeper, borrower, collateral, 0);

        vm.prank(lender);
        (uint256 burned,,, uint256 canceled) = m.vault.fallbackExit(500 ether, receiver, lender, 1);
        assertGt(burned, 0);
        assertGt(canceled, 0, "settles again after the wipe");
    }
}
