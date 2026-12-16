// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.36;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {CentrifugeNavOracle, ICentrifugeVault} from "../../src/oracle/CentrifugeNavOracle.sol";
import {TrailingAnchorOracleBase} from "../../src/oracle/TrailingAnchorOracleBase.sol";
import {
    TrailingAnchorOracleModel,
    TrailingAnchorOracleState,
    TrailingAnchorOracleUpdate
} from "../setup/TrailingAnchorOracleModel.sol";
import {ForkNetworks} from "./helpers/ForkNetworks.sol";
import {ForkStack} from "./helpers/ForkStack.sol";

/// @notice Apply 52 weeks of recorded NAV returns to the deployed proxies at the selected mainnet block.
/// @dev Keep the real vault through the first hold. Only subsequent vault values and timestamps are mocked.
contract NavOracleForwardTest is ForkStack {
    using TrailingAnchorOracleModel for TrailingAnchorOracleState;

    uint256 internal constant PERIOD = 52 weeks;
    uint256 internal constant POLL = 5 minutes;
    uint256 internal constant PRICE_SCALE = 1e6; // 18-decimal shares and 6-decimal USDC.
    address internal constant DEJAAA_ORACLE = 0xdB1D4eFB37462BA50610708c13F0d0c8b27BE228;
    address internal constant DEJTRSY_ORACLE = 0xED8C2eCb35353A7Ada106AFE827b42eE2e67aE08;

    // Alphabetical key order for vm.parseJson.
    struct Mark {
        uint256 arrival;
        uint256 marker;
        uint256 nav;
    }

    CentrifugeNavOracle internal oracle;
    ICentrifugeVault internal vault;

    function setUp() public {
        _onlyOnWethWsteth();
        string memory target = vm.envOr("FORK_DEPLOY_SCRIPT", DEFAULT_DEPLOY_SCRIPT);
        string memory run = vm.envOr("FORK_RUN", string(""));
        bool otherRun = bytes(run).length != 0 && keccak256(bytes(run)) != keccak256("mainnet");
        if (otherRun || keccak256(bytes(ForkNetworks.networkOf(target))) != keccak256("mainnet")) {
            vm.skip(true, "NavOracleForward: the deployed oracles are on mainnet");
        }
        _forkNetwork("mainnet");
    }

    function test_deJAAA_pricesEveryMarkFor52Weeks() public {
        _replay(DEJAAA_ORACLE, "deJAAA");
    }

    function test_deJTRSY_pricesEveryMarkFor52Weeks() public {
        _replay(DEJTRSY_ORACLE, "deJTRSY");
    }

    function _replay(address proxy, string memory name) internal {
        assertGt(proxy.code.length, 0, "oracle not deployed at selected block");
        oracle = CentrifugeNavOracle(proxy);
        vault = oracle.VAULT();
        Mark memory seed =
            Mark({arrival: vm.getBlockTimestamp(), marker: vault.priceLastUpdated(), nav: vault.convertToAssets(1e30)});
        TrailingAnchorOracleState memory s = TrailingAnchorOracleModel.read(oracle);
        assertEq(oracle.PRICE_SCALE(), PRICE_SCALE);
        assertEq(oracle.price(), seed.nav * PRICE_SCALE, "original vault");
        emit log_named_uint("start", seed.arrival);
        emit log_named_uint("opening NAV", seed.nav);
        emit log_named_uint("opening anchor", s.anchorPrice);
        emit log_named_uint("opening base", s.basePrice);

        Mark[] memory path = _forward(name, seed);
        uint256 calls;
        for (uint256 i; i < path.length; ++i) {
            Mark memory m = path[i];
            if (i != 0) _publish(m);
            uint256 until = i + 1 < path.length ? path[i + 1].arrival : seed.arrival + PERIOD + 1;
            uint256 sent;
            (s, sent) = _hold(s, m, until);
            calls += sent;
        }
        assertEq(vm.getBlockTimestamp(), seed.arrival + PERIOD);
        assertEq(abi.encode(TrailingAnchorOracleModel.read(oracle)), abi.encode(s));
        emit log_named_uint("projected publications", path.length - 1);
        emit log_named_uint("keeper updates", calls);
        emit log_named_uint("closing NAV", path[path.length - 1].nav);
        emit log_named_uint("closing anchor", s.anchorPrice);
    }

    /// @dev End the historical window at the fork or the last recorded publication, whichever comes first.
    ///      Apply cumulative returns to the opening NAV to avoid compounding rounding errors.
    function _forward(string memory name, Mark memory seed) internal view returns (Mark[] memory path) {
        string memory json = vm.readFile(string.concat("test/fixtures/nav/", name, ".json"));
        Mark[] memory history = abi.decode(vm.parseJson(json), (Mark[]));
        assertGt(history.length, 0, "empty NAV history");
        uint256 end = Math.min(seed.arrival, history[history.length - 1].arrival);
        uint256 first;
        while (first < history.length && history[first].arrival <= end - PERIOD) ++first;
        assertGt(first, 0, "missing reference NAV");
        uint256 afterLast = first;
        while (afterLast < history.length && history[afterLast].arrival <= end) ++afterLast;
        assertGt(afterLast, first, "no publications in window");

        uint256 referenceNav = history[first - 1].nav;
        uint256 offset = seed.arrival + PERIOD - end;
        path = new Mark[](1 + afterLast - first);
        path[0] = seed;
        for (uint256 i = first; i < afterLast; ++i) {
            Mark memory m = history[i];
            path[1 + i - first] = Mark({
                arrival: m.arrival + offset, marker: m.marker + offset, nav: Math.mulDiv(seed.nav, m.nav, referenceNav)
            });
        }
    }

    function _publish(Mark memory m) internal {
        vm.warp(m.arrival);
        vm.mockCall(address(vault), abi.encodeCall(ICentrifugeVault.convertToAssets, (1e30)), abi.encode(m.nav));
        vm.mockCall(address(vault), abi.encodeCall(ICentrifugeVault.priceLastUpdated, ()), abi.encode(uint64(m.marker)));
        assertEq(vault.priceLastUpdated(), m.marker, "source timestamp");
    }

    /// @dev The opening anchor may still be catching up. A pending move can clear on the first in-range poll.
    ///      Between keeper calls the bounds are fixed, and freshness is tightest in the last second of the hold.
    function _hold(TrailingAnchorOracleState memory s, Mark memory m, uint256 until)
        internal
        returns (TrailingAnchorOracleState memory, uint256 calls)
    {
        assertEq(vm.getBlockTimestamp(), m.arrival);
        assertLt(m.arrival, until);
        assertLe(m.marker, m.arrival);
        assertTrue(s.withinBounds(m.nav), "model price outside bounds");
        assertEq(oracle.price(), m.nav * PRICE_SCALE, "before keeper");
        uint256 tick = Math.ceilDiv(m.arrival, POLL) * POLL;
        while (tick < until && (s.pendingAnchorAt != 0 || s.anchorPrice != m.nav)) {
            if (s.pendingAnchorAt == 0) {
                tick = Math.max(tick, Math.ceilDiv(s.anchorAt + 1 hours, POLL) * POLL);
                if (tick >= until) break;
            }
            TrailingAnchorOracleUpdate memory expected = s.update(m.nav, false, tick);
            if (expected.anchorSet || expected.pendingAnchorCleared) {
                vm.warp(tick);
                assertEq(uint8(expected.outcome), uint8(TrailingAnchorOracleBase.UpdateOutcome.WithinBounds));
                assertEq(uint8(oracle.updateAnchor()), uint8(expected.outcome));
                s = expected.next;
                assertEq(oracle.anchorPrice(), s.anchorPrice);
                assertEq(oracle.basePrice(), s.basePrice);
                assertEq(oracle.anchorAt(), s.anchorAt);
                assertEq(oracle.pendingAnchorAt(), 0);
                assertEq(oracle.pendingAnchorPrice(), 0);
                assertEq(oracle.price(), m.nav * PRICE_SCALE, "after drift");
                ++calls;
            }
            tick += POLL;
        }
        vm.warp(until - 1);
        assertLe(until - 1 - m.marker, oracle.MAX_PRICE_AGE(), "stale mark");
        assertEq(oracle.price(), m.nav * PRICE_SCALE, "end of hold");
        return (s, calls);
    }
}
