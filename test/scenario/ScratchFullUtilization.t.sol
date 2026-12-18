// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.36;

import {LidoLendSetup} from "../setup/LidoLendSetup.sol";
import {Market} from "../setup/Types.sol";
import {MarketActions} from "../setup/MarketActions.sol";
import {MockERC20} from "../setup/Mocks.sol";

/// @notice Probe: a fully utilized market and `settle`.
contract ScratchFullUtilizationTest is LidoLendSetup {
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

    function test_probe_settleAtFullUtilization() public {
        _fund(m.loanToken, lender, 100 ether);
        uint256 shares = m.vaultDeposit(lender, 100 ether);

        _fund(m.collateralToken, borrower, 1_000 ether);
        m.supplyCollateral(borrower, 1_000 ether);
        m.activateCollateral();

        // A share-denominated borrow of a non-multiple of the virtual-share unit lifts the
        // borrow-share/asset rate above its natural 1e6, and later asset borrows preserve the excess.
        vm.prank(borrower);
        m.core.borrow(m.params, 0, 1e6 + 1, borrower, borrower);

        // Borrow the rest by assets: free liquidity ends at zero.
        uint256 free = m.core.market(m.id).totalSupplyAssets - m.core.market(m.id).totalBorrowAssets;
        vm.prank(borrower);
        m.core.borrow(m.params, free, 0, borrower, borrower);
        assertEq(m.core.market(m.id).totalBorrowAssets, m.core.market(m.id).totalSupplyAssets, "fully utilized");
        assertGt(m.core.market(m.id).totalBorrowShares, 1e6 * m.core.market(m.id).totalBorrowAssets, "rate above natural");

        // A tiny target makes the personal slice the whole debt.
        vm.prank(borrower);
        m.controller.setSettlementLtv(1);

        uint256 debtShares = m.core.position(m.id, borrower).borrowShares;
        emit log_named_uint("borrowAssets", m.core.market(m.id).totalBorrowAssets);
        emit log_named_uint("borrowShares", debtShares);
        emit log_named_uint("supplyAssets", m.core.market(m.id).totalSupplyAssets);
        emit log_named_uint("supplyShares", m.core.market(m.id).totalSupplyShares);
        emit log_named_uint("lenderShares", shares);

        vm.prank(lender);
        (uint256 burned, uint256 seized, uint256 canceled) = m.vault.settle(shares, _list(borrower), lender, lender);
        emit log_named_uint("burned", burned);
        emit log_named_uint("seized", seized);
        emit log_named_uint("canceled", canceled);
    }

    function _list(address a) internal pure returns (address[] memory list) {
        list = new address[](1);
        list[0] = a;
    }
}
