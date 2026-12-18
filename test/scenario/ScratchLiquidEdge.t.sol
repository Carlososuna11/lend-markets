// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.36;

import {LidoLendSetup} from "../setup/LidoLendSetup.sol";
import {Market} from "../setup/Types.sol";
import {MarketActions} from "../setup/MarketActions.sol";
import {MockERC20} from "../setup/Mocks.sol";

/// @notice Repro: the liquid leg of `fallbackExit` charges its share rounding against the whole balance.
///         When free liquidity covers just under the request's value, `previewWithdraw(liquidity)` rounds up to
///         the entire share balance, so the remainder is zero and the settle leg is skipped: the position is
///         burned for the liquid amount and the value above it is lost with it.
contract ScratchLiquidEdgeTest is LidoLendSetup {
    using MarketActions for Market;

    Market internal m;
    address internal lender;
    address internal borrower;
    uint256 internal shares;
    uint256 internal redeemValue;
    uint256 internal liquidAssets;

    function setUp() public {
        MockERC20 loan = new MockERC20("Loan", "LOAN", 18);
        MockERC20 collateral = new MockERC20("Collateral", "COLL", 18);
        _deployProtocol(_defaultConfig(address(loan), address(collateral), address(collateral)));
        m = protocol.markets[0];
        lender = _actor("lender");
        borrower = _actor("borrower");
    }

    function test_probe_tinyPositionLosesValueWhenLiquidityRoundsToWholeBalance() public {
        _arrangeExactWindow();
        assertGt(redeemValue, liquidAssets, "liquidity does NOT cover the request's value");
        assertEq(m.vault.previewWithdraw(liquidAssets), shares, "the liquid leg's rounding eats the whole balance");

        // A borrower with a personal settlement LTV would be available to settle the remainder.
        vm.prank(borrower);
        m.controller.setSettlementLtv(0.5e18);

        uint256 burned;
        uint256 paid;
        uint256 collateralSeized;
        uint256 debtCanceled;
        vm.prank(lender);
        (burned, paid, collateralSeized, debtCanceled) = m.vault.fallbackExit(shares, lender, lender, 0);

        // The whole balance burns on the liquid leg, for the liquid amount; nothing is settled.
        assertEq(burned, shares, "all shares burned");
        assertEq(paid, liquidAssets, "paid only the liquid amount");
        assertEq(collateralSeized, 0, "no collateral seized");
        assertEq(debtCanceled, 0, "nothing settled");
        assertEq(m.vault.balanceOf(lender), 0, "position gone");
        emit log_named_uint("redeemValue", redeemValue);
        emit log_named_uint("paid", paid);
        emit log_named_uint("lost", redeemValue - paid);
    }

    function _arrangeExactWindow() internal {
        // A small lender next to a big one, so its share of the vault is a repeating fraction: the redemption
        // value of its balance then never divides evenly, which is what makes the withdrawal's ceiling round onto
        // more than the withdrawal can pay.
        _fund(m.loanToken, lender, 5 ether);
        shares = m.vaultDeposit(lender, 5 ether);

        address other = _actor("other");
        _fund(m.loanToken, other, 95 ether);
        m.vaultDeposit(other, 95 ether - 1);

        _fund(m.collateralToken, borrower, 100_000 ether);
        m.supplyCollateral(borrower, 100_000 ether);
        m.activateCollateral();

        // A high utilisation borrow makes the interest lift the share price well above one asset, so an asset wei
        // costs less than one share wei and the withdrawal's ceiling lands on the whole balance.
        vm.prank(borrower);
        m.core.borrow(m.params, 50 ether, 0, borrower, borrower);
        vm.warp(block.timestamp + 365 days);
        m.accrueInterest();

        // The vault's two-hop floor rounding makes the exact window depend on the remainder, and the remainder
        // moves as interest accrues: advance a second at a time until the ceiling of one wei under the redemption
        // value lands on the whole balance.
        for (uint256 k; k < 5_000; ++k) {
            redeemValue = m.vault.previewRedeem(shares);
            if (redeemValue != 0 && m.vault.previewWithdraw(redeemValue - 1) == shares) break;
            vm.warp(block.timestamp + 1);
            m.accrueInterest();
        }

        // Free liquidity is set to one wei under the request's redemption value, so the withdrawal does not
        // cover it.
        uint256 freeLiquidity = m.core.market(m.id).totalSupplyAssets - m.core.market(m.id).totalBorrowAssets;
        vm.prank(borrower);
        m.core.borrow(m.params, freeLiquidity - (redeemValue - 1), 0, borrower, borrower);

        liquidAssets = m.vault.maxWithdraw(lender);
    }
}
