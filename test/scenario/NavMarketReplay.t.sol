// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {CentrifugeNavOracle} from "../../src/oracle/CentrifugeNavOracle.sol";
import {TrailingAnchorOracleBase as Anchor} from "../../src/oracle/TrailingAnchorOracleBase.sol";
import {OssifiableProxy} from "../../src/proxy/OssifiableProxy.sol";

import {MockERC20} from "../setup/Mocks.sol";
import {MockCentrifugeVault} from "../setup/NavSourceMocks.sol";
import {
    TrailingAnchorOracleModel,
    TrailingAnchorOracleState,
    TrailingAnchorOracleUpdate
} from "../setup/TrailingAnchorOracleModel.sol";

/// @notice Replay recorded de-token observations and separate, normalized stress paths on fresh proxies.
/// @dev The keeper, vote and committee clocks are scenario assumptions.
contract NavMarketReplayTest is Test {
    using TrailingAnchorOracleModel for TrailingAnchorOracleState;

    uint256 internal constant WAD = 1e18;
    uint256 internal constant POLL = 5 minutes;
    uint256 internal constant MAX_AGE = 7 days;
    uint256 internal constant VOTE_DELAY = 21 days;
    uint256 internal constant HISTORY_END = 1_797_250_667; // Exclusive, 2026-12-14 12:17:47 UTC.
    uint256 internal constant FEB_26 = 1_582_675_200; // 2020-02-26 00:00 UTC.
    uint256 internal constant CRISIS_SIGNAL_AT = FEB_26 + 22 days; // March 19, a day below the lower bound.
    uint256 internal constant CREDIT_2023_START = 1_672_358_400;
    uint256 internal constant BILLS_2024_START = 1_703_808_000;
    uint256 internal constant PRICE_SCALE = 1e6; // 18-decimal shares, 6-decimal USDC.
    address internal constant COMMITTEE = address(0xACCE);

    enum Market {
        DeJAAA,
        DeJTRSY
    }
    enum Path {
        Rebound,
        Delayed,
        Flat
    }
    enum Policy {
        Keeper,
        Crisis,
        GrowthControl,
        Growth
    }

    // Alphabetical field order for vm.parseJson. The vault timestamp can predate the publication.
    struct Mark {
        uint256 arrival;
        uint256 marker;
        uint256 nav;
    }

    struct Point {
        uint256 day;
        uint256 level;
    }

    struct Replay {
        TrailingAnchorOracleState state;
        Market market;
        Policy policy;
        uint256 cadence;
        uint256 signal;
        uint256 executed;
        uint256 accepted;
        bool previousFastWeek;
        bool below;
        uint256 sideSince;
        uint256 stoppedAt;
        uint256 interruptions;
        uint256 downtime;
        uint256 longest;
    }

    MockCentrifugeVault internal vault;
    CentrifugeNavOracle internal oracle;

    // ---
    // RECORDED VAULT HISTORY
    // ---

    function test_history_deJAAA() public {
        _history("deJAAA", Market.DeJAAA, 1_754_496_527, 339, 4137);
    }

    function test_history_deJTRSY() public {
        _history("deJTRSY", Market.DeJTRSY, 1_756_414_031, 327, 1057);
    }

    // ---
    // CREDIT STRESS
    // ---

    function test_stress_deJAAA_covid_keeperOnly() public {
        _check({
            replay: _crisis(Path.Rebound, Policy.Keeper),
            signalAt: CRISIS_SIGNAL_AT,
            interruptions: 21,
            totalDowntime: 3468 hours,
            longestInterruption: 109 days,
            stoppedAtEnd: true,
            priceAcceptances: 0
        });
    }

    function test_stress_deJAAA_covid_daoIntervention() public {
        _check({
            replay: _crisis(Path.Rebound, Policy.Crisis),
            signalAt: CRISIS_SIGNAL_AT,
            interruptions: 15,
            totalDowntime: 792 hours,
            longestInterruption: 26 days,
            stoppedAtEnd: false,
            priceAcceptances: 0
        });
    }

    function test_stress_deJAAA_delayedRecovery_keeperOnly() public {
        _check({
            replay: _crisis(Path.Delayed, Policy.Keeper),
            signalAt: CRISIS_SIGNAL_AT,
            interruptions: 21,
            totalDowntime: 3468 hours,
            longestInterruption: 81 days,
            stoppedAtEnd: true,
            priceAcceptances: 0
        });
    }

    function test_stress_deJAAA_delayedRecovery_daoIntervention() public {
        _check({
            replay: _crisis(Path.Delayed, Policy.Crisis),
            signalAt: CRISIS_SIGNAL_AT,
            interruptions: 15,
            totalDowntime: 828 hours,
            longestInterruption: 26 days,
            stoppedAtEnd: false,
            priceAcceptances: 4
        });
    }

    function test_stress_deJAAA_permanentLoss_keeperOnly() public {
        _check({
            replay: _crisis(Path.Flat, Policy.Keeper),
            signalAt: CRISIS_SIGNAL_AT,
            interruptions: 6,
            totalDowntime: 8340 hours,
            longestInterruption: 345 days,
            stoppedAtEnd: true,
            priceAcceptances: 0
        });
    }

    function test_stress_deJAAA_permanentLoss_daoIntervention() public {
        _check({
            replay: _crisis(Path.Flat, Policy.Crisis),
            signalAt: CRISIS_SIGNAL_AT,
            interruptions: 6,
            totalDowntime: 684 hours,
            longestInterruption: 26 days,
            stoppedAtEnd: false,
            priceAcceptances: 1
        });
    }

    function test_stress_deJAAA_rateHikes() public {
        Mark[] memory path = _index("credit2022", 1_640_908_800, 252);
        _check({
            replay: _run(path, 1_672_444_800, Market.DeJAAA, Policy.Keeper, POLL),
            signalAt: 0,
            interruptions: 24,
            totalDowntime: 288 hours,
            longestInterruption: 12 hours,
            stoppedAtEnd: false,
            priceAcceptances: 0
        });
    }

    // ---
    // TREASURY STRESS
    // ---

    function test_stress_deJTRSY_covid() public {
        Mark[] memory path = _index("bills2020", FEB_26, 72);
        _check({
            replay: _run(path, FEB_26 + 104 days, Market.DeJTRSY, Policy.Keeper, POLL),
            signalAt: 0,
            interruptions: 0,
            totalDowntime: 0,
            longestInterruption: 0,
            stoppedAtEnd: false,
            priceAcceptances: 0
        });
    }

    function test_stress_deJTRSY_covid_slowKeeper() public {
        Mark[] memory path = _index("bills2020", FEB_26, 72);
        _check({
            replay: _run(path, FEB_26 + 104 days, Market.DeJTRSY, Policy.Keeper, 6 hours),
            signalAt: 0,
            interruptions: 1,
            totalDowntime: 12 hours,
            longestInterruption: 12 hours,
            stoppedAtEnd: false,
            priceAcceptances: 0
        });
    }

    // ---
    // SUSTAINED GROWTH
    // ---

    function test_highYield_deJAAA_keeperOnly() public {
        _check({
            replay: _growth(Market.DeJAAA, Policy.GrowthControl),
            signalAt: CREDIT_2023_START + 13 days,
            interruptions: 10,
            totalDowntime: 7260 hours,
            longestInterruption: 260 days,
            stoppedAtEnd: true,
            priceAcceptances: 0
        });
    }

    function test_highYield_deJAAA_daoIntervention() public {
        _check({
            replay: _growth(Market.DeJAAA, Policy.Growth),
            signalAt: CREDIT_2023_START + 13 days,
            interruptions: 8,
            totalDowntime: 96 hours,
            longestInterruption: 12 hours,
            stoppedAtEnd: false,
            priceAcceptances: 0
        });
    }

    function test_highYield_deJTRSY_keeperOnly() public {
        _check({
            replay: _growth(Market.DeJTRSY, Policy.GrowthControl),
            signalAt: BILLS_2024_START + 12 days,
            interruptions: 2,
            totalDowntime: 8028 hours,
            longestInterruption: 334 days,
            stoppedAtEnd: true,
            priceAcceptances: 0
        });
    }

    function test_highYield_deJTRSY_daoIntervention() public {
        _check({
            replay: _growth(Market.DeJTRSY, Policy.Growth),
            signalAt: BILLS_2024_START + 12 days,
            interruptions: 1,
            totalDowntime: 12 hours,
            longestInterruption: 12 hours,
            stoppedAtEnd: false,
            priceAcceptances: 0
        });
    }

    // ---
    // OBSERVATIONS
    // ---

    function _history(string memory name, Market market, uint256 start, uint256 observations, uint256 updates)
        internal
    {
        Mark[] memory marks = abi.decode(_fixture(name), (Mark[]));
        assertEq(marks.length, observations);
        assertEq(marks[0].arrival, start);
        TrailingAnchorOracleState memory s = _deploy(market, marks[0]);
        uint256 calls;
        for (uint256 i; i < marks.length; ++i) {
            Mark memory m = marks[i];
            uint256 until = i + 1 < marks.length ? marks[i + 1].arrival : HISTORY_END;
            assertLt(m.arrival, until);
            _at(m.arrival, m);
            assertEq(oracle.price(), m.nav * PRICE_SCALE, "before keeper");
            uint256 tick = Math.ceilDiv(Math.max(m.arrival, s.anchorAt + 1 hours), POLL) * POLL;
            while (tick < until && s.anchorPrice != m.nav) {
                _at(tick, m);
                s = _update(s, m.nav, tick);
                ++calls;
                assertEq(s.pendingAnchorAt, 0);
                assertEq(oracle.price(), m.nav * PRICE_SCALE, "after drift");
                tick += 1 hours;
            }
            _at(until - 1, m);
            assertEq(oracle.price(), m.nav * PRICE_SCALE, "end of hold");
        }
        assertEq(calls, updates, "keeper schedule");
    }

    function _fixture(string memory name) internal view returns (bytes memory) {
        return vm.parseJson(vm.readFile(string.concat("test/fixtures/nav/", name, ".json")));
    }

    function _index(string memory name, uint256 start, uint256 count) internal view returns (Mark[] memory path) {
        Point[] memory points = abi.decode(_fixture(name), (Point[]));
        assertEq(points.length, count);
        assertEq(points[0].day, 0);
        assertEq(points[0].level, 100_000);
        path = new Mark[](count);
        for (uint256 i; i < count; ++i) {
            uint256 t = start + points[i].day * 1 days;
            path[i] = Mark({arrival: t, marker: t, nav: points[i].level * 1e13});
        }
    }

    /// @dev All three continuations agree through April 9. The flat and late cases keep publishing fresh marks.
    ///      Delay the rebound by four weeks by inserting four flat weeks, preserving subsequent publication gaps.
    function _crisis(Path continuation, Policy policy) internal returns (Replay memory r) {
        Mark[] memory path = _index("credit2020", FEB_26, 253);
        uint256 end = FEB_26 + 366 days;
        if (continuation != Path.Rebound) path = _extendLoss(path, end, continuation == Path.Delayed);
        r = _run(path, end, Market.DeJAAA, policy, POLL);
    }

    function _extendLoss(Mark[] memory original, uint256 end, bool delayed) internal pure returns (Mark[] memory path) {
        uint256 split = FEB_26 + 43 days;
        path = new Mark[](original.length * 2);
        uint256 n;
        uint256 level;
        for (uint256 i; i < original.length; ++i) {
            Mark memory m = original[i];
            if (m.arrival == split) level = m.nav;
            if (m.arrival <= split) {
                path[n++] = m;
            } else if (!delayed || m.arrival <= split + 28 days) {
                path[n++] = Mark({arrival: m.arrival, marker: m.marker, nav: level});
            }
        }
        assertEq(level, 0.9577e18);
        if (delayed) {
            for (uint256 i; i < original.length; ++i) {
                Mark memory m = original[i];
                uint256 later = m.arrival + 28 days;
                if (m.arrival > split && later <= end) path[n++] = Mark({arrival: later, marker: later, nav: m.nav});
            }
        }
        Mark[] memory trimmed = new Mark[](n);
        for (uint256 i; i < n; ++i) {
            trimmed[i] = path[i];
        }
        return trimmed;
    }

    function _growth(Market market, Policy policy) internal returns (Replay memory r) {
        Mark[] memory path;
        uint256 end;
        if (market == Market.DeJAAA) {
            path = _index("credit2023", CREDIT_2023_START, 251);
            end = 1_703_894_400;
        } else {
            path = _index("bills2024", BILLS_2024_START, 253);
            end = 1_735_689_600;
        }
        r = _run(path, end, market, policy, POLL);
    }

    // ---
    // STRESS CLOCK
    // ---

    /// @dev Day-aligned inputs. On ties publish, execute the vote, run the keeper, then let the committee
    ///      review the current mark. Elapsed time runs up to end, including a final observation exactly at end.
    function _run(Mark[] memory path, uint256 end, Market market, Policy policy, uint256 cadence)
        internal
        returns (Replay memory r)
    {
        r.market = market;
        r.cadence = cadence;
        r.policy = policy;
        r.state = _deploy(market, path[0]);
        for (uint256 i; i < path.length; ++i) {
            Mark memory m = path[i];
            uint256 until = i + 1 < path.length ? path[i + 1].arrival : end + 1;
            assertLt(m.arrival, until);
            assertEq(m.arrival % cadence, 0);
            assertLe(until - 1 - m.marker, MAX_AGE);
            uint256 t = m.arrival;
            while (t < until) {
                _at(t, m);
                if (t == m.arrival) _checkPrice(r.state, m.nav);
                if (_hasVote(policy) && r.signal != 0 && t == r.signal + VOTE_DELAY) _execute(r, t);
                _poll(r, t, m.nav);
                _observe(r, path, i, t);
                _checkPrice(r.state, m.nav);
                uint256 next = _next(r, m.nav, t, until);
                if (r.stoppedAt != 0) {
                    uint256 boundary = Math.min(next, end);
                    r.downtime += boundary - t;
                    r.longest = Math.max(r.longest, boundary - r.stoppedAt);
                }
                t = next;
            }
            _at(until - 1, m);
            _checkPrice(r.state, m.nav);
        }
    }

    /// @dev Skip idle polls, but never skip a pending window opening, its first expired tick,
    ///      the first eligible drift, a day of price failure or an executable vote.
    function _next(Replay memory r, uint256 q, uint256 t, uint256 until) internal pure returns (uint256 next) {
        TrailingAnchorOracleState memory s = r.state;
        next = until;
        if (s.pendingAnchorAt != 0) {
            uint256 wake = t < s.opensAt() ? s.opensAt() : s.closesAt() + 1;
            next = Math.min(next, Math.ceilDiv(wake, r.cadence) * r.cadence);
        } else if (q != s.anchorPrice && !(q < s.anchorPrice && s.anchorPrice <= s.floor())) {
            next = Math.min(next, Math.ceilDiv(Math.max(t + 1, s.anchorAt + 1 hours), r.cadence) * r.cadence);
        }
        if (r.sideSince != 0 && t < r.sideSince + 1 days) next = Math.min(next, r.sideSince + 1 days);
        if (r.signal != 0 && t < r.signal + VOTE_DELAY) next = Math.min(next, r.signal + VOTE_DELAY);
        assertGt(next, t);
    }

    function _poll(Replay memory r, uint256 t, uint256 q) internal {
        TrailingAnchorOracleState memory s = r.state;
        if (s.pendingAnchorAt == 0 && s.withinBounds(q) && (s.anchorPrice == q || t < s.anchorAt + 1 hours)) return;
        r.state = _update(s, q, t);
    }

    function _update(TrailingAnchorOracleState memory s, uint256 q, uint256 t)
        internal
        returns (TrailingAnchorOracleState memory)
    {
        TrailingAnchorOracleUpdate memory expected = s.update(q, false, t);
        Anchor.UpdateOutcome outcome = expected.outcome;
        if (
            outcome == Anchor.UpdateOutcome.PendingAnchorHeld || outcome == Anchor.UpdateOutcome.AnchorOnFloor
                || outcome == Anchor.UpdateOutcome.AnchorOnCeiling
        ) return s;
        assertEq(uint8(oracle.updateAnchor()), uint8(outcome));
        _checkState(expected.next);
        return expected.next;
    }

    function _observe(Replay memory r, Mark[] memory path, uint256 i, uint256 t) internal {
        Mark memory m = path[i];
        TrailingAnchorOracleState memory s = r.state;
        bool below = m.nav < s.lowerBound();
        bool stopped = below || m.nav > s.upperBound();
        if (!stopped) {
            r.stoppedAt = 0;
            r.sideSince = 0;
        } else {
            if (r.stoppedAt == 0) {
                ++r.interruptions;
                r.stoppedAt = t;
            }
            if (r.sideSince == 0 || below != r.below) r.sideSince = t;
            r.below = below;
        }
        if (r.signal == 0) {
            if (r.policy == Policy.Growth || r.policy == Policy.GrowthControl) {
                if (_growthAlert(r, path, i, t)) r.signal = t;
            } else if (below && s.anchorPrice == s.floor() && t >= r.sideSince + 1 days) {
                r.signal = t;
            }
        }
        if (r.policy != Policy.Crisis || r.executed == 0 || !stopped || t != m.arrival) return;
        if (t < Math.max(r.executed, r.sideSince) + 1 days) return;
        if (s.anchorPrice != (below ? s.floor() : s.ceiling())) return;
        _accept(r, t, m.nav);
    }

    /// @dev Both funds watch an upward pending anchor above base. For bills also check for two
    ///      consecutive publications growing faster than 40 bp per 30 days over the prior 7–12 days.
    function _growthAlert(Replay memory r, Mark[] memory path, uint256 i, uint256 t) internal pure returns (bool) {
        Mark memory m = path[i];
        TrailingAnchorOracleState memory s = r.state;
        if (s.pendingAnchorAt == t && m.nav > s.anchorPrice && m.nav > s.basePrice) return true;
        if (r.market != Market.DeJTRSY || t != m.arrival) return false;
        uint256 j = i;
        while (j > 0 && t - path[j].arrival < 7 days) --j;
        uint256 elapsed = t - path[j].arrival;
        uint256 old = path[j].nav;
        bool fast = elapsed >= 7 days && elapsed <= 12 days && m.nav >= s.basePrice && m.nav > old
            && (m.nav - old) * 30 days * 10_000 > old * 40 * elapsed;
        bool consecutive = r.previousFastWeek && fast;
        r.previousFastWeek = fast;
        return consecutive;
    }

    // ---
    // MODELED GOVERNANCE
    // ---

    function _hasVote(Policy policy) internal pure returns (bool) {
        return policy == Policy.Growth || policy == Policy.Crisis;
    }

    /// @dev A parameter vote never resets the anchor or the base. Only the crisis vote also grants a distinct
    ///      committee permission to accept later marks. The test contract stands in for the DAO Agent.
    function _execute(Replay memory r, uint256 t) internal {
        assertEq(r.executed, 0);
        r.executed = t;
        Anchor.Parameters memory p = _parameters(r.market);
        if (r.policy == Policy.Crisis) {
            p.maxPriceAboveAnchor = 0.0025e18;
            p.maxAnchorContinuousRiseRate = 0.09e18;
            p.maxAnchorAboveBase = 0.004e18;
        } else if (r.market == Market.DeJAAA) {
            p.maxPriceAboveAnchor = 0.0025e18;
            p.maxAnchorContinuousRiseRate = 0.12e18;
            p.maxAnchorBelowBase = 0.031e18;
        } else {
            p.maxPriceAboveAnchor = 0.001e18;
        }
        uint256 lltv = r.market == Market.DeJAAA ? 0.94e18 : 0.965e18;
        assertTrue(TrailingAnchorOracleModel.sized(p, lltv));
        bytes32 manager = oracle.MANAGER_ROLE();
        oracle.grantRole(manager, address(this));
        oracle.setParameters(p);
        oracle.revokeRole(manager, address(this));
        r.state = r.state.withParameters(p);
        _checkState(r.state);
        _checkPostVoteLimits(lltv);
        if (r.policy == Policy.Crisis) oracle.grantRole(oracle.PRICE_ACCEPTOR_ROLE(), COMMITTEE);
    }

    /// @dev Assume an independent party has confirmed exactly this fresh NAV. The clock only determines eligibility.
    function _accept(Replay memory r, uint256 t, uint256 nav) internal {
        _checkPrice(r.state, nav);
        vm.prank(COMMITTEE);
        oracle.acceptPrice(nav, nav);
        r.state = r.state.accepted(nav, t);
        _checkState(r.state);
        assertEq(oracle.price(), nav * PRICE_SCALE);
        r.stoppedAt = 0;
        r.sideSince = 0;
        ++r.accepted;
    }

    // ---
    // ASSERTIONS AND FIXTURE
    // ---

    /// @dev Check the values actually stored after the vote. Round the debt and incentive up at each step
    ///      and the available collateral down. A parameter change can also leave the anchor outside its new limits.
    function _checkPostVoteLimits(uint256 lltv) internal view {
        TrailingAnchorOracleState memory s = TrailingAnchorOracleModel.read(oracle);
        uint256 incentive = TrailingAnchorOracleModel.liquidationIncentive(lltv);
        uint256 required = Math.mulDiv(lltv, incentive, WAD, Math.Rounding.Ceil);
        required = Math.mulDiv(required, WAD + s.maxPriceAboveAnchor, WAD, Math.Rounding.Ceil);
        required = Math.mulDiv(required, WAD + s.maxAnchorAboveBase, WAD, Math.Rounding.Ceil);
        uint256 available = Math.mulDiv(WAD - s.maxAnchorBelowBase, WAD - s.maxPriceBelowAnchor, WAD);
        assertGe(available, required, "post-vote coverage");
        assertGe(s.anchorPrice, s.floor(), "anchor below new floor");
        assertLe(s.anchorPrice, s.ceiling(), "anchor above new ceiling");
    }

    function _check(
        Replay memory replay,
        uint256 signalAt,
        uint256 interruptions,
        uint256 totalDowntime,
        uint256 longestInterruption,
        bool stoppedAtEnd,
        uint256 priceAcceptances
    ) internal view {
        assertEq(replay.signal, signalAt, "first signal time");
        assertEq(replay.interruptions, interruptions, "price interruptions");
        assertEq(replay.downtime, totalDowntime, "unpriced seconds");
        assertEq(replay.longest, longestInterruption, "longest interruption");
        assertEq(replay.stoppedAt != 0, stoppedAtEnd, "unpriced at cutoff");
        assertEq(replay.accepted, priceAcceptances, "price acceptances");
        if (stoppedAtEnd) {
            assertEq(
                replay.state.anchorPrice,
                replay.below ? replay.state.floor() : replay.state.ceiling(),
                "stopped at limit"
            );
        }
        assertEq(replay.executed, _hasVote(replay.policy) ? replay.signal + 21 days : 0, "decision time");
        assertEq(oracle.getRoleMemberCount(oracle.MANAGER_ROLE()), 0);
        assertEq(oracle.getRoleMemberCount(oracle.PRICE_ACCEPTOR_ROLE()), replay.policy == Policy.Crisis ? 1 : 0);
        assertEq(oracle.hasRole(oracle.PRICE_ACCEPTOR_ROLE(), COMMITTEE), replay.policy == Policy.Crisis);
        assertFalse(oracle.hasRole(oracle.DEFAULT_ADMIN_ROLE(), COMMITTEE));
    }

    function _checkPrice(TrailingAnchorOracleState memory s, uint256 q) internal {
        if (s.withinBounds(q)) {
            assertEq(oracle.price(), q * PRICE_SCALE);
        } else {
            vm.expectRevert(abi.encodeWithSelector(Anchor.PriceOutOfBounds.selector, q, s.lowerBound(), s.upperBound()));
            oracle.price();
        }
    }

    function _checkState(TrailingAnchorOracleState memory s) internal view {
        assertEq(abi.encode(TrailingAnchorOracleModel.read(oracle)), abi.encode(s));
    }

    function _at(uint256 t, Mark memory m) internal {
        vm.warp(t);
        vault.setCurrentPrice(m.nav);
        vault.setPriceAge(t - m.marker);
    }

    function _deploy(Market market, Mark memory seed) internal returns (TrailingAnchorOracleState memory s) {
        MockERC20 usdc = new MockERC20("USD Coin", "USDC", 6);
        MockERC20 share = new MockERC20("Fund share", "SHARE", 18);
        vault = new MockCentrifugeVault(address(share), address(usdc));
        _at(seed.arrival, seed);
        address impl = address(new CentrifugeNavOracle(address(vault), MAX_AGE, address(usdc), address(share)));
        bytes memory init =
            TrailingAnchorOracleModel.initializeCall(address(this), _parameters(market), seed.nav, seed.nav);
        oracle = CentrifugeNavOracle(address(new OssifiableProxy(impl, address(this), init)));
        s = s.withParameters(_parameters(market)).accepted(seed.nav, seed.arrival);
        _checkState(s);
        assertEq(oracle.getRoleMemberCount(oracle.MANAGER_ROLE()), 0);
        assertEq(oracle.getRoleMemberCount(oracle.PRICE_ACCEPTOR_ROLE()), 0);
        assertEq(oracle.price(), seed.nav * PRICE_SCALE);
    }

    function _parameters(Market market) internal pure returns (Anchor.Parameters memory) {
        bool credit = market == Market.DeJAAA;
        return Anchor.Parameters({
            maxPriceAboveAnchor: credit ? uint64(0.0015e18) : uint64(0.0005e18),
            maxPriceBelowAnchor: credit ? uint64(0.0025e18) : uint64(0.001e18),
            maxAnchorContinuousRiseRate: credit ? uint64(0.07e18) : uint64(0.055e18),
            maxAnchorContinuousFallRate: credit ? uint64(0.01e18) : uint64(0.005e18),
            maxAnchorBelowBase: credit ? uint64(0.0335e18) : uint64(0.019e18),
            maxAnchorAboveBase: credit ? uint64(0.006e18) : uint64(0.0005e18),
            reanchorDelay: 12 hours,
            reanchorWindow: 1 days
        });
    }
}
