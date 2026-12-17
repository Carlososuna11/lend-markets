# Settlement slices are capped by the debt, never by the collateral

**Severity:** Medium (liveness; no loss of funds)
**Status:** PoC green against the current tree
**Area:** `src/libs/SettlementQueueLib.sol`, `src/LidoLendERC4626.sol`, `src/controllers/LidoLendMarketController.sol`

## Summary

`SettlementQueueLib::settlementSlice` bounds every cut by the borrower's debt and by the caller's budget, but
never by the collateral the borrower actually holds. On an underwater position the policy cut reaches (or is
promoted to) the whole debt, so the core prices a collateral seizure above the borrower's collateral and
rejects the call:

```solidity
// lib/lend/src/LidoLend.sol:479 — before the controller hook at :481
require(seizedAssets <= collateral, ErrorsLib.SETTLEMENT_EXCEEDS_COLLATERAL);
```

The revert unwinds the whole outer call. For `fallbackExit` that includes the liquid leg already serviced from
idle liquidity, and for `settle` it includes every borrower already cut from the list. Both quote views
(`settlementFor`, `nextSettlementBorrower`) keep returning the full-debt cut as if the core could execute it.

The library already models the *opposite* bound — the "too small" direction — and reports it as "no cut" so the
caller never receives a reverting quote:

```solidity
// SettlementQueueLib.sol:211-213
if (_seizedCollateral(marketView, canceledShares) == 0) return slice;
```

Nothing models the "too large" direction. This is the missing other half of that same guard, and it fires on
ordinary-size positions with the deployment's own configuration.

## Root cause

`settlementSlice` clamps `sliceAssets` to `debtAssets` (`allowedSliceAssets`, lines 165-170) and then only checks
the seizure against zero (`_seizedCollateral == 0`). The collateral comparison is left entirely to the core,
which rejects instead of clamping:

- The personal policy (`_settlementLtvSlice`) needs a cut above the whole debt to bring the LTV anywhere below
  the current one when the current one is ≥ 100 %, so `sliceAssets == debtAssets` and the full-close branch clamps
  `canceledShares` to the whole position. Every settle of an underwater borrower with a settlement LTV reverts.
- The root policy reaches the same place without a personal LTV: the LTV-step target saturates below 1, so
  `sliceToLtv` returns more than the debt and `allowedSliceAssets` clamps it to the debt. With the deployment's
  `sliceFloorAssets = 10e18` the same holds for any position whose debt is under 10 tokens, and `_strandsDust`
  promotes any near-full cut to the whole debt below `fullCutBelowCollateral = 10e18`.

The risk key is `borrowShares / collateral` and the LTV is that ratio times a market-common factor, so the queue
root is always the highest-LTV tracked borrower, i.e. the first to go underwater. One underwater position at the
root is enough to revert every settlement in the market until it is liquidated or repaid.

## Impact

- `fallbackExit` reverts as a whole. The lender receives none of the liquidity the liquid leg had already
  covered, although the exit could have made partial progress (exactly the harm M-1 fixed for the dust direction).
- `settle` with an explicit list reverts as soon as the list reaches an underwater borrower; earlier borrowers in
  the list are unwound with it.
- Keepers and integrators reading `settlementFor` / `nextSettlementBorrower` receive a nonzero, non-executable cut.
- The `SettlementBadDebt` gate never runs for these calls: the core's check precedes `_handleSettle`. The caller
  sees an opaque string instead of the documented error.

Cleanup exists and is permissionless (`liquidate`, or `liquidateBadDebt` once bad debt is realized), so this is a
liveness failure, not a loss of funds.

## Reproduction

`test/scenario/BadDebtFullCut.t.sol` (all five tests pass):

- `test_control_solventRootCloses` — control: the same position settles while solvent.
- `test_underwaterPersonalSettleReverts` — personal LTV, a 30 % price drop, `settle` reverts with
  `settlement exceeds collateral`.
- `test_underwaterRootSettleReverts` — no personal LTV; asserts `nextSettlementBorrower(0)` quotes the whole debt,
  then `fallbackExit` reverts.
- `test_liquidLegIsUnwoundWithTheSettle` — liquidity far below the request; the revert rolls back the liquid
  withdrawal too (shares and receiver balance unchanged).
- `test_liquidationClearsTheBlock` — a liquidation empties the entry, after which the exit settles again.

`test/scenario/UnderwaterPersonalSettle.t.sol` reaches the same state through ordinary market life rather than a
single shock: an early 97 %-LTV position, interest at high utilization, then a 5 % drop. The root is the
underwater position and the quote still reports the whole debt as the cut.

## Difference from the acknowledged findings

- **M-1** (resolved): dust debt whose seizure rounds to zero — `SETTLEMENT_SLICE_TOO_SMALL`. Different direction,
  and the fix for it is the `_seizedCollateral == 0` guard this finding shows to be one-sided.
- **M-6** (acknowledged): a *solvent* root whose collateral value rounds below one base unit, where the gate
  reverts with `SettlementBadDebt`. Ours needs no dust: the position is underwater in exact arithmetic, the slice
  is wrong, and the gate is not what reverts. Fixing M-6's `_isBadDebt` precision alone does not fix this.

## Recommended fix

Cap the slice by the collateral value, mirroring the existing zero-seizure guard: compute the collateral value as
`Math.mulDiv(position.collateral, marketView.price, ORACLE_PRICE_SCALE)` and fold it into the `Math.min` chain of
`allowedSliceAssets`, and/or lower `canceledShares` in `settlementSlice` until
`_seizedCollateral(marketView, canceledShares) <= position.collateral`. Keep the full-close branch only when the
full cut fits; otherwise the existing zero-seizure guard already collapses the cut.

---

# Low: `nextSettlementBorrower(type(uint256).max)` panics

`SharesMathLib.toAssetsDown`/`toSharesDown` multiply in 256 bits (`MathLib.mulDivDown` is `(x * y) / d`, with no
512-bit path). A budget near `type(uint256).max` overflows the intermediate product and panics with `0x11`:

- `nextSettlementBorrower(type(uint256).max)` and `settlementFor(borrower, type(uint256).max)` revert on any
  non-empty market (`test/scenario/ProbeConversions.t.sol` isolates `max.toAssetsDown(1e20, 1e26)`).
- `0` is the documented "no limit" sentinel and works, but `max` is the natural allowance-style argument and it is
  accepted as a supply-share budget everywhere else, so integrators hit the panic.

Fix: use `Math.mulDiv` (OpenZeppelin — already imported in `SettlementQueueLib`) for the budget conversion, or
treat `type(uint256).max` as the unlimited sentinel.
