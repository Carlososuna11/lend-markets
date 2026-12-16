// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.36;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {CentrifugeNavOracle, ICentrifugeVault} from "../../../../src/oracle/CentrifugeNavOracle.sol";
import {TrailingAnchorOracleBase} from "../../../../src/oracle/TrailingAnchorOracleBase.sol";
import {MarketActions} from "../../../setup/MarketActions.sol";
import {
    TrailingAnchorOracleModel,
    TrailingAnchorOracleState,
    TrailingAnchorOracleUpdate
} from "../../../setup/TrailingAnchorOracleModel.sol";
import {Market} from "../../../setup/Types.sol";
import {ForkStack} from "../../helpers/ForkStack.sol";

/// @notice A market on `CentrifugeNavOracle`, the trailing anchor oracle over a Centrifuge share class's vault, on
///         every such market.
contract CentrifugeNavOracleForkTest is ForkStack {
    using MarketActions for Market;
    using TrailingAnchorOracleModel for TrailingAnchorOracleState;

    // Hoodi USDC/deJAAA; see `_skipOnHoodiDejaaa`.
    address internal constant HOODI_DEJAAA_ORACLE = 0xc6F2a2b48187167058D85cF8782Db8449c603eEe;

    CentrifugeNavOracle internal oracle;
    ICentrifugeVault internal vault;

    function setUp() public {
        _setUpTarget();
        try CentrifugeNavOracle(address(market.oracle)).VAULT() returns (ICentrifugeVault v) {
            vault = v;
        } catch {
            vm.skip(true, "CentrifugeNavOracle: the market's oracle is another kind");
        }
        oracle = CentrifugeNavOracle(address(market.oracle));
        vm.clearMockedCalls(); // the vault's own price and stamp
    }

    /// @dev The price is the vault's value of `10^36 / PRICE_SCALE` share units, the 18-decimal share price, at the
    ///      oracle's scale.
    function test_price_isTheVaultsPrice() public view {
        uint256 vaultPrice = vault.convertToAssets(1e36 / oracle.PRICE_SCALE());
        assertEq(oracle.price(), vaultPrice * oracle.PRICE_SCALE());
    }

    /// @dev The vault's own stamp drives the age check: the price is returned up to `MAX_PRICE_AGE` after the stamp
    ///      and refused one second later with `StalePrice(computedAt)`. The vault's live value and stamp are held
    ///      across the warp, since a Hoodi mock vault derives both from the block time.
    function test_price_refusedOlderThanMaxPriceAge() public {
        uint64 computedAt = vault.priceLastUpdated();
        uint256 maxAge = oracle.MAX_PRICE_AGE();
        assertLe(block.timestamp - computedAt, maxAge, "live price within the age limit");
        bytes memory valueCall = abi.encodeCall(ICentrifugeVault.convertToAssets, (1e36 / oracle.PRICE_SCALE()));
        vm.mockCall(address(vault), valueCall, abi.encode(vault.convertToAssets(1e36 / oracle.PRICE_SCALE())));
        vm.mockCall(address(vault), abi.encodeCall(ICentrifugeVault.priceLastUpdated, ()), abi.encode(computedAt));

        vm.warp(computedAt + maxAge);
        assertGt(oracle.price(), 0, "priced on the last second of the age limit");
        vm.warp(computedAt + maxAge + 1);
        vm.expectRevert(abi.encodeWithSelector(CentrifugeNavOracle.StalePrice.selector, uint256(computedAt)));
        oracle.price();
    }

    /// @dev The sizing rule at the market's LLTV: a position borrowed at LLTV against the highest price the oracle
    ///      returns covers its debt and the liquidation incentive at the lowest. The rule bounds the prices while the
    ///      anchor is between the floor and the ceiling.
    function test_corridor_keepsTheSizingRuleAtTheMarketsLltv() public {
        _skipOnHoodiDejaaa();
        TrailingAnchorOracleBase.Parameters memory p;
        p.maxPriceAboveAnchor = oracle.maxPriceAboveAnchor();
        p.maxPriceBelowAnchor = oracle.maxPriceBelowAnchor();
        p.maxAnchorBelowBase = oracle.maxAnchorBelowBase();
        p.maxAnchorAboveBase = oracle.maxAnchorAboveBase();
        assertTrue(TrailingAnchorOracleModel.sized(p, market.params.lltv), "the sizing rule");
        TrailingAnchorOracleState memory s = TrailingAnchorOracleModel.read(oracle);
        assertGe(s.anchorPrice, s.floor(), "the anchor on or above the floor");
        assertLe(s.anchorPrice, s.ceiling(), "the anchor on or under the ceiling");
    }

    /// @dev The worst path the corridor allows, through `updateAnchor()` alone: a rise holds the anchor on the
    ///      ceiling, a position borrows one unit under its LLTV limit at the highest price, a fall holds the anchor
    ///      on the floor, and the NAV sits on the lowest price. A full liquidation there repays the whole debt and
    ///      leaves no bad debt.
    function test_worstPath_fullLiquidationLeavesNoBadDebt() public {
        _skipOnHoodiDejaaa();
        address lender = _freshActor(market, "worstPath.lender");
        address borrower = _freshActor(market, "worstPath.borrower");
        address liquidator = _freshActor(market, "worstPath.liquidator");
        collateralIssuer.dealCollateral(borrower, lot);
        market.supplyCollateral(borrower, lot);
        market.activateCollateral();

        TrailingAnchorOracleState memory s =
            _walk(Math.mulDiv(TrailingAnchorOracleModel.read(oracle).ceiling(), 1.01e18, 1e18));
        assertEq(s.anchorPrice, s.ceiling(), "the anchor on the ceiling");
        uint256 highest = _publish(s.upperBound());
        uint256 debt = _maxBorrow(market, lot, highest) - 1; // Share rounding adds up to one unit.
        _requireSupplyHeadroom(market, 2 * debt);
        deal(address(market.loanToken), lender, 2 * debt);
        market.vaultDeposit(lender, 2 * debt);
        uint256 shares = market.borrow(borrower, debt);

        s = _walk(Math.mulDiv(s.floor(), 0.99e18, 1e18));
        assertEq(s.anchorPrice, s.floor(), "the anchor on the floor");
        _publish(s.lowerBound());
        market.accrueInterest();
        deal(address(market.loanToken), liquidator, market.repayAssets(shares));
        _approve(address(market.loanToken), liquidator, address(market.core), type(uint256).max);
        market.liquidate(liquidator, borrower, 0, shares);
        assertEq(market.core.position(market.id, borrower).borrowShares, 0, "the whole debt repaid");
    }

    /// @dev Hoodi USDC/deJAAA's oracle still has the 335 bp floor, which breaks the sizing rule at 94% LLTV.
    ///      TODO: remove once its `setParameters` sets the 300 bp floor of mainnet deJAAA.
    function _skipOnHoodiDejaaa() internal {
        if (address(oracle) == HOODI_DEJAAA_ORACLE && oracle.maxAnchorBelowBase() == 0.0335e18) {
            vm.skip(true, "CentrifugeNavOracle: Hoodi deJAAA keeps the 335 bp floor");
        }
    }

    /// @dev The vault publishes `nav` and the keeper calls `updateAnchor()` as each delay ends, until the anchor stops
    ///      moving; each call is checked against the model.
    function _walk(uint256 nav) internal returns (TrailingAnchorOracleState memory s) {
        collateralIssuer.setOraclePrice(nav * oracle.PRICE_SCALE());
        (s,) = _keeper(nav);
        bool moved = true;
        while (s.pendingAnchorAt != 0 && moved) {
            vm.warp(Math.max(vm.getBlockTimestamp(), s.opensAt())); // A pending anchor may predate the walk.
            collateralIssuer.setOraclePrice(nav * oracle.PRICE_SCALE());
            (s, moved) = _keeper(nav);
        }
    }

    function _keeper(uint256 nav) internal returns (TrailingAnchorOracleState memory, bool moved) {
        TrailingAnchorOracleUpdate memory u = TrailingAnchorOracleModel.read(oracle).update(nav, false, block.timestamp);
        assertEq(uint8(oracle.updateAnchor()), uint8(u.outcome), "the outcome the model predicts");
        assertEq(abi.encode(TrailingAnchorOracleModel.read(oracle)), abi.encode(u.next), "the model's state");
        return (u.next, u.anchorSet);
    }

    /// @dev The vault publishes `nav`, inside the bounds; returns the oracle's price.
    function _publish(uint256 nav) internal returns (uint256 price) {
        collateralIssuer.setOraclePrice(nav * oracle.PRICE_SCALE());
        price = oracle.price();
        assertEq(price, nav * oracle.PRICE_SCALE(), "the published NAV");
    }
}
