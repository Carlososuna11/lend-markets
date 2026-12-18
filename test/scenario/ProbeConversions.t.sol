// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.36;

import {SharesMathLib} from "@lido-lend/src/libraries/SharesMathLib.sol";

import {LidoLendSetup} from "../setup/LidoLendSetup.sol";
import {MarketActions} from "../setup/MarketActions.sol";
import {Market} from "../setup/Types.sol";
import {Market as Mkt, Position} from "@lido-lend/src/interfaces/IMorpho.sol";
import {MockERC20} from "../setup/Mocks.sol";

contract ProbeConversionsTest is LidoLendSetup {
    using MarketActions for Market;
    using SharesMathLib for uint256;

    function step1(uint256 budget, uint256 a, uint256 s) external pure returns (uint256) {
        return budget.toAssetsDown(a, s);
    }

    function step2(uint256 assets, uint256 a, uint256 s) external pure returns (uint256) {
        return assets.toSharesDown(a, s);
    }

    function step3(uint256 x, uint256 y) external pure returns (uint256) {
        return x * y;
    }

    function step4(uint256 x, uint256 a, uint256 s) external pure returns (uint256) {
        return x.toAssetsUp(a, s);
    }

    function step5(uint256 x, uint256 a, uint256 s) external pure returns (uint256) {
        return x.toSharesUp(a, s);
    }

    function test_probeConversions() public {
        MockERC20 loan = new MockERC20("L", "L", 18);
        MockERC20 coll = new MockERC20("C", "C", 18);
        _deployProtocol(_defaultConfig(address(loan), address(coll), address(coll)));
        Market storage m = protocol.markets[0];
        address l = _actor("l");
        _fund(m.loanToken, l, 100 ether);
        m.vaultDeposit(l, 100 ether);
        address b = _actor("b");
        _fund(m.collateralToken, b, 100 ether);
        m.supplyCollateral(b, 100 ether);
        m.activateCollateral();
        m.borrow(b, 1 ether);

        Mkt memory mk = m.core.market(m.id);
        Position memory p = m.core.position(m.id, b);
        emit log_named_uint("tsA", mk.totalSupplyAssets);
        emit log_named_uint("tsS", mk.totalSupplyShares);
        emit log_named_uint("tbA", mk.totalBorrowAssets);
        emit log_named_uint("tbS", mk.totalBorrowShares);
        emit log_named_uint("pShares", p.borrowShares);

        uint256 budget = type(uint256).max;
        uint256 q1;
        try this.step1(budget, mk.totalSupplyAssets, mk.totalSupplyShares) returns (uint256 r) {
            q1 = r;
            emit log_named_uint("q1", r);
        } catch (bytes memory e) {
            emit log_named_bytes("step1 fail", e);
            return;
        }
        try this.step2(q1, mk.totalBorrowAssets, mk.totalBorrowShares) returns (uint256 r) {
            emit log_named_uint("q2", r);
        } catch (bytes memory e) {
            emit log_named_bytes("step2 fail", e);
            return;
        }
        try this.step4(p.borrowShares, mk.totalBorrowAssets, mk.totalBorrowShares) returns (uint256 r) {
            emit log_named_uint("debtAssets(up)", r);
        } catch (bytes memory e) {
            emit log_named_bytes("step4 fail", e);
        }
        try this.step5(1 ether, mk.totalSupplyAssets, mk.totalSupplyShares) returns (uint256 r) {
            emit log_named_uint("supplySharesFor1e18(up)", r);
        } catch (bytes memory e) {
            emit log_named_bytes("step5 fail", e);
        }
        try this.step3(p.collateral, 0) returns (uint256 r) {
            emit log_named_uint("coll*0", r);
        } catch (bytes memory e) {
            emit log_named_bytes("step3 fail", e);
        }
    }
}
