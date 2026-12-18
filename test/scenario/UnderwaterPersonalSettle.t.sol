// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.36;

import {ORACLE_PRICE_SCALE} from "@lido-lend/src/libraries/ConstantsLib.sol";

import {LidoLendDeployer} from "../../script/lib/LidoLendDeployer.sol";
import {SettlementConfig, SettlementSlice} from "../../src/types/SettlementTypes.sol";

import {LidoLendSetup} from "../setup/LidoLendSetup.sol";
import {MarketActions} from "../setup/MarketActions.sol";
import {MockERC20, MockPriceOracle} from "../setup/Mocks.sol";
import {Market} from "../setup/Types.sol";
import {Market as Mkt, Position} from "@lido-lend/src/interfaces/IMorpho.sol";

/// @notice The settlement of a borrower is sized by its debt and never capped by its collateral value. When the
///         position is underwater the cut spans the whole debt, the core prices that cut above the borrower's
///         collateral and rejects the call, so no personal cut can run at all. The controller's own bad-debt
///         gate only looks at the queue root, so a listed borrower can be underwater while the root is not and
///         the call still reverts — here through an ordinary-size position pushed under by interest and a
///         small price drop.
contract UnderwaterPersonalSettleTest is LidoLendSetup {
    using MarketActions for Market;

    uint256 internal constant PRICE = 2e36;

    address internal lender;
    address internal oldBorrower;
    address internal newBorrower;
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
            SettlementConfig({sliceFloorBps: 100, sliceFloorAssets: 10 ether, fullCutBelowCollateral: 10 ether, ltvStepBps: 100})
        );

        lender = _actor("lender");
        oldBorrower = _actor("old");
        newBorrower = _actor("new");
        sink = _actor("sink");
        receiver = _actor("receiver");

        _fund(m.loanToken, lender, 100_000 ether);
        m.vaultDeposit(lender, 100_000 ether);
    }

    function _capacity(uint256 collateral) internal pure returns (uint256) {
        return collateral * PRICE / ORACLE_PRICE_SCALE * 0.98e18 / 1e18;
    }

    function test_underwaterListedBorrowerReverts() public {
        Market storage m = protocol.markets[0];

        // An early, small, high-LTV position opts into settlement.
        _fund(m.collateralToken, oldBorrower, 20 ether);
        m.supplyCollateral(oldBorrower, 20 ether);
        m.activateCollateral();
        m.borrow(oldBorrower, _capacity(20 ether) * 97 / 100);
        m.setSettlementLtv(oldBorrower, 0.5e18);

        // Push utilization to the roof so the borrow index runs: an early position keeps its share count while
        // its debt grows, so its stored risk key stays at the top of the queue.
        _fund(m.collateralToken, sink, 200_000 ether);
        m.supplyCollateral(sink, 200_000 ether);
        m.activateCollateral();
        uint256 free = m.core.market(m.id).totalSupplyAssets - m.core.market(m.id).totalBorrowAssets;
        m.borrow(sink, free - 1);
        vm.warp(block.timestamp + 200 days);
        m.accrueInterest();
        (uint256 supplyAssets, uint256 supplyShares) = (m.core.market(m.id).totalSupplyAssets, m.core.market(m.id).totalSupplyShares);
        emit log_named_uint("supply index (shares per asset)", supplyShares * 1e18 / supplyAssets);

        // A larger, calmer position borrowed later, under the same market.
        _fund(m.loanToken, lender, 200_000 ether);
        m.vaultDeposit(lender, 200_000 ether);
        _fund(m.collateralToken, newBorrower, 5_000 ether);
        m.supplyCollateral(newBorrower, 5_000 ether);
        m.activateCollateral();
        m.borrow(newBorrower, _capacity(5_000 ether) * 90 / 100);

        // A 5% drop: the old position is underwater, the new one is not.
        MockPriceOracle(address(m.oracle)).setPrice(PRICE * 95 / 100);

        (address root,) = m.controller.nextSettlementBorrower(0);
        emit log_named_address("root", root);

        Mkt memory mk = m.core.market(m.id);
        Position memory oldPos = m.core.position(m.id, oldBorrower);
        uint256 oldDebt = uint256(oldPos.borrowShares) * mk.totalBorrowAssets / mk.totalBorrowShares;
        uint256 oldCollateralValue = uint256(oldPos.collateral) * PRICE * 95 / 100 / ORACLE_PRICE_SCALE;
        emit log_named_uint("old debt", oldDebt);
        emit log_named_uint("old collateral value", oldCollateralValue);

        assertGt(oldDebt, oldCollateralValue, "listed borrower is underwater");
        assertEq(root, oldBorrower, "root is the underwater position");
        assertTrue(m.controller.hasBadDebt(), "the bad-debt gate would reject it too");

        // The quote still hands out the whole debt as a cut, as if the core could execute it.
        (SettlementSlice memory quoted) = m.controller.settlementFor(oldBorrower, 0).personal;
        assertEq(quoted.borrowShares, oldPos.borrowShares, "quote is the whole debt");

        address[] memory list = new address[](2);
        list[0] = oldBorrower;
        list[1] = newBorrower;

        vm.prank(lender);
        vm.expectRevert(bytes("settlement exceeds collateral"));
        m.vault.settle(1_000 ether, list, receiver, lender);
    }
}
