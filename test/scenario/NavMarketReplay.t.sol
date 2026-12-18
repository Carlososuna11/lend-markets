// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.36;

import {Test, console} from "forge-std/Test.sol";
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
    /// @dev From the first signal to the vote's execution: two Aragon votes, the minimum Dual Governance timelock
    ///      and a week to prepare; the fast vote is one Aragon vote, the timelock and a day to prepare.
    uint256 internal constant VOTE_DELAY = 21 days;
    uint256 internal constant FAST_VOTE_DELAY = 10 days;
    uint256 internal constant HISTORY_END = 1_797_250_667; // Exclusive, 2026-12-14 12:17:47 UTC.
    uint256 internal constant FEB_26 = 1_582_675_200; // 2020-02-26 00:00 UTC.
    uint256 internal constant CRISIS_SIGNAL_AT = FEB_26 + 12 days; // March 9, the first price stop.
    uint256 internal constant CREDIT_2023_START = 1_672_358_400;
    uint256 internal constant BILLS_2024_START = 1_703_808_000;
    uint256 internal constant SYNTHETIC_START = 1_758_542_400; // 2025-09-22 12:00 UTC, a Monday.
    uint256 internal constant PRICE_SCALE = 1e6; // 18-decimal shares, 6-decimal USDC.
    address internal constant COMMITTEE = address(0xACCE);
    uint256 internal constant COMMITTEE_DELAY = 2 hours; // To check that the published NAV is genuine.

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
        uint256 voteDelay;
        uint256 signal;
        uint256 executed;
        uint256 accepted;
        bool previousFastWeek;
        bool below;
        uint256 stoppedAt;
        uint256 interruptions;
        uint256 downtime;
        uint256 longest;
        uint256 firstLongStop;
        bool firstLongStopBelow;
    }

    /// @dev One run of the recorded NAV with one keeper drift age. `peakBoundUse` is the largest share of the gap
    ///      from the anchor to a bound that a NAV took on arrival, in bp: 10 000 is on the bound. `meanBoundUse` is
    ///      the mean over the arrivals.
    struct Drift {
        uint256 calls;
        uint256 interruptions;
        uint256 downtime;
        uint256 peakBoundUse;
        uint256 meanBoundUse;
    }

    MockCentrifugeVault internal vault;
    CentrifugeNavOracle internal oracle;
    uint256 internal voteDelay = VOTE_DELAY; // From the first signal to the vote's execution.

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
    // KEEPER DRIFT AGE
    // ---

    /// @dev The keeper's drift age is the bots' `anchor.maxAgeSeconds`: how old the anchor must be before the keeper
    ///      moves it within the bounds. Run with `-vv` for the table of calls, price stops and bound use per age.
    function test_history_deJAAA_driftAgeSweep() public {
        Drift memory hourly = _sweep("deJAAA", abi.decode(_fixture("deJAAA"), (Mark[])), HISTORY_END, Market.DeJAAA);
        assertEq(hourly.calls, 4137, "hourly keeper schedule");
        assertEq(hourly.downtime, 0, "hourly keeper keeps the price");
    }

    function test_history_deJTRSY_driftAgeSweep() public {
        Drift memory hourly = _sweep("deJTRSY", abi.decode(_fixture("deJTRSY"), (Mark[])), HISTORY_END, Market.DeJTRSY);
        assertEq(hourly.calls, 1057, "hourly keeper schedule");
        assertEq(hourly.downtime, 0, "hourly keeper keeps the price");
    }

    /// @dev The 2020 paths of `test_stress_deJAAA_covid_keeperOnly` and `test_stress_deJTRSY_covid`, keeper alone.
    function test_stress_deJAAA_covid_driftAgeSweep() public {
        Mark[] memory path = _index("credit2020", FEB_26, 253);
        Drift memory hourly = _sweep("deJAAA, 2020 credit", path, FEB_26 + 366 days, Market.DeJAAA);
        assertEq(hourly.interruptions, 20, "hourly keeper: price interruptions");
        assertEq(hourly.downtime, 3480 hours, "hourly keeper: unpriced seconds");
    }

    function test_stress_deJTRSY_covid_driftAgeSweep() public {
        Mark[] memory path = _index("bills2020", FEB_26, 72);
        Drift memory hourly = _sweep("deJTRSY, 2020 bills", path, FEB_26 + 104 days, Market.DeJTRSY);
        assertEq(hourly.downtime, 0, "hourly keeper keeps the price");
    }

    // ---
    // CREDIT STRESS
    // ---

    function test_stress_deJAAA_covid_keeperOnly() public {
        _check({
            replay: _crisis(Path.Rebound, Policy.Keeper),
            signalAt: CRISIS_SIGNAL_AT,
            interruptions: 20,
            totalDowntime: 3480 hours,
            longestInterruption: 109 days,
            stoppedAtEnd: true,
            priceAcceptances: 0
        });
    }

    function test_stress_deJAAA_covid_daoIntervention() public {
        _check({
            replay: _crisis(Path.Rebound, Policy.Crisis),
            signalAt: CRISIS_SIGNAL_AT,
            interruptions: 20,
            totalDowntime: 378 hours,
            longestInterruption: 290 hours,
            stoppedAtEnd: false,
            priceAcceptances: 15
        });
    }

    function test_stress_deJAAA_delayedRecovery_keeperOnly() public {
        _check({
            replay: _crisis(Path.Delayed, Policy.Keeper),
            signalAt: CRISIS_SIGNAL_AT,
            interruptions: 20,
            totalDowntime: 3480 hours,
            longestInterruption: 81 days,
            stoppedAtEnd: true,
            priceAcceptances: 0
        });
    }

    function test_stress_deJAAA_delayedRecovery_daoIntervention() public {
        _check({
            replay: _crisis(Path.Delayed, Policy.Crisis),
            signalAt: CRISIS_SIGNAL_AT,
            interruptions: 20,
            totalDowntime: 378 hours,
            longestInterruption: 290 hours,
            stoppedAtEnd: false,
            priceAcceptances: 15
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
            interruptions: 10,
            totalDowntime: 358 hours,
            longestInterruption: 290 hours,
            stoppedAtEnd: false,
            priceAcceptances: 5
        });
    }

    /// @dev The same drawdown with a fast vote, executed on March 19 with the anchor on the floor: the committee
    ///      ends that stop two hours later, and each later stop within two hours.
    function test_stress_deJAAA_covid_fastVote() public {
        voteDelay = FAST_VOTE_DELAY;
        _check({
            replay: _crisis(Path.Rebound, Policy.Crisis),
            signalAt: CRISIS_SIGNAL_AT,
            interruptions: 26,
            totalDowntime: 126 hours,
            longestInterruption: 26 hours,
            stoppedAtEnd: false,
            priceAcceptances: 21
        });
    }

    function test_stress_deJAAA_delayedRecovery_fastVote() public {
        voteDelay = FAST_VOTE_DELAY;
        _check({
            replay: _crisis(Path.Delayed, Policy.Crisis),
            signalAt: CRISIS_SIGNAL_AT,
            interruptions: 26,
            totalDowntime: 126 hours,
            longestInterruption: 26 hours,
            stoppedAtEnd: false,
            priceAcceptances: 21
        });
    }

    function test_stress_deJAAA_permanentLoss_fastVote() public {
        voteDelay = FAST_VOTE_DELAY;
        _check({
            replay: _crisis(Path.Flat, Policy.Crisis),
            signalAt: CRISIS_SIGNAL_AT,
            interruptions: 16,
            totalDowntime: 106 hours,
            longestInterruption: 26 hours,
            stoppedAtEnd: false,
            priceAcceptances: 11
        });
    }

    function test_stress_deJAAA_rateHikes() public {
        Mark[] memory path = _index("credit2022", 1_640_908_800, 252);
        _check({
            replay: _run(path, 1_672_444_800, Market.DeJAAA, Policy.Keeper, POLL),
            signalAt: 1_645_660_800, // 2022-02-24, the first price stop.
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
            signalAt: FEB_26 + 9 days,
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
    // SYNTHETIC CREDIT PATH
    // ---

    /// @dev `NavOracleReplay`'s credit fund path, about twice as volatile as deJAAA's history, with deJAAA's
    ///      parameters and this keeper: the price stops on its sharpest days, and each stop ends within a day.
    function test_synthetic_deJAAA() public {
        _check({
            replay: _run(_creditPath(), SYNTHETIC_START + 366 days - 1, Market.DeJAAA, Policy.Keeper, POLL),
            signalAt: SYNTHETIC_START + 115 days, // The first price stop.
            interruptions: 6,
            totalDowntime: 84 hours,
            longestInterruption: 24 hours,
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

    /// @dev Replays a NAV path once per drift age on a fresh proxy, up to `end`, exclusive, and returns the hourly
    ///      row for the caller to pin. The other rows are logged, not pinned: they are the input to choose the age.
    function _sweep(string memory name, Mark[] memory marks, uint256 end, Market market)
        internal
        returns (Drift memory hourly)
    {
        uint256 span = end - marks[0].arrival;
        uint24[10] memory ages =
            [uint24(1 hours), 2 hours, 3 hours, 4 hours, 5 hours, 6 hours, 8 hours, 10 hours, 12 hours, 1 days];
        console.log(string.concat(name, ", ", vm.toString(span / 1 days), " days"));
        console.log("age_h | calls | calls/day | stops | unpriced_h | peak bound use % | mean bound use %");
        for (uint256 a; a < ages.length; ++a) {
            Drift memory d = this.driftReplay(marks, end, market, ages[a]);
            console.log(
                string.concat(
                    vm.toString(ages[a] / 1 hours),
                    " | ",
                    vm.toString(d.calls),
                    " | ",
                    _hundredths(d.calls * 100 days / span),
                    " | ",
                    vm.toString(d.interruptions),
                    " | ",
                    _hundredths(d.downtime * 100 / 1 hours),
                    " | ",
                    _hundredths(d.peakBoundUse),
                    " | ",
                    _hundredths(d.meanBoundUse)
                )
            );
            if (ages[a] == 1 hours) hourly = d;
        }
    }

    /// @dev One replay in its own call frame: a sweep's replays together exceed the test's memory limit.
    function driftReplay(Mark[] memory marks, uint256 end, Market market, uint256 maxAge)
        external
        returns (Drift memory)
    {
        return _driftReplay(marks, end, market, maxAge);
    }

    /// @dev The bots' keeper on a five-minute grid: each poll sends the update that records or applies a pending
    ///      anchor or drops one, and a drift once the anchor is `maxAge` old. Idle polls are skipped.
    function _driftReplay(Mark[] memory marks, uint256 end, Market market, uint256 maxAge)
        internal
        returns (Drift memory d)
    {
        TrailingAnchorOracleState memory s = _deploy(market, marks[0]);
        bool stopped;
        for (uint256 i; i < marks.length; ++i) {
            Mark memory m = marks[i];
            uint256 until = i + 1 < marks.length ? marks[i + 1].arrival : end;
            _at(m.arrival, m);
            _checkPrice(s, m.nav);
            uint256 use = _boundUse(s, m.nav);
            d.peakBoundUse = Math.max(d.peakBoundUse, use);
            d.meanBoundUse += use;
            uint256 t = m.arrival;
            uint256 tick = Math.ceilDiv(t, POLL) * POLL;
            while (true) {
                uint256 next = Math.min(tick, until);
                bool out = !s.withinBounds(m.nav);
                if (out) {
                    if (!stopped) ++d.interruptions;
                    d.downtime += next - t;
                }
                stopped = out;
                if (next == until) break;
                t = tick;
                _at(t, m);
                if (_isDue(s, m.nav, t, maxAge)) {
                    s = _update(s, m.nav, t);
                    ++d.calls;
                }
                _checkPrice(s, m.nav);
                tick = _nextPoll(s, m.nav, t, maxAge, until);
            }
        }
        d.meanBoundUse /= marks.length;
    }

    /// @dev Whether the keeper sends `updateAnchor()` at this poll.
    function _isDue(TrailingAnchorOracleState memory s, uint256 q, uint256 t, uint256 maxAge)
        internal
        pure
        returns (bool)
    {
        TrailingAnchorOracleUpdate memory u = s.update(q, false, t);
        if (u.outcome == Anchor.UpdateOutcome.WithinBounds) {
            return s.pendingAnchorAt != 0 || (u.next.anchorAt != s.anchorAt && t >= s.anchorAt + maxAge);
        }
        return u.outcome == Anchor.UpdateOutcome.PendingAnchorRecorded
            || u.outcome == Anchor.UpdateOutcome.PendingAnchorApplied;
    }

    /// @dev The first poll after `t` that can send: a pending window's opening or its first expired tick, or the
    ///      anchor reaching `maxAge`. With none of them nothing changes before the next NAV.
    function _nextPoll(TrailingAnchorOracleState memory s, uint256 q, uint256 t, uint256 maxAge, uint256 until)
        internal
        pure
        returns (uint256)
    {
        uint256 wake = until;
        if (s.pendingAnchorAt != 0) wake = t < s.opensAt() ? s.opensAt() : s.closesAt() + 1;
        else if (s.withinBounds(q) && s.anchorPrice != q && t < s.anchorAt + maxAge) wake = s.anchorAt + maxAge;
        return Math.max(t + POLL, Math.ceilDiv(wake, POLL) * POLL);
    }

    /// @dev The NAV's distance from the anchor as a share of the gap to the bound on its side, in bp.
    function _boundUse(TrailingAnchorOracleState memory s, uint256 q) internal pure returns (uint256) {
        uint256 anchor = s.anchorPrice;
        if (q == anchor) return 0;
        uint256 room = q > anchor ? s.upperBound() - anchor : anchor - s.lowerBound();
        uint256 gap = q > anchor ? q - anchor : anchor - q;
        return room == 0 ? type(uint256).max : gap * 10_000 / room;
    }

    function _hundredths(uint256 value) internal pure returns (string memory) {
        uint256 fraction = value % 100;
        return string.concat(vm.toString(value / 100), fraction < 10 ? ".0" : ".", vm.toString(fraction));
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
        assertEq(r.firstLongStop, FEB_26 + 21 days, "the first stop past one delay: March 18");
        assertTrue(r.firstLongStopBelow, "the first stop past one delay: on the floor");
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

    /// @dev `NavOracleReplay._businessDaySeries(CREDIT_DAILY, CREDIT_NOISE, CREDIT_DIP_DAY, CREDIT_DIP)`: business-day
    ///      strikes of a 4.25% yield with up to 0.08% of noise either way and a 0.21% fall on day 163, from 1.05,
    ///      scaled to deJAAA's NAV of about 1.0586 in December 2026. One fresh mark a day.
    function _creditPath() internal pure returns (Mark[] memory path) {
        path = new Mark[](366);
        uint256 nav = 1.05e18;
        uint256 lastStrike;
        for (uint256 d; d <= 365; ++d) {
            uint256 weekday = d % 7;
            if (d != 0 && weekday < 5 && !(d / 7 == 13 && weekday >= 3)) {
                if (d == 163) {
                    nav = Math.mulDiv(nav, WAD - 0.0021e18, WAD);
                } else {
                    nav += Math.mulDiv(nav, uint256(0.0425e18) / 365 * (d - lastStrike), WAD);
                    uint256 move = uint256(keccak256(abi.encode(d))) % (2 * 0.0008e18 + 1);
                    nav = Math.mulDiv(nav, WAD - 0.0008e18 + move, WAD);
                }
                lastStrike = d;
            }
            uint256 t = SYNTHETIC_START + d * 1 days;
            path[d] = Mark({arrival: t, marker: t, nav: Math.mulDiv(nav, 1.0586e18, 1.05e18)});
        }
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
        r.voteDelay = voteDelay;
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
                if (_hasVote(policy) && r.signal != 0 && t == r.signal + r.voteDelay) _execute(r, t);
                _poll(r, t, m.nav);
                _observe(r, path, i, t);
                _checkLongStop(r, t);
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
    ///      the first eligible drift, the committee's acceptance or an executable vote.
    function _next(Replay memory r, uint256 q, uint256 t, uint256 until) internal pure returns (uint256 next) {
        TrailingAnchorOracleState memory s = r.state;
        next = until;
        if (s.pendingAnchorAt != 0) {
            uint256 wake = t < s.opensAt() ? s.opensAt() : s.closesAt() + 1;
            next = Math.min(next, Math.ceilDiv(wake, r.cadence) * r.cadence);
        } else if (q != s.anchorPrice && !(q < s.anchorPrice && s.anchorPrice <= s.floor())) {
            next = Math.min(next, Math.ceilDiv(Math.max(t + 1, s.anchorAt + 1 hours), r.cadence) * r.cadence);
        }
        uint256 acceptAt = Math.max(r.executed, r.stoppedAt) + COMMITTEE_DELAY;
        if (r.executed != 0 && r.stoppedAt != 0 && t < acceptAt) next = Math.min(next, acceptAt);
        if (r.signal != 0 && t < r.signal + r.voteDelay) next = Math.min(next, r.signal + r.voteDelay);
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
        } else {
            if (r.stoppedAt == 0) {
                ++r.interruptions;
                r.stoppedAt = t;
            }
            r.below = below;
        }
        if (r.signal == 0) {
            if (r.policy == Policy.Growth || r.policy == Policy.GrowthControl) {
                if (_growthAlert(r, path, i, t)) r.signal = t;
            } else if (stopped) {
                r.signal = t;
            }
        }
        if (r.policy != Policy.Crisis || r.executed == 0 || !stopped) return;
        if (t < Math.max(r.executed, r.stoppedAt) + COMMITTEE_DELAY) return;
        _accept(r, t, m.nav);
    }

    /// @dev A stop that outlasts one re-anchor delay holds the anchor on the floor with the NAV below the bounds, or
    ///      on the ceiling with the NAV above them. Records when the first such stop began, and its side.
    function _checkLongStop(Replay memory r, uint256 t) internal pure {
        TrailingAnchorOracleState memory s = r.state;
        if (r.stoppedAt == 0 || t < r.stoppedAt + s.reanchorDelay) return;
        assertEq(s.anchorPrice, r.below ? s.floor() : s.ceiling(), "a stop past one delay sits on a limit");
        if (r.firstLongStop != 0) return;
        r.firstLongStop = r.stoppedAt;
        r.firstLongStopBelow = r.below;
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

    /// @dev The committee accepts the published NAV `COMMITTEE_DELAY` after a stop begins, or after the vote for a
    ///      stop already under way, assuming it has confirmed the NAV by then.
    function _accept(Replay memory r, uint256 t, uint256 nav) internal {
        _checkPrice(r.state, nav);
        vm.prank(COMMITTEE);
        oracle.acceptPrice(nav, nav);
        r.state = r.state.accepted(nav, t);
        _checkState(r.state);
        assertEq(oracle.price(), nav * PRICE_SCALE);
        r.stoppedAt = 0;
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
        assertEq(replay.executed, _hasVote(replay.policy) ? replay.signal + replay.voteDelay : 0, "decision time");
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
            maxAnchorBelowBase: credit ? uint64(0.03e18) : uint64(0.019e18),
            maxAnchorAboveBase: credit ? uint64(0.006e18) : uint64(0.0005e18),
            reanchorDelay: 12 hours,
            reanchorWindow: 1 days
        });
    }
}
