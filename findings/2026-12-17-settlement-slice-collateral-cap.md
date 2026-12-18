# Settlement slices are capped by the debt, never by the collateral

**Severity:** Low
**Status:** PoC green against the current tree; adversarially reviewed (verdict PARTIAL, see the last section) and amended

## Summary

`SettlementQueueLib::settlementSlice` bounds every cut by the borrower's debt and by the caller's budget, but
never by the collateral the borrower actually holds. On an underwater position the policy cut reaches (or is
promoted to) the whole debt, so the core prices a collateral seizure above the borrower's collateral and
rejects the call:

```solidity
// lib/lend/src/LidoLend.sol:479 — before the controller hook at :481
require(seizedAssets <= collateral, ErrorsLib.SETTLEMENT_EXCEEDS_COLLATERAL);
```

Because that check precedes `_hook`, the caller gets the core's `settlement exceeds collateral` instead of the
controller's designed `SettlementBadDebt`, and both quote views keep returning the non-executable cut:

```solidity
// src/interfaces/ILidoLendMarketController.sol:222-223 — the promise the views break
/// @dev ... The slice quotes zero `borrowShares` when no executable cut is available.
// src/libs/SettlementQueueLib.sol:178-180 — the invariant with exactly one hole
/// @dev ... The seizure is checked the way the core checks it, so a cut the core would reject is returned as
/// no cut instead.
```

The library already models the *opposite* bound — the "too small" direction:

```solidity
// SettlementQueueLib.sol:211-213
if (_seizedCollateral(marketView, canceledShares) == 0) return slice;
```

Nothing models the "too large" direction. This is the missing other half of that same guard. It fires on
ordinary-size positions with the deployment's own configuration; dust is not required.

## Root cause

`settlementSlice` clamps `sliceAssets` to `debtAssets` (`allowedSliceAssets`, lines 165-170) and then only checks
the seizure against zero. The collateral comparison is left entirely to the core, which rejects instead of
clamping:

- Any position at or above 100 % LTV whose borrower set a personal settlement LTV: the target is below the
  current LTV only if the LTV step clears it, otherwise `sliceToLtv` needs a cut above the whole debt to bring
  the LTV below the current one, so `sliceAssets == debtAssets`, the full-close branch clamps `canceledShares` to
  the whole position, and every settle of that borrower reverts.
- The root policy reaches the same place without a personal LTV: while `currentLtv ∈ [WAD, WAD + ltvStepBps)` the
  step target saturates below 1, so `sliceToLtv` returns more than the debt and `allowedSliceAssets` clamps it to
  the debt. With the deployment's `sliceFloorAssets = 10e18` the same holds for any position whose debt is under
  10 tokens, and `_strandsDust` promotes any near-full cut to the whole debt below
  `fullCutBelowCollateral = 10e18`. `_strandsDust` also hides this case actively: it measures the remainder with
  `saturatingSub`, so an over-long cut never reads as over-long.

The risk key is `borrowShares / collateral` and LTV is that ratio times a market-common factor, so the queue root
is always the highest-LTV tracked borrower, i.e. the first to go underwater.

## Impact

What the missing cap actually costs today:

1. **The quotes lie.** `settlementFor` and `nextSettlementBorrower` return a nonzero cut the core cannot execute
   for any underwater borrower, violating the documented "zero `borrowShares` when no executable cut is
   available". The vault's own `fallbackExit` consumes that quote internally, so the lie propagates into its own
   path.
2. **Wrong error, wrong layer.** The failure arrives as the core's `settlement exceeds collateral` at
   `LidoLend.sol:479`, before the controller's policy gate at `:481 → _handleSettle`. Integrators and keepers
   cannot distinguish "the root has bad debt" (designed, M-6) from "the slice is mis-sized", and the documented
   `hasBadDebt()` pre-check does not cover a listed borrower that is not the root.
3. **The invariant is one-sided.** The library's stated contract ("a cut the core would reject is returned as no
   cut instead") holds for the too-small direction only.

What it does **not** cost, and where the earlier draft of this report overstated:

The bad-debt gate (`_handleSettle`, :550-551) reverts with `SettlementBadDebt` whenever the queue root is bad
debt, and by design any borrower can be targeted but never to bypass the root. Since the root is by construction
the first to go underwater, an underwater position is normally the root, the gate fires anyway, and a collateral
cap alone does *not* make the settlements run again — it only turns the opaque core revert into the designed
one. Verified with a probe: once a request is sized small enough that the budget-shrunk cut fits under the
collateral, the core passes and the call still reverts with `SettlementBadDebt` (`0xf7a43c68`). So the "the exit
could have made partial progress" framing belongs mostly to the gate's accepted behaviour, not to this cap.

The cap is still load-bearing, for three reasons: it is the only bound that survives the moment the gate stops
being the universal block (fixing M-6's `_isBadDebt` rounding, or relaxing the gate to per-borrower); it already
governs today the sub-unit band where keys tie and a non-root listed position can be underwater while the root
is not; and it is what makes the views honest regardless of the gate.

Cleanup exists and is permissionless (`liquidate`, or `liquidateBadDebt` once bad debt is realized), so there is
no loss of funds.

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

`test/scenario/ScratchSeverityProbe.t.sol` (written by the reviewer) sizes the same exit down until the core
check passes and shows the error moving from `settlement exceeds collateral` to `SettlementBadDebt`
(`0xf7a43c68`), plus the Low below.

## Difference from the acknowledged findings

- **M-1** (resolved): dust debt whose seizure rounds to zero — `SETTLEMENT_SLICE_TOO_SMALL`, the too-small
  direction. Its fix is the `_seizedCollateral == 0` guard this finding shows to be one-sided.
- **M-6** (acknowledged): a *solvent* root whose collateral value rounds below one base unit, where the gate
  reverts with `SettlementBadDebt`. Ours needs no dust, fails on the core's own check and never reaches the gate.
  The two share the "market settles nothing while the root is bad debt" behaviour, which is where the overlap
  noted above comes from; the slice defect is independent of it and survives an M-6 fix.

## Recommended fix

Cap the slice by the collateral value, mirroring the existing zero-seizure guard: compute the collateral value as
`Math.mulDiv(position.collateral, marketView.price, ORACLE_PRICE_SCALE)` and fold it into the `Math.min` chain of
`allowedSliceAssets`, and/or lower `canceledShares` in `settlementSlice` until
`_seizedCollateral(marketView, canceledShares) <= position.collateral`. Keep the full-close branch only when the
full cut fits; otherwise the existing zero-seizure guard already collapses the cut. Do not expect the fix alone
to unblock a market whose root is underwater: the bad-debt gate still does.

---

# Low: `nextSettlementBorrower(type(uint256).max)` panics

`SharesMathLib.toAssetsDown`/`toSharesDown` multiply in 256 bits (`MathLib.mulDivDown` is `(x * y) / d`, no
512-bit path). A budget near `type(uint256).max` overflows the intermediate product and panics with `0x11`:

- `nextSettlementBorrower(type(uint256).max)` and `settlementFor(borrower, type(uint256).max)` revert on any
  non-empty market, both confirmed through the public controller surface.
- `0` is the documented "no limit" sentinel and works, but `max` is the natural allowance-style argument and is
  accepted as a supply-share budget everywhere else, so integrators hit the panic.

Fix: use `Math.mulDiv` (OpenZeppelin — already imported in `SettlementQueueLib`) for the budget conversion, or
treat `type(uint256).max` as the unlimited sentinel.

---

# Adversarial review

A separate model (GLM-5.3-uncensored, read + bash over this worktree) re-derived every claim from the code, ran
the PoCs and wrote the probe test. Verdict: **PARTIAL** — the mechanism, the ordering and the Low are confirmed
end to end, and the report was amended for the one real error: the original severity (Medium) and the "the exit
could have made partial progress" impact were mostly attributable to the accepted bad-debt gate rather than to
the missing cap. Severity is now Low. No PoC changed.
