// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.36;

import {LidoLendDeployer} from "../../script/lib/LidoLendDeployer.sol";
import {SettlementConfig} from "../../src/types/SettlementTypes.sol";
import {Erc4626ExitBook} from "../../src/periphery/Erc4626ExitBook.sol";
import {PriorityRamp, Request, ExitStatus} from "../../src/types/ExitBookTypes.sol";

import {LidoLendSetup} from "../setup/LidoLendSetup.sol";
import {MarketActions} from "../setup/MarketActions.sol";
import {MockERC20, MockPriceOracle} from "../setup/Mocks.sol";
import {Market} from "../setup/Types.sol";

/// @notice Drives the exit book against the real vault: placement, split fills and cancellation. Checks the
///         book never pays out more than a request owns, never burns shares outside the owner's budget, and
///         that a partially filled request stays cancellable with its untouched remainder.
contract ExitBookVaultIntegrationTest is LidoLendSetup {
    using MarketActions for Market;

    uint256 internal constant PRICE = 1.252e36;
    uint256 internal constant LIFETIME = 30 days;

    Erc4626ExitBook internal book;

    address internal lender;
    address internal filler;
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

        address admin = _actor("admin");
        book = new Erc4626ExitBook(admin, LIFETIME);

        lender = _actor("lender");
        filler = _actor("filler");
        receiver = _actor("receiver");

        _fund(m.loanToken, lender, 1_000 ether);
        m.vaultDeposit(lender, 1_000 ether);

        vm.startPrank(admin);
        book.grantRole(book.ALLOWLIST_MANAGER_ROLE(), admin);
        book.setVaultAllowed(m.vault, true);
        vm.stopPrank();

        vm.prank(lender);
        m.vault.approve(address(book), type(uint256).max);
    }

    /// @dev A burst of fills can never exceed the request, and the spent shares never exceed the placement
    ///      quote; the untouched remainder stays cancellable by the owner.
    function testFuzz_fillsAreBoundedByTheRequest(uint96 requestSeed, uint96 fillSeed, uint8 splits) public {
        Market storage m = protocol.markets[0];
        uint256 assets = bound(requestSeed, 1 ether, 500 ether);
        uint256 quote = m.vault.previewWithdraw(assets);
        vm.prank(lender);
        uint256 id = book.placeExitRequest(
            m.vault, assets, receiver, 0, quote, _flatRamp(), block.timestamp + LIFETIME
        );

        uint256 filled;
        uint256 burned;
        uint256 n = 1 + uint256(splits) % 6;
        for (uint256 i; i < n; ++i) {
            (, uint256 left,) = _request(id);
            if (left == 0) break;
            uint256 amount = bound(fillSeed, 1, left) / (i + 1);
            if (amount == 0) amount = 1;
            burned += _fill(id, amount);
            filled += amount;
        }

        (uint256 total, uint256 left,) = _request(id);
        assertEq(filled + left, total, "request accounting split");
        assertLe(filled, assets, "filled more than requested");
        assertLe(burned, quote, "burned above the placement quote");

        if (left != 0) {
            vm.prank(lender);
            book.cancelExitRequest(id);
            (,, ExitStatus status) = _request(id);
            assertEq(uint256(status), uint256(ExitStatus.Cancelled), "cancel status");
        }
    }

    /// @dev Interest accrual raises the share price, so later fills need strictly fewer shares per asset: the
    ///      placement quote must never be tight enough to block a fill.
    function test_interestAccrualKeepsFillsPossible() public {
        Market storage m = protocol.markets[0];
        uint256 assets = 200 ether;
        uint256 quote = m.vault.previewWithdraw(assets);
        vm.prank(lender);
        uint256 id = book.placeExitRequest(
            m.vault, assets, receiver, 1 ether, quote, _flatRamp(), block.timestamp + LIFETIME
        );

        address borrower = _actor("borrower");
        _fund(m.collateralToken, borrower, 1_000 ether);
        m.supplyCollateral(borrower, 1_000 ether);
        m.activateCollateral();
        m.borrow(borrower, 500 ether);
        vm.warp(block.timestamp + 20 days);

        _fill(id, assets);
        (, uint256 left,) = _request(id);
        assertEq(left, 0, "full fill after accrual");
    }

    function _flatRamp() internal pure returns (PriorityRamp memory) {
        return PriorityRamp({startRate: 0, endRate: 0, rampStart: 0, rampEnd: 0});
    }

    function _fill(uint256 id, uint256 amount) internal returns (uint256 burned) {
        uint256 sharesBefore = protocol.markets[0].vault.balanceOf(lender);
        vm.prank(filler);
        book.fillExitRequest(id, amount, filler);
        burned = sharesBefore - protocol.markets[0].vault.balanceOf(lender);
    }

    function _request(uint256 id) internal view returns (uint256 assets, uint256 remaining, ExitStatus status) {
        Request memory r = book.getExitRequest(id);
        return (r.assetsTotal, r.assetsRemaining, r.status);
    }
}
