// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.36;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ORACLE_PRICE_SCALE} from "@lido-lend/src/libraries/ConstantsLib.sol";
import {ErrorsLib} from "@lido-lend/src/libraries/ErrorsLib.sol";
import {SharesMathLib} from "@lido-lend/src/libraries/SharesMathLib.sol";
import {Market as MorphoMarket, Position} from "@lido-lend/src/interfaces/IMorpho.sol";

import {ILidoLendMarketController} from "../../src/interfaces/ILidoLendMarketController.sol";
import {SettlementSlice} from "../../src/types/SettlementTypes.sol";
import {Market} from "../setup/Types.sol";
import {MarketActions} from "../setup/MarketActions.sol";
import {ForkMarketStack} from "./helpers/ForkMarketStack.sol";

/// @notice On the DEPLOYED mainnet market: an underwater position whose exit slice is capped by the debt, not by
///         the collateral. The policy quotes a cut that prices more collateral than the borrower still holds, the
///         core rejects it, and the whole exit reverts — the liquid redeem leg included.
contract SettlementCollateralCapForkTest is ForkMarketStack("weth-wsteth") {
    using MarketActions for Market;

    address internal lender;
    address internal borrower;
    address internal receiver;

    function setUp() public {
        _fork();
        _bindRole();
    }

    /// @dev A near-max loan at the live LLTV with all free liquidity drawn, then time until the position is
    ///      underwater. The oracle is the stETH-per-wstETH rate, so interest alone carries it under water.
    function _arrangeUnderwater() internal {
        lender = _freshActor(deployed, "cap.lender");

        uint256 price = deployed.oracle.price();
        uint256 borrowAssets = _maxBorrow(deployed, lot, price) * 98 / 100;
        uint256 deposit = borrowAssets + 4_321;
        _requireSupplyHeadroom(deployed, deposit);
        deal(address(deployed.loanToken), lender, deposit);
        market.vaultDeposit(lender, deposit);

        borrower = _freshActor(deployed, "cap.borrower");
        deal(address(deployed.collateralToken), borrower, lot);
        market.supplyCollateral(borrower, lot);
        market.activateCollateral();
        market.borrow(borrower, borrowAssets);
        _pokeAccrue(deployed);

        uint256 ltv;
        for (uint256 i; i < 60 && ltv <= 1e18; ++i) {
            vm.warp(block.timestamp + 7 days);
            _pokeAccrue(deployed);
            ltv = _ltv();
        }
        emit log_named_uint("ltv", ltv);
        assertGt(ltv, 1e18, "position is underwater");

        // Personal policy: reach 50% LTV, so the borrower opts in to a cut that closes most of the debt.
        MarketActions.setSettlementLtv(market, borrower, 0.5e18);
    }

    function test_underwaterExitQuotesASliceThatReverts() public {
        _arrangeUnderwater();

        // The quote hands back a cut, i.e. the policy believes the exit is executable.
        (address quotedBorrower, SettlementSlice memory slice) = deployed.controller.nextSettlementBorrower(1e30);
        emit log_named_address("quotedBorrower", quotedBorrower);
        emit log_named_uint("quotedShares", slice.borrowShares);
        assertEq(quotedBorrower, borrower, "queue quotes the underwater borrower");
        assertGt(slice.borrowShares, 0, "queue quotes a cut");

        // The whole exit reverts on the quoted cut, the liquid redeem leg included.
        uint256 shares = deployed.vault.balanceOf(lender);
        vm.prank(lender);
        vm.expectRevert(bytes(ErrorsLib.SETTLEMENT_EXCEEDS_COLLATERAL));
        deployed.vault.fallbackExit(shares, lender, lender, 4);
    }

    /// @dev Which gate does what. The policy cut passes the hook's debt gate — it closes the position — and dies in
    ///      the core on the collateral. A cut capped by the collateral value passes the core and dies in the hook:
    ///      the position is bad debt, so the hook only lets a cut close it, and no cut can both close it and fit the
    ///      collateral.
    function test_noCutSatisfiesBothGates() public {
        _arrangeUnderwater();

        MorphoMarket memory mk = deployed.core.market(deployed.id);
        Position memory p = deployed.core.position(deployed.id, borrower);

        uint256 policyCut = p.borrowShares;
        uint256 collateralValue = Math.mulDiv(p.collateral, deployed.oracle.price(), ORACLE_PRICE_SCALE);
        uint256 cappedCut = SharesMathLib.toSharesDown(collateralValue, mk.totalBorrowAssets, mk.totalBorrowShares);
        emit log_named_uint("policyCut", policyCut);
        emit log_named_uint("cappedCut", cappedCut);
        assertLt(cappedCut, policyCut, "the collateral caps the cut below the debt");

        // The policy cut: rejected by the core — prices more collateral than the borrower holds.
        vm.prank(address(deployed.vault));
        vm.expectRevert(bytes(ErrorsLib.SETTLEMENT_EXCEEDS_COLLATERAL));
        deployed.core.settle(deployed.params, policyCut, address(deployed.vault), borrower, lender);

        // The collateral-capped cut: the core takes it, the hook's bad-debt gate rejects it for leaving debt behind.
        vm.prank(address(deployed.vault));
        vm.expectRevert(abi.encodeWithSelector(ILidoLendMarketController.SettlementBadDebt.selector));
        deployed.core.settle(deployed.params, cappedCut, address(deployed.vault), borrower, lender);
    }

    /// @dev The position's debt over its collateral value, WAD.
    function _ltv() internal view returns (uint256) {
        MorphoMarket memory mk = deployed.core.market(deployed.id);
        Position memory p = deployed.core.position(deployed.id, borrower);
        uint256 debt = SharesMathLib.toAssetsUp(p.borrowShares, mk.totalBorrowAssets, mk.totalBorrowShares);
        uint256 value = Math.mulDiv(p.collateral, deployed.oracle.price(), ORACLE_PRICE_SCALE);
        return value == 0 ? type(uint256).max : Math.mulDiv(debt, 1e18, value);
    }
}
