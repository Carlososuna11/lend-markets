# `settle` of a whole debt reverts at 100% utilization when the borrow share rate is above natural

**Severity:** Low
**Status:** PoC green against the current tree

## Summary

`settle` documents borrow shares as the accounting anchor: "passing the whole holding closes the position exactly"
(`lib/lend/src/LidoLend.sol:465`). The whole holding is exactly what a supplier passes when it wants out of the
market, and it reverts for the top of the supply whenever the market has no free liquidity and the borrow-side
share rate is above its natural `1e6`.

The core converts the cut through assets in both directions (`:467-468`):

```solidity
borrowAssetsCanceled = borrowShares.toAssetsUp(market[id].totalBorrowAssets, market[id].totalBorrowShares);
supplySharesBurned = borrowAssetsCanceled.toSharesUp(market[id].totalSupplyAssets, market[id].totalSupplyShares);
```

With `totalSupplyAssets == totalBorrowAssets` (fully utilized), the ceil in the first line lands on
`totalBorrowAssets + 1` for any cut wide enough, and the second line then asks for
`totalSupplyShares + VIRTUAL_SHARES` supply shares to pay for it — one virtual-share unit (`1e6` shares) more than
the whole supply position, which by definition is all anyone can hold. The guard at `:472` trips:

```
[FAIL: settlement exceeds supply] settle(borrowShares = position.borrowShares, ...)
```

The rate excess that causes the `+1` is created by a share-denominated borrow (`borrow(assets = 0, shares > 0)`),
a supported entry point: an asset-denominated borrow follows the floor conversion and keeps the rate at `1e6`,
while `borrow(0, 1e6 + 1)` mints one share unit more than the natural rate, and later borrows preserve it. A final
asset borrow of all remaining free liquidity then empties the market.

## Impact

- A supplier cannot settle a debt to zero in one call at a fully utilized market; it must settle in pieces small
  enough that the rounded-up assets stay below the supply total, which splits the cut the policy engine just
  bounded instead of letting the closure rule close the position.
- Repeated at the threshold: after any cut, the next wide cut reverts again, because the `+1` cost reappears at
  every asset level (the supply position and the debt both shrink proportionally, and the next request is again
  rounded up).
- Behind the core guard sits a second one: the controller's allowed-slice comparison does not carry the quote's
  whole-position closure rule, so even with the supply burn capped a position-sized cut is one residue over
  `personalAllowedShares` and is rejected with `SettlementExceedsAllowed` for any nonzero LTV target.
- No funds move on the reverted call and nothing is lost; the borrower can also `repay` if it holds the loan token.
  The nuisance is real for adapters and integrations that settle programmatically with a position-sized cut.

Through the vault the symptom softens: `settle` sizes its budget with `_settlementSupplyShares`
(`src/LidoLendERC4626.sol:366-368`), so its cut is capped and the call does not revert, but the same shortfall
stays behind — the PoC leaves a few hundred wei of debt, with the matching supply shares unable to buy one asset
wei, and the next call reverts `NothingSettled`.

## Root cause

The supply side is derived from a borrow-side asset amount that rounds up. At full utilization there is no idle
asset to absorb that up-rounding: the borrow book's `+1` is already the accounting convention (`:504-505` uses
`zeroFloorSub` for it), but on the supply side the same `+1` has to be paid for in supply shares, and the virtual
shares make it cost `VIRTUAL_SHARES` shares on top of the entire market.

The controller's quote knows that a cut spanning the debt closes the position (`settlementSlice:200-202` snaps
`canceledShares` to `position.borrowShares`), but `_handleSettle` compares the cut against the allowed slice
directly (`LidoLendMarketController.sol:557-565`). Both gates therefore treat "the whole position" as slightly too
much, one in share cost and one in share allowance.

## Reproduction

`test/scenario/ScratchSettleTail.t.sol` (green, mock deployment with the default config):

- `test_probe_wholeDebtSettleRevertsAtFullUtilization`: 100 ether supplied straight to the core, 1,000 ether of
  collateral, a `borrow(0, 1e6 + 1)` to lift the rate above natural, then an asset borrow of all remaining
  liquidity (asserted fully utilized and rate above natural), settlement LTV at `1` so the whole debt is allowed;
  `settle(position.borrowShares, ...)` reverts `settlement exceeds supply` while the supplier holds every supply
  share of the market. This is the core's guard; with it out of the way the same call reverts
  `SettlementExceedsAllowed` from the hook.
- `test_probe_tailIsUnsettleable`: the same arrangement, half the debt settles, and the remaining half — the whole
  rest of the position — reverts on the next call.
- `test_probe_naturalRateSettlesWideCut` and `test_probe_vaultSettleLeavesTail` frame the boundary: without the
  rate excess a near-whole cut settles at the natural rate, and the vault path degrades to
  `NothingSettled` dust instead of reverting.

## Recommended fix

Two halves, one per gate. First, the core must not ask the position for more supply shares than it holds; cap the
burn and let the asset cancellation follow:

```solidity
supplySharesBurned = borrowAssetsCanceled.toSharesUp(market[id].totalSupplyAssets, market[id].totalSupplyShares);
uint256 available = position[id][onBehalf].supplyShares;
if (supplySharesBurned > available) {
    supplySharesBurned = available;
    borrowAssetsCanceled = UtilsLib.min(borrowAssetsCanceled, market[id].totalSupplyAssets);
}
```

`borrowSharesCanceled` is already the whole cut, so the debt still closes exactly; only the asset bookkeeping stays
inside the supply total (the `zeroFloorSub` on `:505` already tolerates the `+1`, and `totalSupplyAssets` never
underflows).

Second, the controller hook must accept a cut that spans the position, exactly as the quote's closure rule does
(`SettlementQueueLib.settlementSlice:200`): by the time the core's guard is out of the way the allowed-slice check
becomes the limit, and `personalAllowedShares` is one residue under the whole debt for any LTV target above zero,
so a position-sized cut is rejected with `SettlementExceedsAllowed`:

```solidity
if (cutShares > personalAllowedShares && cutShares < position.borrowShares) {
```

Both edits were applied to the tree as a trial and the PoC's two revert tests went green (the position closes with
`borrowSharesCanceled == position.borrowShares`); they are not part of the branch, which stays at the current tree.
