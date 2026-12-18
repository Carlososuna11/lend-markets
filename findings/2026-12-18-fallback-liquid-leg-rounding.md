# `fallbackExit`: the liquid leg's share rounding can swallow the settle leg

**Severity:** Informational
**Status:** PoC green against the current tree

## Summary

`fallbackExit` documents its liquid/settle split like this (`src/LidoLendERC4626.sol:276-278`):

```solidity
/// @dev Pays out available market liquidity first, then settles the remainder. ... Otherwise it
///      withdraws the exact liquid asset amount, so share rounding cannot strand liquidity, and
///      settles the rest against borrowers the controller selects.
```

The partial branch is built on `previewWithdraw`, which rounds shares **up**:

```solidity
// src/LidoLendERC4626.sol:302-307
} else {
    // partial liquid exit, settle leg for the remainder
    sharesBurned = previewWithdraw(liquidAssets);
    loanAssets = liquidAssets;
}
_withdraw(_msgSender(), receiver, owner, loanAssets, sharesBurned);
```

When free liquidity falls short of the request's redemption value by less than one asset wei,
`previewWithdraw(liquidAssets)` rounds up onto the caller's whole balance. `sharesBurned == shares`, the remainder at
`:312` is zero, and three things happen that the comment says should not:

1. the settle leg is skipped entirely (no collateral seized, no debt canceled);
2. the whole balance is burned although the withdrawal paid less than its redemption value;
3. the shortfall is lost, not carried anywhere — the exit book only sees a zero remainder.

The shortfall is bounded by one share price (below one asset wei here), so this is dust, but it is a real hole in
the "share rounding cannot strand liquidity" invariant and it is reachable with the deployment's own configuration
on any position, not only dust balances.

## Root cause

The full-liquidity branch compares the request's floor-rounded value against liquidity (`:298`), while the partial
branch converts liquidity back to shares with `Ceil`. The two roundings meet at the same boundary: for any
`liquidAssets` in `(previewRedeem(shares) - TV/S, previewRedeem(shares))` the `Ceil` conversion returns `shares`, so
the branch that was chosen because liquidity does *not* cover the request ends up burning as if it did.

## Impact

- At most one share price in assets per call (sub-wei to one wei for 18-dec loan tokens), burned for nothing.
- The remainder never reaches the settle leg or the exit book, so a caller sitting exactly on the line gets a
  cash-only exit even when settleable borrowers exist.
- Repeated by many small exits, the vault accumulates the same sub-wei rounding at every boundary call, all of it
  paid by the exiting holder.

## Reproduction

`test/scenario/ScratchLiquidEdge.t.sol` (`test_probe_tinyPositionLosesValueWhenLiquidityRoundsToWholeBalance`,
green):

- two lenders (5 and 95 ether minus a wei, so the share fraction does not divide evenly), a borrow at high
  utilisation and a year of interest lift the share price above one asset;
- the free liquidity is then set to exactly `previewRedeem(shares) - 1` and the test asserts the premise:
  `previewRedeem(shares) > liquidAssets` **and** `previewWithdraw(liquidAssets) == shares`;
- `fallbackExit(shares, ...)` returns `sharesBurned == shares`, `loanAssets == liquidAssets`,
  `collateralSeized == 0`, `debtCanceled == 0`; the balance is gone and the one-wei difference between
  `previewRedeem` and `loanAssets` is unrecoverable.

The setup advances one second at a time until the vault's two-hop floor rounding lands on the window; with round
deposit amounts the remainder cycles over a fixed residue and needs a long drift, which is why the deposit of
`95 ether - 1` is deliberate.

## Recommended fix

Convert liquidity to shares with `Floor` on the partial branch instead of `Ceil`
(`_convertToShares(liquidAssets, Math.Rounding.Floor)`). Inside the window the floor conversion is always
`shares - 1`, so the remainder is at least one share and the settle leg always runs when the cash leg cannot cover
the request; the leftover share goes through settlement or the exit book like any other remainder. Burning fewer
shares for the same cash is the usual ERC-4626 rounding in the user's favor, and the leftover share is what the
settle leg then services. `shares >= 1` is already guaranteed at `:288`, so `shares - 1` cannot
underflow.
