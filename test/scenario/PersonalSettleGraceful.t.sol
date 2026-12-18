// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.36;

import {ORACLE_PRICE_SCALE} from "@lido-lend/src/libraries/ConstantsLib.sol";

import {LidoLendDeployer} from "../../script/lib/LidoLendDeployer.sol";
import {SettlementConfig} from "../../src/types/SettlementTypes.sol";

import {LidoLendSetup} from "../setup/LidoLendSetup.sol";
import {MarketActions} from "../setup/MarketActions.sol";
import {MockERC20, MockPriceOracle} from "../setup/Mocks.sol";
import {Market} from "../setup/Types.sol";

/// @notice The personal `settle` path under hostile caller lists: duplicated, foreign, opted-out and
///         zero-debt borrowers must never over-burn the caller, strand value, or panic.
contract PersonalSettleGracefulTest is LidoLendSetup {
    using MarketActions for Market;

    uint256 internal constant PRICE = 1.252e36;

    address internal lender;
    address internal alice;
    address internal bob;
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
        alice = _actor("alice");
        bob = _actor("bob");
        receiver = _actor("receiver");

        _fund(m.loanToken, lender, 1_000 ether);
        m.vaultDeposit(lender, 1_000 ether);
    }

    function _open(Market storage m, address who, uint96 collSeed, uint96 borrowSeed, uint256 ltv) internal {
        uint256 coll = bound(collSeed, 10 ether, 200 ether);
        _fund(m.collateralToken, who, coll);
        m.supplyCollateral(who, coll);
        m.activateCollateral();
        uint256 capacity = coll * PRICE / ORACLE_PRICE_SCALE * 0.98e18 / 1e18;
        if (borrowSeed % 4 != 0) {
            // 60-95% LTV so a personal cut is always due at the targets below.
            m.borrow(who, bound(borrowSeed, capacity * 60 / 100, capacity * 95 / 100));
        }
        if (ltv != 0) m.setSettlementLtv(who, ltv);
    }

    function testFuzz_personalSettleNeverOverBurns(
        uint96 collA,
        uint96 borrowA,
        uint96 collB,
        uint96 borrowB,
        uint256 ltvA,
        uint256 ltvB,
        uint256 sharesSeed,
        uint8 orderSeed,
        uint8 dupSeed
    ) public {
        Market storage m = protocol.markets[0];
        _open(m, alice, collA, borrowA, bound(ltvA, 1, 0.97e18));
        _open(m, bob, collB, borrowB, bound(ltvB, 0, 0.97e18));

        address[] memory list = new address[](2 + (dupSeed % 3));
        list[0] = alice;
        list[1] = bob;
        for (uint256 i = 2; i < list.length; ++i) {
            // Duplicate whoever comes first this time, or a random stranger with no debt.
            list[i] = (orderSeed >> (i % 8)) & 1 == 0 ? alice : address(0xDEAD1);
        }
        if (orderSeed % 2 == 1) (list[0], list[1]) = (list[1], list[0]);

        uint256 shares = bound(sharesSeed, 1, m.vault.balanceOf(lender));
        (uint256 assetsBefore, uint256 supplyBefore) = (m.vault.totalAssets(), m.vault.totalSupply());

        vm.prank(lender);
        try m.vault.settle(shares, list, receiver, lender) returns (
            uint256 sharesBurned, uint256 seized, uint256 canceled
        ) {
            // Settle may burn up to the whole request when the list's cuts fall short; never more.
            assertLe(sharesBurned, shares, "settle over-burned");
            assertGe(
                m.vault.totalAssets() * supplyBefore,
                assetsBefore * m.vault.totalSupply(),
                "remaining holders never lose value"
            );
            uint256 seizedValue = seized * PRICE / ORACLE_PRICE_SCALE;
            assertLe(seizedValue, canceled, "seizure pays more than the debt");
            // No dust leak per settled position beyond the documented rounding.
            assertLe(canceled - seizedValue, 400, "rounding leak too large");
            assertEq(m.vault.managedSupplyShares() + m.vault.totalSupply() > 0 ? 1 : 0, 1);
        } catch (bytes memory err) {
            bytes4 sel = err.length >= 4 ? bytes4(err) : bytes4(0);
            assertTrue(
                sel == bytes4(keccak256("NothingSettled()")) || sel == bytes4(keccak256("ZeroShares()"))
                    || sel == bytes4(keccak256("ZeroMorphoSupplyShares()"))
                    || sel == bytes4(keccak256("ExceededBalance(address,uint256,uint256)")),
                string(abi.encodePacked("unexpected revert selector ", sel))
            );
        }
    }
}
