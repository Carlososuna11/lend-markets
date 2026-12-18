// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.36;

import {LidoLendDeployer} from "../../script/lib/LidoLendDeployer.sol";

import {LidoLendSetup} from "../setup/LidoLendSetup.sol";
import {MarketActions} from "../setup/MarketActions.sol";
import {MockERC20, MockPriceOracle} from "../setup/Mocks.sol";
import {Market} from "../setup/Types.sol";

/// @notice The per-tx activation-inflow accumulator is a transient slot of the controller. The library inlines
///         into each per-market controller, so the slot and the persistent accumulator are per market: two
///         supplies in different markets inside one tx must not see each other's inflow, in either order.
contract SameTxMultiMarketActivationTest is LidoLendSetup {
    using MarketActions for Market;

    uint256 internal constant PRICE = 1.252e36;

    address internal saturator;
    address internal whale;
    address internal small;

    function setUp() public {
        MockERC20 loanA = new MockERC20("Loan A", "LOANA", 18);
        MockERC20 collA = new MockERC20("Coll A", "COLLA", 18);
        LidoLendDeployer.DeployConfig memory cfgA = _defaultConfig(address(loanA), address(collA), address(collA));
        _deployProtocol(cfgA);

        MockERC20 loanB = new MockERC20("Loan B", "LOANB", 18);
        MockERC20 collB = new MockERC20("Coll B", "COLLB", 18);
        LidoLendDeployer.DeployConfig memory cfgB = _defaultConfig(address(loanB), address(collB), address(collB));
        _addMarket(cfgB);

        MockPriceOracle(address(protocol.markets[0].oracle)).setPrice(PRICE);
        MockPriceOracle(address(protocol.markets[1].oracle)).setPrice(PRICE);

        saturator = _actor("saturator");
        whale = _actor("whale");
        small = _actor("small");

        // Market B is busy: its throttle sits at the inflow cap, the state that earns the longest delay.
        _fund(protocol.markets[1].collateralToken, saturator, 10_000 ether);
        protocol.markets[1].supplyCollateral(saturator, 10_000 ether);
        assertEq(protocol.markets[1].controller.currentInflow(), 10_000 ether, "B saturated");
        assertEq(protocol.markets[0].controller.currentInflow(), 0, "A empty");

        _fund(protocol.markets[0].collateralToken, small, 10 ether);
        _fund(protocol.markets[1].collateralToken, whale, 500 ether);
    }

    function _delayFor(Market storage m, address who) internal view returns (uint256) {
        return m.controller.positionOf(who).unlockTime - block.timestamp;
    }

    /// Control: each market's delay for its own supply, alone in its own tx.
    function test_control_delaysArePerMarket() public {
        protocol.markets[1].supplyCollateral(whale, 500 ether);
        protocol.markets[0].supplyCollateral(small, 10 ether);
        assertEq(_delayFor(protocol.markets[1], whale), 2 hours, "busy market delay");
        assertGt(_delayFor(protocol.markets[0], small), 0);
        assertLt(_delayFor(protocol.markets[0], small), 2 hours, "quiet market delay is shorter");
    }

    /// The busy market supplies first: the quiet market's supply must keep its own short delay and its own
    /// zero inflow, not inherit the foreign saturation.
    function test_busyThenQuiet() public {
        protocol.markets[1].supplyCollateral(whale, 500 ether);
        uint256 busyDelayAlone = 2 hours;
        protocol.markets[0].supplyCollateral(small, 10 ether);

        assertEq(_delayFor(protocol.markets[1], whale), busyDelayAlone, "busy delay unaffected");
        assertEq(protocol.markets[1].controller.currentInflow(), 10_000 ether, "busy inflow unaffected");
        assertLt(_delayFor(protocol.markets[0], small), 2 hours, "quiet market keeps its own delay");
        assertEq(protocol.markets[0].controller.currentInflow(), 10 ether, "quiet market counts only its own inflow");
    }

    /// The quiet market supplies first: the busy market must keep the saturation it already had.
    function test_quietThenBusy() public {
        protocol.markets[0].supplyCollateral(small, 10 ether);
        protocol.markets[1].supplyCollateral(whale, 500 ether);

        assertEq(_delayFor(protocol.markets[1], whale), 2 hours, "busy delay unaffected");
        assertEq(protocol.markets[1].controller.currentInflow(), 10_000 ether, "busy inflow unaffected");
        assertEq(protocol.markets[0].controller.currentInflow(), 10 ether, "quiet market counts only its own inflow");
    }
}
