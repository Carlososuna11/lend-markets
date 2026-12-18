// SPDX-License-Identifier-Identifier: GPL-2.0-or-later
pragma solidity 0.8.36;

// Scratch verification for the review of
// findings/2026-12-17-settlement-slice-collateral-cap.md (Q6 severity / Q7 Low).

import {ORACLE_PRICE_SCALE} from "@lido-lend/src/libraries/ConstantsLib.sol";

import {LidoLendDeployer} from "../../script/lib/LidoLendDeployer.sol";
import {SettlementConfig, SettlementSlice, SettlementQuote} from "../../src/types/SettlementTypes.sol";

import {LidoLendSetup} from "../setup/LidoLendSetup.sol";
import {MarketActions} from "../setup/MarketActions.sol";
import {MockERC20, MockPriceOracle} from "../setup/Mocks.sol";
import {Market} from "../setup/Types.sol";
import {Market as Mkt2} from "@lido-lend/src/interfaces/IMorpho.sol";

contract ScratchSeverityProbeTest is LidoLendSetup {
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

        _fund(m.collateralToken, borrower, 12 ether);
        m.supplyCollateral(borrower, 12 ether);
        m.activateCollateral();
        uint256 debt = 12 ether * PRICE / ORACLE_PRICE_SCALE * 0.98e18 / 1e18;
        m.borrow(borrower, debt);

        _fund(m.collateralToken, sink, 2_000 ether);
        m.supplyCollateral(sink, 2_000 ether);
        m.activateCollateral();
        m.borrow(sink, 1_000 ether - debt - 1 ether);

        // Underwater root with a personal LTV: the naive exit reverts.
        vm.prank(borrower);
        m.controller.setSettlementLtv(0.5e18);
        MockPriceOracle(address(m.oracle)).setPrice(PRICE * 70 / 100);
    }

    /// Can a lender size around the block? A smaller request shrinks the settlement budget,
    /// so the budget-shrunk cut may fit under the borrower's collateral again.
    function test_probe_sizingWorkaround() public {
        Market storage m = protocol.markets[0];

        // State: how much is liquid?
        Mkt2 memory mk = m.core.market(m.id);
        emit log_named_uint("free liquidity", uint256(mk.totalSupplyAssets) - mk.totalBorrowAssets);

        // Ladder of sizes with the revert reason of each.
        uint256[8] memory sizes = [
            uint256(100 ether), 20 ether, 16 ether, 15.9 ether, 15 ether, 10 ether, 5 ether, 1 ether
        ];
        string[8] memory tags = ["100e", "20e", "16e", "15.9e", "15e", "10e", "5e", "1e"];
        for (uint256 i; i < sizes.length; ++i) {
            vm.prank(lender);
            try m.vault.fallbackExit(sizes[i], receiver, lender, 1) returns (
                uint256 burned, uint256 loanAssetsOut, uint256 collateralSeized, uint256 debtCanceled
            ) {
                emit log_string(string.concat(tags[i], ": SUCCESS burned+loan+seized+debt"));
                emit log_named_uint("burned", burned);
                emit log_named_uint("loanAssets", loanAssetsOut);
                emit log_named_uint("collateralSeized", collateralSeized);
                emit log_named_uint("debtCanceled", debtCanceled);
            } catch (bytes memory err) {
                if (bytes4(err) == 0x08c379a0) {
                    bytes memory body = new bytes(err.length - 4);
                    for (uint256 j; j < body.length; ++j) body[j] = err[j + 4];
                    emit log_string(string.concat(tags[i], ": ", abi.decode(body, (string))));
                } else {
                    emit log_named_bytes("rawErr", err);
                }
            }
        }
    }

    /// Q7: does nextSettlementBorrower(type(uint256).max) panic with 0x11 on a non-empty market?
    function test_probe_maxBudgetPanic() public {
        Market storage m = protocol.markets[0];
        try m.controller.nextSettlementBorrower(type(uint256).max) returns (
            address borrowerOut, SettlementSlice memory slice
        ) {
            emit log_named_address("no panic, root", borrowerOut);
            emit log_named_uint("slice borrowShares", slice.borrowShares);
        } catch (bytes memory err) {
            emit log_named_bytes("panic", err);
        }
        vm.expectRevert();
        m.controller.settlementFor(borrower, type(uint256).max);
        emit log_string("settlementFor(max) reverted (expected)");
    }
}