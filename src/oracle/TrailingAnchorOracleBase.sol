// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.36;

import {IOracle} from "@lido-lend/src/interfaces/IOracle.sol";
import {MathLib} from "@lido-lend/src/libraries/MathLib.sol";

import {
    AccessControlEnumerableUpgradeable
} from "@openzeppelin/contracts-upgradeable/access/extensions/AccessControlEnumerableUpgradeable.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {WAD} from "../libs/Constants.sol";

/// @title TrailingAnchorOracleBase
/// @author Lido
/// @notice Oracle for a market. It returns the price of the collateral token in the loan token. The price comes from
///         an external source. The oracle returns it only while it is near a stored anchor price. If the source
///         moves far from the anchor, `price()` reverts. The anchor then moves to the new price only after a delay,
///         which gives time to pause the market.
/// @dev Each adapter reads one source in `_currentPrice()`. Each adapter has its own storage namespace, so an
///      upgrade to a different adapter does not read the old anchor.
///
///      The oracle assumes that one loan token is worth one unit of the source currency, for example 1 USDC = 1 USD.
///
///      Anyone can call `updateAnchor()`:
///      - Price inside the bounds: the anchor moves toward the price, limited by the rise and fall rates. This is a
///        drift.
///      - Price outside the bounds: the first update records it as the pending anchor. After `reanchorDelay`,
///        an update within `reanchorWindow` can move the anchor toward the price if it is outside the same bound.
///        This is a re-anchor.
///
///      A drift cannot move the anchor below the floor. A re-anchor cannot move it below the floor or above the
///      ceiling. Only `acceptPrice()` moves it further.
abstract contract TrailingAnchorOracleBase is AccessControlEnumerableUpgradeable, IOracle {
    // ---
    // TYPES
    // ---

    /// @notice The values that `initialize()` and `setParameters()` store. Each field has the units of the getter with
    ///         the same name.
    /// @param maxPriceAboveAnchor         Upper bound, as a fraction of the anchor price.
    /// @param maxPriceBelowAnchor         Lower bound, as a fraction of the anchor price.
    /// @param maxAnchorContinuousRiseRate Largest yearly rate at which a drift raises the anchor.
    /// @param maxAnchorContinuousFallRate Largest yearly rate at which a drift lowers the anchor.
    /// @param maxAnchorBelowBase          Floor, as a fraction of `basePrice`.
    /// @param maxAnchorAboveBase          Ceiling, as a fraction of `basePrice`.
    /// @param reanchorDelay               Seconds that a pending anchor waits before a re-anchor.
    /// @param reanchorWindow              Seconds after the delay in which a re-anchor can occur.
    struct Parameters {
        uint64 maxPriceAboveAnchor;
        uint64 maxPriceBelowAnchor;
        uint64 maxAnchorContinuousRiseRate;
        uint64 maxAnchorContinuousFallRate;
        uint64 maxAnchorBelowBase;
        uint64 maxAnchorAboveBase;
        uint40 reanchorDelay;
        uint40 reanchorWindow;
    }

    /// @notice The result of one `updateAnchor()` call:
    ///         - `WithinBounds`: the price is inside the bounds. The anchor drifted toward it as far as the rates and
    ///           the floor permit, and the pending anchor was dropped.
    ///         - `PendingAnchorRecorded`: the price is outside the bounds, and it became the pending anchor.
    ///         - `PendingAnchorHeld`: the active pending anchor is still in its delay. Nothing changed.
    ///         - `PendingAnchorApplied`: the anchor moved onto the pending anchor or the price, whichever is nearer,
    ///           but not past the floor or the ceiling. A price still outside the new bounds became the next pending
    ///           anchor.
    ///         - `AnchorOnFloor`: the delay is over, but the anchor is on or below the floor. Nothing changed.
    ///         - `AnchorOnCeiling`: the delay is over, but the anchor is on or above the ceiling. Nothing changed.
    enum UpdateOutcome {
        WithinBounds,
        PendingAnchorRecorded,
        PendingAnchorHeld,
        PendingAnchorApplied,
        AnchorOnFloor,
        AnchorOnCeiling
    }

    // ---
    // ROLES
    // ---

    /// @notice Can set the parameters and suspend pricing.
    bytes32 public constant MANAGER_ROLE = keccak256("MANAGER_ROLE");
    /// @notice Can accept the current price as the anchor, at any distance from the old anchor.
    bytes32 public constant PRICE_ACCEPTOR_ROLE = keccak256("PRICE_ACCEPTOR_ROLE");

    // ---
    // CONSTANTS AND IMMUTABLES
    // ---

    /// @dev Decimals of the price that an adapter returns and of the stored prices.
    uint256 internal constant PRICE_DECIMALS = 18;
    /// @dev Decimals of the price that the core reads: the price of one collateral unit in loan units, scaled by 1e36.
    uint256 internal constant ORACLE_PRICE_DECIMALS = 36;

    /// @notice Factor that converts a source price to the price that the core reads.
    /// @dev 10^(ORACLE_PRICE_DECIMALS + loanDecimals − collateralDecimals − PRICE_DECIMALS).
    uint256 public immutable PRICE_SCALE;

    /// @notice Shortest permitted `reanchorDelay`.
    uint256 public constant MIN_REANCHOR_DELAY = 1 hours;
    /// @notice Shortest permitted `reanchorWindow`.
    /// @dev Block times have a fixed step. A window shorter than that step can contain no block, and then a pending
    ///      anchor never applies.
    uint256 public constant MIN_REANCHOR_WINDOW = 1 hours;
    /// @notice Longest time that one call can suspend pricing, counted from that call.
    uint256 public constant MAX_PRICING_SUSPENSION = 7 days;
    /// @dev The period of the rise rate and the fall rate.
    uint256 private constant YEAR = 365 days;

    // ---
    // ERRORS
    // ---

    /// @notice An address argument is zero.
    error ZeroAddress();
    /// @notice The token decimals give a negative exponent for `PRICE_SCALE`.
    error UnsupportedDecimals(uint256 loanDecimals, uint256 collateralDecimals);
    /// @notice `maxPriceAboveAnchor` is zero.
    error MaxPriceAboveAnchorIsZero();
    /// @notice `maxPriceBelowAnchor` is zero.
    error MaxPriceBelowAnchorIsZero();
    /// @notice `maxPriceAboveAnchor` is 1e18 or more.
    error MaxPriceAboveAnchorNotBelowWad(uint256 maxPriceAboveAnchor);
    /// @notice `maxPriceBelowAnchor` is 1e18 or more.
    error MaxPriceBelowAnchorNotBelowWad(uint256 maxPriceBelowAnchor);
    /// @notice `maxAnchorBelowBase` is 1e18 or more.
    error MaxAnchorBelowBaseNotBelowWad(uint256 maxAnchorBelowBase);
    /// @notice `maxAnchorAboveBase` is 1e18 or more.
    error MaxAnchorAboveBaseNotBelowWad(uint256 maxAnchorAboveBase);
    /// @notice `maxAnchorContinuousRiseRate` is more than 1e18.
    error MaxAnchorContinuousRiseRateExceedsWad(uint256 maxAnchorContinuousRiseRate);
    /// @notice `maxAnchorContinuousFallRate` is more than 1e18.
    error MaxAnchorContinuousFallRateExceedsWad(uint256 maxAnchorContinuousFallRate);
    /// @notice `reanchorDelay` is shorter than `MIN_REANCHOR_DELAY`.
    error ReanchorDelayBelowMinReanchorDelay(uint256 reanchorDelay, uint256 minReanchorDelay);
    /// @notice `reanchorWindow` is shorter than `MIN_REANCHOR_WINDOW`.
    error ReanchorWindowBelowMinReanchorWindow(uint256 reanchorWindow, uint256 minReanchorWindow);
    /// @notice A source that rises at the rise rate for one delay goes above the upper bound.
    error RiseOverDelayExceedsMaxPriceAboveAnchor(uint256 riseOverDelay, uint256 maxPriceAboveAnchor);
    /// @notice A source that falls at the fall rate for one delay goes below the lower bound.
    error FallOverDelayExceedsMaxPriceBelowAnchor(uint256 fallOverDelay, uint256 maxPriceBelowAnchor);
    /// @notice `resumesAt` is more than `MAX_PRICING_SUSPENSION` after the current time.
    error InvalidPricingResumesAt(uint256 resumesAt);
    /// @notice The source returned a zero price.
    error ZeroPrice();
    /// @notice The current price is outside the bounds around the anchor price.
    error PriceOutOfBounds(uint256 currentPrice, uint256 lowerBound, uint256 upperBound);
    /// @notice Pricing is suspended until `resumesAt`.
    error PricingSuspended(uint256 resumesAt);
    /// @notice The current price is outside the range that the caller gave.
    error UnexpectedPrice(uint256 currentPrice, uint256 minPrice, uint256 maxPrice);

    // ---
    // EVENTS
    // ---

    /// @notice The anchor was set.
    /// @param anchorPrice The new anchor price, with `PRICE_DECIMALS` decimals.
    /// @param anchorAt    Time when the anchor was set.
    /// @param accepted    True for the seed in `initialize()` and for `acceptPrice()`, false for an update.
    event AnchorSet(uint256 anchorPrice, uint256 anchorAt, bool accepted);
    /// @notice An update recorded a pending anchor.
    /// @param pendingAnchorPrice Price of the pending anchor, with `PRICE_DECIMALS` decimals.
    /// @param pendingAnchorAt    Time when the update recorded the pending anchor.
    event PendingAnchorSet(uint256 pendingAnchorPrice, uint256 pendingAnchorAt);
    /// @notice The pending anchor was dropped.
    event PendingAnchorCleared();
    /// @notice An `updateAnchor()` call completed, with its result and the current price that it read. The call emits
    ///         this event after the events of its state changes.
    /// @param outcome      The result of the call.
    /// @param currentPrice The current price that the call read, with `PRICE_DECIMALS` decimals.
    event AnchorUpdated(UpdateOutcome indexed outcome, uint256 currentPrice);
    /// @notice The parameters were set.
    /// @param parameters The new parameters.
    event ParametersSet(Parameters parameters);
    /// @notice The time at which pricing resumes was set.
    /// @param resumesAt Time at which pricing resumes.
    event PricingResumesAtSet(uint256 resumesAt);

    // ---
    // STORAGE
    // ---

    // Slot layout, counted from the base slot of the adapter's namespace. The fields are grouped by use, so that an
    // update reads and writes as few slots as possible. A drift with no pending anchor writes at most slot 0.
    // 0: anchorPrice 104 + basePrice 104 + anchorAt 40 = 248 bits
    // 1: maxPriceAboveAnchor 64 + maxPriceBelowAnchor 64 + pricingResumesAt 40 + pendingAnchorAt 40 = 208 bits
    // 2: maxAnchorContinuousRiseRate 64 + maxAnchorContinuousFallRate 64 + maxAnchorBelowBase 64
    //    + maxAnchorAboveBase 64 = 256 bits
    // 3: pendingAnchorPrice 104 + reanchorDelay 40 + reanchorWindow 40 = 184 bits
    //
    // A stored price has 104 bits: about 2.03e13 whole units at `PRICE_DECIMALS` decimals.

    /// @notice Price that the bounds are measured from, with `PRICE_DECIMALS` decimals.
    uint104 public anchorPrice;
    /// @notice Price that the floor and the ceiling are measured from, with `PRICE_DECIMALS` decimals. It starts at the
    ///         seed price, and `acceptPrice()` restarts it at the accepted price. A drift up that ends above it raises
    ///         it. A re-anchor does not change it, so a re-anchor up can leave the anchor above it, up to the ceiling.
    uint104 public basePrice;
    /// @notice Time when the anchor price was last set.
    uint40 public anchorAt;

    /// @notice Upper bound: how far above the anchor price the current price can be, as a fraction of the anchor
    ///         price, WAD. Above it, `price()` reverts. 0.0005e18 is 0.05%.
    uint64 public maxPriceAboveAnchor;
    /// @notice Lower bound: how far below the anchor price the current price can be, as a fraction of the anchor
    ///         price, WAD. Below it, `price()` reverts. 0.001e18 is 0.1%.
    uint64 public maxPriceBelowAnchor;
    /// @notice Time before which `price()` reverts with `PricingSuspended`.
    uint40 public pricingResumesAt;
    /// @notice Time when the pending anchor was recorded. Zero means no pending anchor.
    uint40 public pendingAnchorAt;

    /// @notice Largest rate at which a drift can raise the anchor, continuously compounded per year, WAD. 0.06e18
    ///         permits a rise of e^0.06 − 1, about 6.18%, in a year. The update schedule does not change that limit,
    ///         but the anchor reached depends on it.
    uint64 public maxAnchorContinuousRiseRate;
    /// @notice Largest rate at which a drift can lower the anchor, continuously compounded per year, WAD. 0.01e18
    ///         permits a fall of 1 − e^−0.01, about 0.995%, in a year. The update schedule does not change that
    ///         limit, but the anchor reached depends on it.
    uint64 public maxAnchorContinuousFallRate;
    /// @notice Floor: how far below `basePrice` an update can move the anchor, as a fraction of that price, WAD.
    ///         0.01e18 is 1%.
    uint64 public maxAnchorBelowBase;
    /// @notice Ceiling: how far above `basePrice` a re-anchor can move the anchor, as a fraction of that price,
    ///         WAD. 0.002e18 is 0.2%.
    uint64 public maxAnchorAboveBase;

    /// @notice Price of the pending anchor, with `PRICE_DECIMALS` decimals. Zero means no pending anchor.
    uint104 public pendingAnchorPrice;
    /// @notice Seconds that a pending anchor must wait before an update can re-anchor.
    uint40 public reanchorDelay;
    /// @notice Seconds after the delay in which an update can re-anchor. After the window, the pending anchor expires:
    ///         the next update drops it or records a new one.
    uint40 public reanchorWindow;

    // ---
    // CONSTRUCTOR
    // ---

    /// @param loanToken Loan token of the market. Its decimals set `PRICE_SCALE`.
    /// @param collateralToken Collateral token of the market. Its decimals set `PRICE_SCALE`.
    /// @custom:oz-upgrades-unsafe-allow constructor state-variable-immutable
    constructor(address loanToken, address collateralToken) {
        if (loanToken == address(0) || collateralToken == address(0)) revert ZeroAddress();
        uint256 loanDecimals = IERC20Metadata(loanToken).decimals();
        uint256 collateralDecimals = IERC20Metadata(collateralToken).decimals();
        if (ORACLE_PRICE_DECIMALS + loanDecimals < collateralDecimals + PRICE_DECIMALS) {
            revert UnsupportedDecimals(loanDecimals, collateralDecimals);
        }
        PRICE_SCALE = 10 ** (ORACLE_PRICE_DECIMALS + loanDecimals - collateralDecimals - PRICE_DECIMALS);
        _disableInitializers();
    }

    // ---
    // INITIALIZATION
    // ---

    /// @notice Grants the admin role, stores the parameters and sets the first anchor to the current price. The call
    ///         reverts if the current price is outside `minPrice` and `maxPrice`.
    /// @param admin First holder of `DEFAULT_ADMIN_ROLE`.
    /// @param parameters The parameters, with the same checks as in `setParameters()`.
    /// @param minPrice Lowest current price to accept, inclusive, with `PRICE_DECIMALS` decimals.
    /// @param maxPrice Highest current price to accept, inclusive, with `PRICE_DECIMALS` decimals.
    function initialize(address admin, Parameters calldata parameters, uint256 minPrice, uint256 maxPrice)
        external
        initializer
    {
        if (admin == address(0)) revert ZeroAddress();
        __AccessControlEnumerable_init();
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _setParameters(parameters);
        _acceptPrice(minPrice, maxPrice);
    }

    // ---
    // EXTERNAL
    // ---

    /// @inheritdoc IOracle
    /// @dev Reverts while pricing is suspended, on a zero price, and while the current price is outside the bounds.
    function price() external view override returns (uint256) {
        if (block.timestamp < pricingResumesAt) revert PricingSuspended(pricingResumesAt);
        uint256 currentPrice = _currentPrice();
        if (currentPrice == 0) revert ZeroPrice();
        (uint256 lowerBound, uint256 upperBound) = _bounds();
        if (currentPrice < lowerBound || currentPrice > upperBound) {
            revert PriceOutOfBounds(currentPrice, lowerBound, upperBound);
        }
        return currentPrice * PRICE_SCALE;
    }

    /// @notice Updates the anchor from the current price. Anyone can call it in any block, also while `price()`
    ///         reverts.
    /// @dev The call uses `block.timestamp`. A few seconds of validator skew change the drift limit, the delay and
    ///      the window by those seconds.
    /// @return outcome The result of the call.
    function updateAnchor() external returns (UpdateOutcome outcome) {
        uint256 currentPrice = _currentPrice();
        if (currentPrice == 0) revert ZeroPrice();

        if (_isWithinBounds(currentPrice)) {
            _moveAnchorTowards(currentPrice);
            _clearPendingAnchor();
            outcome = UpdateOutcome.WithinBounds;
        } else if (_isPendingAnchorActive(currentPrice)) {
            outcome = block.timestamp < uint256(pendingAnchorAt) + reanchorDelay
                ? UpdateOutcome.PendingAnchorHeld
                : _applyPendingAnchor(currentPrice);
        } else {
            _recordPendingAnchor(currentPrice);
            outcome = UpdateOutcome.PendingAnchorRecorded;
        }
        emit AnchorUpdated(outcome, currentPrice);
    }

    /// @notice Sets the anchor and `basePrice` to the current price, at any distance from the old anchor, and
    ///         drops the pending anchor. It ends a revert on the bounds without the delay. It is the only way to
    ///         move the anchor past the floor or the ceiling.
    /// @dev The call reverts if the current price is outside `minPrice` and `maxPrice`.
    /// @param minPrice Lowest current price to accept, inclusive, with `PRICE_DECIMALS` decimals.
    /// @param maxPrice Highest current price to accept, inclusive, with `PRICE_DECIMALS` decimals.
    function acceptPrice(uint256 minPrice, uint256 maxPrice) external onlyRole(PRICE_ACCEPTOR_ROLE) {
        _acceptPrice(minPrice, maxPrice);
    }

    /// @notice Makes `price()` revert until `resumesAt`. Liquidations stop during that time, and borrowers can still
    ///         repay. A time that is not in the future ends the suspension. `updateAnchor()` and `acceptPrice()`
    ///         still work during a suspension.
    /// @param resumesAt Time at which pricing resumes, at most `MAX_PRICING_SUSPENSION` after the current time.
    function setPricingResumesAt(uint40 resumesAt) external onlyRole(MANAGER_ROLE) {
        if (resumesAt > block.timestamp + MAX_PRICING_SUSPENSION) revert InvalidPricingResumesAt(resumesAt);
        pricingResumesAt = resumesAt;
        emit PricingResumesAtSet(resumesAt);
    }

    /// @notice Sets all parameters and drops the pending anchor. The anchor and `basePrice` do not change. The call
    ///         reverts if a value is outside its range. Each check has its own error.
    /// @dev The oracle does not know the markets that read it, so it does not check the parameters against their
    ///      LLTV. The recommended target for each market is that a position borrowed at LLTV against the highest
    ///      price the oracle can return covers its debt, held constant, and the liquidation incentive at the
    ///      lowest one.
    function setParameters(Parameters calldata parameters) external onlyRole(MANAGER_ROLE) {
        _setParameters(parameters);
    }

    // ---
    // INTERNAL
    // ---

    /// @dev Reads the current price from the source, with `PRICE_DECIMALS` decimals, in the currency of the loan
    ///      token. Reverts when the source reverts.
    function _currentPrice() internal view virtual returns (uint256 currentPrice);

    // ---
    // PRIVATE
    // ---

    /// @dev Moves the anchor toward `currentPrice`, limited by the rise or fall rate for the time since the anchor
    ///      was last set. A move down stops at the floor. The caller passes a price inside the bounds, so one move
    ///      does not go past a bound after a long rest.
    function _moveAnchorTowards(uint256 currentPrice) private {
        uint256 anchor = anchorPrice;
        uint256 elapsed = block.timestamp - anchorAt;
        uint256 newAnchorPrice = anchor;
        if (currentPrice > anchor) {
            uint256 rise = Math.mulDiv(anchor, _compoundedRise(maxAnchorContinuousRiseRate, elapsed), WAD);
            newAnchorPrice = Math.min(currentPrice, anchor + rise);
            // `basePrice` rises by the part of the move above both the old anchor and `basePrice`. Thus the gap that
            // a re-anchor up left above `basePrice` stays the same.
            uint256 base = basePrice;
            uint256 top = Math.max(anchor, base);
            if (newAnchorPrice > top) basePrice = SafeCast.toUint104(base + newAnchorPrice - top);
        } else if (currentPrice < anchor) {
            uint256 fall = Math.mulDiv(anchor, _compoundedFall(maxAnchorContinuousFallRate, elapsed), WAD);
            newAnchorPrice = Math.max(currentPrice, Math.max(anchor - fall, _lowestAnchor()));
        }
        if (newAnchorPrice != anchor) _setAnchor(newAnchorPrice, false);
    }

    /// @dev e^(rate × elapsed / YEAR) − 1 from its first three Taylor terms, WAD, rounded down. The three terms are
    ///      at most the exact value. Thus the total rise in a time T is at most e^(rate × T) − 1 for any schedule
    ///      of updates.
    function _compoundedRise(uint256 rate, uint256 elapsed) private pure returns (uint256 rise) {
        return MathLib.wTaylorCompounded(Math.mulDiv(rate, elapsed, YEAR), 1);
    }

    /// @dev 1 − e^(−rate × elapsed / YEAR), computed as c / (1 + c) with c from `_compoundedRise`, WAD, rounded
    ///      down. The result is below 1e18. The total fall in a time T is at most 1 − e^(−rate × T) for any
    ///      schedule of updates.
    function _compoundedFall(uint256 rate, uint256 elapsed) private pure returns (uint256 fall) {
        uint256 compounded = _compoundedRise(rate, elapsed);
        return Math.mulDiv(compounded, WAD, WAD + compounded);
    }

    /// @dev The lowest anchor that an update can set: the floor, or the anchor when it is already below the floor.
    ///      Floor = `basePrice` × (1 − maxAnchorBelowBase), with the subtracted part rounded down.
    function _lowestAnchor() private view returns (uint256 lowestAnchor) {
        uint256 base = basePrice;
        uint256 floor = base - Math.mulDiv(base, maxAnchorBelowBase, WAD);
        return Math.min(floor, anchorPrice);
    }

    /// @dev The highest anchor that a re-anchor can set: the ceiling, or the anchor when it is already above the
    ///      ceiling. Ceiling = `basePrice` × (1 + maxAnchorAboveBase), with the added part rounded down.
    function _highestAnchor() private view returns (uint256 highestAnchor) {
        uint256 base = basePrice;
        uint256 ceiling = base + Math.mulDiv(base, maxAnchorAboveBase, WAD);
        return Math.max(ceiling, anchorPrice);
    }

    /// @dev Records `currentPrice`, which is outside the bounds, as the pending anchor at the current time.
    function _recordPendingAnchor(uint256 currentPrice) private {
        uint40 time = uint40(block.timestamp);
        pendingAnchorPrice = SafeCast.toUint104(currentPrice);
        pendingAnchorAt = time;
        emit PendingAnchorSet(currentPrice, time);
    }

    /// @dev Re-anchor, for an active pending anchor after its delay. Moves the anchor onto the pending anchor or
    ///      `currentPrice`, whichever is nearer, so the move is not larger than the recorded one. The move stops at
    ///      the floor or the ceiling. An anchor that is already on or past that line does not move. After a move,
    ///      `currentPrice` becomes the next pending anchor if it is still outside the bounds. If not, the pending
    ///      anchor is dropped.
    function _applyPendingAnchor(uint256 currentPrice) private returns (UpdateOutcome outcome) {
        uint256 anchor = anchorPrice;
        uint256 pending = pendingAnchorPrice;
        uint256 newAnchorPrice;
        if (pending > anchor) {
            newAnchorPrice = Math.min(Math.min(pending, currentPrice), _highestAnchor());
            if (newAnchorPrice == anchor) return UpdateOutcome.AnchorOnCeiling;
        } else {
            newAnchorPrice = Math.max(Math.max(pending, currentPrice), _lowestAnchor());
            if (newAnchorPrice == anchor) return UpdateOutcome.AnchorOnFloor;
        }
        _setAnchor(newAnchorPrice, false);
        if (_isWithinBounds(currentPrice)) _clearPendingAnchor();
        else _recordPendingAnchor(currentPrice);
        return UpdateOutcome.PendingAnchorApplied;
    }

    /// @dev True if a pending anchor exists, has not expired, and is on the same side of the anchor as
    ///      `currentPrice`. The caller passes a price outside the bounds.
    function _isPendingAnchorActive(uint256 currentPrice) private view returns (bool active) {
        uint256 recordedAt = pendingAnchorAt;
        if (recordedAt == 0 || block.timestamp > recordedAt + reanchorDelay + reanchorWindow) return false;
        uint256 anchor = anchorPrice;
        return (pendingAnchorPrice > anchor) == (currentPrice > anchor);
    }

    /// @dev True if `currentPrice` is inside the bounds. The two bounds are inclusive.
    function _isWithinBounds(uint256 currentPrice) private view returns (bool withinBounds) {
        (uint256 lowerBound, uint256 upperBound) = _bounds();
        return currentPrice >= lowerBound && currentPrice <= upperBound;
    }

    /// @dev The lowest and highest current price that the bounds permit, both rounded down.
    function _bounds() private view returns (uint256 lowerBound, uint256 upperBound) {
        uint256 anchor = anchorPrice;
        lowerBound = Math.mulDiv(anchor, WAD - maxPriceBelowAnchor, WAD);
        upperBound = Math.mulDiv(anchor, WAD + maxPriceAboveAnchor, WAD);
    }

    /// @dev Sets the anchor to `newAnchorPrice` at the current time. If `accepted` is true, also sets
    ///      `basePrice` to that price. Reverts if the price does not fit in 104 bits.
    function _setAnchor(uint256 newAnchorPrice, bool accepted) private {
        uint104 stored = SafeCast.toUint104(newAnchorPrice);
        uint40 time = uint40(block.timestamp);
        anchorPrice = stored;
        anchorAt = time;
        if (accepted) basePrice = stored;
        emit AnchorSet(newAnchorPrice, time, accepted);
    }

    /// @dev Sets the anchor and `basePrice` to the current price and drops the pending anchor. Reverts if the
    ///      price is zero or outside `minPrice` and `maxPrice`.
    function _acceptPrice(uint256 minPrice, uint256 maxPrice) private {
        uint256 currentPrice = _currentPrice();
        if (currentPrice == 0) revert ZeroPrice();
        if (currentPrice < minPrice || currentPrice > maxPrice) {
            revert UnexpectedPrice(currentPrice, minPrice, maxPrice);
        }
        _setAnchor(currentPrice, true);
        _clearPendingAnchor();
    }

    /// @dev Drops the pending anchor, if one exists.
    function _clearPendingAnchor() private {
        if (pendingAnchorAt == 0) return;
        delete pendingAnchorPrice;
        delete pendingAnchorAt;
        emit PendingAnchorCleared();
    }

    /// @dev Checks the parameters as `setParameters()` describes, stores them and drops the pending anchor.
    function _setParameters(Parameters calldata p) private {
        if (p.maxPriceAboveAnchor == 0) revert MaxPriceAboveAnchorIsZero();
        if (p.maxPriceBelowAnchor == 0) revert MaxPriceBelowAnchorIsZero();
        if (p.maxPriceAboveAnchor >= WAD) revert MaxPriceAboveAnchorNotBelowWad(p.maxPriceAboveAnchor);
        if (p.maxPriceBelowAnchor >= WAD) revert MaxPriceBelowAnchorNotBelowWad(p.maxPriceBelowAnchor);
        if (p.maxAnchorBelowBase >= WAD) revert MaxAnchorBelowBaseNotBelowWad(p.maxAnchorBelowBase);
        if (p.maxAnchorAboveBase >= WAD) revert MaxAnchorAboveBaseNotBelowWad(p.maxAnchorAboveBase);
        if (p.maxAnchorContinuousRiseRate > WAD) {
            revert MaxAnchorContinuousRiseRateExceedsWad(p.maxAnchorContinuousRiseRate);
        }
        if (p.maxAnchorContinuousFallRate > WAD) {
            revert MaxAnchorContinuousFallRateExceedsWad(p.maxAnchorContinuousFallRate);
        }
        if (p.reanchorDelay < MIN_REANCHOR_DELAY) {
            revert ReanchorDelayBelowMinReanchorDelay(p.reanchorDelay, MIN_REANCHOR_DELAY);
        }
        if (p.reanchorWindow < MIN_REANCHOR_WINDOW) {
            revert ReanchorWindowBelowMinReanchorWindow(p.reanchorWindow, MIN_REANCHOR_WINDOW);
        }
        // A source that moves at a rate must stay inside its bound for one delay. If not, each re-anchor stops short
        // of the price and records a new pending anchor.
        uint256 riseOverDelay = _compoundedRise(p.maxAnchorContinuousRiseRate, p.reanchorDelay);
        if (riseOverDelay > p.maxPriceAboveAnchor) {
            revert RiseOverDelayExceedsMaxPriceAboveAnchor(riseOverDelay, p.maxPriceAboveAnchor);
        }
        uint256 fallOverDelay = _compoundedFall(p.maxAnchorContinuousFallRate, p.reanchorDelay);
        if (fallOverDelay > p.maxPriceBelowAnchor) {
            revert FallOverDelayExceedsMaxPriceBelowAnchor(fallOverDelay, p.maxPriceBelowAnchor);
        }

        maxPriceAboveAnchor = p.maxPriceAboveAnchor;
        maxPriceBelowAnchor = p.maxPriceBelowAnchor;
        maxAnchorContinuousRiseRate = p.maxAnchorContinuousRiseRate;
        maxAnchorContinuousFallRate = p.maxAnchorContinuousFallRate;
        maxAnchorBelowBase = p.maxAnchorBelowBase;
        maxAnchorAboveBase = p.maxAnchorAboveBase;
        reanchorDelay = p.reanchorDelay;
        reanchorWindow = p.reanchorWindow;
        emit ParametersSet(p);
        _clearPendingAnchor();
    }
}
