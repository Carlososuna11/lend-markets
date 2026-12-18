// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.36;

import {LidoLendSetup} from "../setup/LidoLendSetup.sol";
import {Market} from "../setup/Types.sol";
import {MarketActions} from "../setup/MarketActions.sol";
import {MockERC20} from "../setup/Mocks.sol";
import {ErrorsLib} from "lend/src/libraries/ErrorsLib.sol";

/// @notice Probe: closing a whole debt with `settle` while the market is fully utilized and the
///         borrow-share rate is above its natural 1e6.
contract ScratchSettleTailTest is LidoLendSetup {
    using MarketActions for Market;

    Market internal m;
    address internal lender;
    address internal borrower;

    function setUp() public {
        MockERC20 loan = new MockERC20("Loan", "LOAN", 18);
        MockERC20 collateral = new MockERC20("Collateral", "COLL", 18);
        _deployProtocol(_defaultConfig(address(loan), address(collateral), address(collateral)));
        m = protocol.markets[0];
        lender = _actor("lender");
        borrower = _actor("borrower");
    }

    function test_probe_wholeDebtSettleRevertsAtFullUtilization() public {
        _arrangeFullyUtilizedAboveNaturalRate();

        uint256 debtShares = m.core.position(m.id, borrower).borrowShares;
        emit log_named_uint("borrowShares(position)", debtShares);
        emit log_named_uint("supplyShares(lender)", m.core.position(m.id, lender).supplyShares);
        emit log_named_uint("totalSupplyShares", m.core.market(m.id).totalSupplyShares);
        emit log_named_uint("totalSupplyAssets", m.core.market(m.id).totalSupplyAssets);

        vm.prank(lender);
        vm.expectRevert(bytes(ErrorsLib.SETTLEMENT_EXCEEDS_SUPPLY));
        m.core.settle(m.params, debtShares, lender, borrower, lender);
    }

    /// @dev Contrast: at the natural rate a cut one rounding unit under the whole debt settles, and the
    ///      burn is a little under the whole position.
    function test_probe_naturalRateSettlesWideCut() public {
        _arrangeFullyUtilized();

        uint256 debt = m.core.position(m.id, borrower).borrowShares;
        uint256 supply = m.core.position(m.id, lender).supplyShares;
        vm.prank(lender);
        (,,, uint256 burned) = m.core.settle(m.params, debt - 1e10, lender, borrower, lender);
        assertLe(burned, supply, "burn stays within the position");
        assertGe(burned, supply - 1e10, "burn covers nearly the whole position");
    }

    function test_probe_vaultSettleLeavesTail() public {
        _arrangeFullyUtilizedWithVault();

        emit log_named_uint("vaultShares", m.vault.balanceOf(lender));
        emit log_named_uint("debtShares", m.core.position(m.id, borrower).borrowShares);

        // Settle the whole balance once, then keep going with whatever is left until it stops making
        // progress, logging the residue.
        uint256 balance = m.vault.balanceOf(lender);
        vm.prank(lender);
        (uint256 burned, uint256 seized, uint256 canceled) = m.vault.settle(balance, _list(borrower), lender, lender);
        emit log_named_uint("burned", burned);
        emit log_named_uint("seized", seized);
        emit log_named_uint("canceled", canceled);

        for (uint256 k; k < 5; ++k) {
            uint256 left = m.vault.balanceOf(lender);
            if (left == 0) break;
            vm.prank(lender);
            try m.vault.settle(left, _list(borrower), lender, lender) returns (uint256 b, uint256, uint256 c) {
                emit log_named_uint("again burned", b);
                emit log_named_uint("again canceled", c);
                if (b == 0) break;
            } catch (bytes memory reason) {
                emit log_named_bytes("stopped with", reason);
                break;
            }
        }

        emit log_named_uint("vaultSharesLeft", m.vault.balanceOf(lender));
        emit log_named_uint("debtLeftShares", m.core.position(m.id, borrower).borrowShares);
        emit log_named_uint("supplySharesLeft", m.core.position(m.id, address(m.vault)).supplyShares);
    }

    function test_probe_tailIsUnsettleable() public {
        _arrangeFullyUtilizedAboveNaturalRate();

        uint256 debtShares = m.core.position(m.id, borrower).borrowShares;
        uint256 supply = m.core.position(m.id, lender).supplyShares;

        // Half the debt goes through.
        vm.prank(lender);
        (,,, uint256 burned) = m.core.settle(m.params, debtShares / 2, lender, borrower, lender);
        debtShares -= debtShares / 2;
        supply -= burned;
        emit log_named_uint("left_borrowShares", debtShares);
        emit log_named_uint("left_supplyShares", supply);

        // The rest of the position's debt can no longer be settled in one call.
        vm.prank(lender);
        vm.expectRevert(bytes(ErrorsLib.SETTLEMENT_EXCEEDS_SUPPLY));
        m.core.settle(m.params, debtShares, lender, borrower, lender);
    }

    function _arrangeFullyUtilizedWithVault() internal {
        _fund(m.loanToken, lender, 100 ether);
        m.vaultDeposit(lender, 100 ether);

        _fund(m.collateralToken, borrower, 1_000 ether);
        m.supplyCollateral(borrower, 1_000 ether);
        m.activateCollateral();

        uint256 free = m.core.market(m.id).totalSupplyAssets - m.core.market(m.id).totalBorrowAssets;
        vm.prank(borrower);
        m.core.borrow(m.params, free, 0, borrower, borrower);
        assertEq(m.core.market(m.id).totalBorrowAssets, m.core.market(m.id).totalSupplyAssets, "fully utilized");

        vm.prank(borrower);
        m.controller.setSettlementLtv(1);
    }

    function _arrangeFullyUtilized() internal {
        _fund(m.loanToken, lender, 100 ether);
        vm.prank(lender);
        m.loanToken.approve(address(m.core), type(uint256).max);
        vm.prank(lender);
        m.core.supply(m.params, 100 ether, 0, lender, "");

        _fund(m.collateralToken, borrower, 1_000 ether);
        m.supplyCollateral(borrower, 1_000 ether);
        m.activateCollateral();

        uint256 free = m.core.market(m.id).totalSupplyAssets - m.core.market(m.id).totalBorrowAssets;
        vm.prank(borrower);
        m.core.borrow(m.params, free, 0, borrower, borrower);
        assertEq(m.core.market(m.id).totalBorrowAssets, m.core.market(m.id).totalSupplyAssets, "fully utilized");
        assertEq(m.core.market(m.id).totalBorrowShares, 1e6 * m.core.market(m.id).totalBorrowAssets, "rate natural");

        vm.prank(borrower);
        m.controller.setSettlementLtv(1);
    }

    function _arrangeFullyUtilizedAboveNaturalRate() internal {
        _fund(m.loanToken, lender, 100 ether);
        vm.prank(lender);
        m.loanToken.approve(address(m.core), type(uint256).max);
        vm.prank(lender);
        m.core.supply(m.params, 100 ether, 0, lender, "");

        _fund(m.collateralToken, borrower, 1_000 ether);
        m.supplyCollateral(borrower, 1_000 ether);
        m.activateCollateral();

        vm.prank(borrower);
        m.core.borrow(m.params, 0, 1e6 + 1, borrower, borrower);
        uint256 free = m.core.market(m.id).totalSupplyAssets - m.core.market(m.id).totalBorrowAssets;
        vm.prank(borrower);
        m.core.borrow(m.params, free, 0, borrower, borrower);
        assertEq(m.core.market(m.id).totalBorrowAssets, m.core.market(m.id).totalSupplyAssets, "fully utilized");
        assertGt(m.core.market(m.id).totalBorrowShares, 1e6 * m.core.market(m.id).totalBorrowAssets, "rate above natural");

        vm.prank(borrower);
        m.controller.setSettlementLtv(1);
    }

    function _list(address a) internal pure returns (address[] memory list) {
        list = new address[](1);
        list[0] = a;
    }
}
