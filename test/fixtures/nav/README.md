# NAV replay inputs

Run `forge test --offline --match-contract 'NavOracleReplay|NavMarketReplay' -vv` with the pinned submodules and compilers. [NavOracleReplay](../../scenario/NavOracleReplay.t.sol) covers generic asset classes. [NavMarketReplay](../../scenario/NavMarketReplay.t.sol) checks price availability on fresh proxies, with a mock vault and the first observation as both base and anchor. It does not replay borrowers, liquidation proceeds or live governance.

## Market settings

The two parameter sets come from the Ethereum initialization events for
[deJAAA](https://etherscan.io/tx/0x17bf7f6d6ac8da33470bc39091ccb4ae248479bca1ab005a4628de4c7c767cd5#eventlog)
and [deJTRSY](https://etherscan.io/tx/0x078840268d40150e0811fdfb9489851469740e3161f3d3bc9ee50cbd2794be79#eventlog).
Both use a 12-hour delay, a 24-hour window and a seven-day maximum price age. The age limit is
a constructor argument. Rates are continuous annual rates. All six columns below use basis points.

| Market | Price above anchor | Price below anchor | Rise | Fall | Anchor below base | Anchor above base |
|---|---:|---:|---:|---:|---:|---:|
| deJAAA | 15 | 25 | 700 | 100 | 335 | 60 |
| deJTRSY | 5 | 10 | 550 | 50 | 190 | 5 |

## Recorded vault states

| File | Centrifuge pool | First block time (UTC) | States | Keeper updates |
|---|---:|---|---:|---:|
| [deJAAA](deJAAA.json) | 281474976710659 | 2025-08-06 16:08:47 | 339 | 4,137 |
| [deJTRSY](deJTRSY.json) | 281474976710660 | 2025-08-28 20:47:11 | 327 | 1,057 |

Both windows end immediately before 2026-12-14 12:17:47 UTC, the timestamp of [block 26628462](https://etherscan.io/block/26628462). For deJTRSY we start at the [first publication after the initial gap](https://etherscan.io/tx/0x79fc86e13dddac1060c6f968e9dd24e00edbd2aab0a70e4800ad001a7bc80013). This excludes the first two states and the roughly three weeks between the early marks and the next report. The test makes no claim about availability before that publication.

1. Query the [older Spoke](https://etherscan.io/address/0xd30da1d7f964e5f6c2d9fe2aaa97517f6b23fa2b#code)
   and [newer Spoke](https://etherscan.io/address/0xec3582fcdc34078a4b7a8c75a5a3ae46f48525ab#code)
   from block 18500000. Use the pool ID and the first share class, encoded as the eight-byte
   pool ID followed by the eight-byte integer 1. Keep the USDC asset only.
2. Read `UpdateSharePrice(uint64,bytes16,uint256,uint64)` and
   `UpdateAssetPrice(uint64,bytes16,address,uint256,uint256,uint64)`.
   The newer Spoke uses `uint128` for the price immediately before the last timestamp.
3. Apply logs in block and log-index order, keeping the final state in each block.
   Use integer seconds for `arrival` (block time) and `marker` (later of the two computation times).
   All observed USDC prices equal 10^18, so `nav` is the share price in 18-decimal units.
   Include repeated NAVs and asset-only updates. Keep the JSON values as integers throughout.
4. Keep every state from the start shown above up to the exclusive cutoff. Both share tokens use 18 decimals and USDC uses six. The mock keeps the original computation time as the mark ages.

The keeper polls on five-minute UTC boundaries and waits at least one hour between ordinary drift updates. It can record a pending move immediately and apply it when the delay expires. We assume immediate inclusion. The replay skips idle polls and checks the actual oracle against an independent state model after each update. For recorded history it checks the exact price before any call at each publication, after each drift and in the last second of every hold.

## Forward replay on deployed oracles

[NavOracleForward](../../fork/NavOracleForward.t.sol) uses the [deJAAA](https://etherscan.io/address/0x9c9468e6b9a6d2b2e30f2080B2FD2a03ee0224De) and [deJTRSY](https://etherscan.io/address/0xED8C2eCb35353A7Ada106AFE827b42eE2e67aE08) proxies on the selected mainnet fork. As in `NavOracleSources`, a single mainnet market runs the suite. In the full market matrix it runs once on the mainnet WETH/wstETH target. The recorded-run mode uses the latest block. Leave `FORK_RUN` unset for the historical commands below. With `RPC_URL` exported, run the first command at the current head. The loop repeats the same tests at three historical blocks, including one where both anchors lag the NAV. Historical runs need an RPC serving those blocks. Both proxies exist from block 26599087.

```bash
forge test --match-path test/fork/NavOracleForward.t.sol -vv
for block in 26602053 26611060 26631346; do
  FORK_BLOCK="$block" forge test --match-path test/fork/NavOracleForward.t.sol -vv || exit 1
done
```

The opening price, timestamps, anchor, base, pending state and limits come from the selected block. The keeper can move the anchor during the first hold. The test reads the real vault until the first projected publication, then mocks only the vault conversion and its timestamp.

Each token uses a 52-week window ending at the earlier of the fork time and its last JSON observation. The reference NAV is the last value available at the start of that window. For each subsequent observation, multiply the opening vault NAV by the historical NAV and divide by the reference NAV, rounding down once. Shift arrival and computation timestamps together to put the window immediately after the fork. This preserves publication gaps and age at publication, including on forks newer than the fixtures. The historical files supply the return pattern, without added yield or noise.

The price must match the active NAV at every publication, after each update and through each hold. An independent model predicts anchor and base movements from the opening state through the last second. They can lag the NAV at either end. The logs include publication and keeper counts for comparison across blocks. A stale or out-of-bounds price fails the test.

## Stress inputs

These files approximate other instruments. None is a de-token price history. Each row gives a zero-based calendar day and a level relative to 100,000 at the start. For the ETFs, compound (current NAV + cash distribution on the ex-date) / previous NAV and round each resulting cumulative level to the nearest integer, half up. One unit equals 0.1 bp of the initial value. Use the unrounded series for the next step.

| File | First and last mark (UTC) | Marks | Source |
|---|---|---:|---|
| [credit2020](credit2020.json) | 2020-02-26 to 2021-02-26 | 253 | Senior CLO index reconstruction |
| [credit2022](credit2022.json) | 2021-12-31 to 2022-12-30 | 252 | US JAAA ETF |
| [credit2023](credit2023.json) | 2022-12-30 to 2023-12-29 | 251 | US JAAA ETF |
| [bills2020](bills2020.json) | 2020-02-26 to 2020-06-08 | 72 | State Street BIL |
| [bills2024](bills2024.json) | 2023-12-29 to 2024-12-31 | 253 | State Street BIL |

For JAAA use [cent-rounded NAV](https://www.moneydj.com/ETF/X/Basic/Basic0003.xdjhtm?etfid=JAAA) and [Janus Henderson distributions](https://www.janushenderson.com/en-us/investor/annual-distributions-supplemental-tax-documents-etf). For BIL use State Street's [NAV history](https://www.ssga.com/library-content/products/fund-data/etfs/us/navhist-us-en-bil.xlsx) and [distributions](https://www.ssga.com/library-content/products/fund-data/etfs/us/spdr-etf-historical-distributions.xlsx).

The [CLOSE index](https://www.palmersquarecap.com/clo-indices/palmer-square-clo-senior-debt-index) includes senior AAA and AA tranches at issuance. Through 2020-08-12, the reconstruction uses the [chart's drawdown trace](https://gov.ethenafoundation.com/t/proposal-jaaa-as-usde-backing-asset/797/2), with a March 24 trough of 91.67% and a return to the initial high on August 12. Interpolate August 13–14 to the August 17 reading, then use the level trace relative to 114.72 through December. In January and February 2021, add an equal adjustment to the ETF log returns within each month to match the [published monthly CLOSE returns on page 2](https://www.palmersquarecap.com/doccenter/295dd13e9d764d20bb687f2267c8d79b#page=2) of 0.30% and 0.06%. The plotted levels and dates are estimates. The assumed publication schedule includes some market holidays, such as May 25, 2020. Small differences can change crossing times. The file fixes the exact inputs to the regression.

Assume each new mark arrives fresh at midnight UTC. Hold it until the next publication. The credit crisis ends at the final observation exactly 366 days after the start. The ETF runs hold the last mark for one more day. The slower BIL run polls every six hours. On ties publish first, execute any due vote, run the keeper, then evaluate the current mark. The tests integrate time without a price, count interruptions and check the longest interruption, the terminal state and the number of price acceptances.

## Paired scenarios

Each pair uses the same inputs and keeper. Only the intervention run executes a vote 21 days after the first signal. This delay and the decisions below are test assumptions. The admin temporarily grants itself the manager role, applies the indicated changes and revokes that role in one transaction. The sizing checks in this suite apply only to the post-vote parameters, at 94% LLTV for credit or 96.5% for bills. The initial settings are inputs to the availability replay. These checks evaluate each simulated decision in isolation. They do not establish coverage across parameter changes or test an operational response time.

- **Credit crisis.** Signal once NAV has spent a day below the lower bound and the anchor is at the floor at the time of the check. The anchor can reach the floor during that day. On April 9 the vote sets the upper price tolerance to 25 bp, the annual rise rate to 900 bp and the anchor premium limit to 40 bp. It also grants a separate committee the price acceptor role. The committee needs a new publication, at least a full day since both the vote and the start of the current same-side interruption, and an anchor at the corresponding limit. The test assumes independent confirmation of the current NAV and accepts exactly that value. This decision rule belongs to the simulation. The role itself does not enforce it.
- **Crisis continuations.** All paths coincide through April 9. Compare the reconstructed rebound with fresh publications at the April 9 value for the rest of the year, and with four flat weeks followed by the same rebound shifted 28 days. Both alternatives use the same end date. Decisions use only observations already available.
- **Sustained credit growth.** Signal on a new upward pending anchor with NAV above base. Set the upper price tolerance to 25 bp, annual rise rate to 1,200 bp and maximum anchor discount to 310 bp.
- **Sustained bill growth.** Signal on the earlier of the same upward pending event or two consecutive fast publications at or above base. For each, compare with the latest mark 7–12 days earlier and require growth above 40 bp per 30 days, prorated by elapsed time. Set the upper price tolerance to 10 bp.

Neither growth vote authorizes price acceptance. The 2022 credit and 2020 bill runs use the keeper alone.
