// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Les entreprises shippooor inc.
pragma solidity ^0.8.13;

import {IMidnight, Market} from "@midnight/interfaces/IMidnight.sol";
import {UtilsLib} from "@midnight/libraries/UtilsLib.sol";
import {WAD} from "@midnight/libraries/ConstantsLib.sol";

/// @notice Batch net-rate bounds, in the units of a Vault V2 MidnightAdapter's `minNetBuyRate` and `maxNetSellRate`:
/// a simple rate per second, WAD-scaled, on units net of the continuous fee.
/// @dev `minNetBuyRate` applies to a buy batch (0 disables), `maxNetSellRate` to a sell batch
/// (`type(uint256).max` disables).
struct NetRateBounds {
    uint256 minNetBuyRate;
    uint256 maxNetSellRate;
}

/// @notice A taker's position in one market before a batch.
struct PositionSnapshot {
    uint256 credit;
    uint256 pendingFee;
    uint256 debt;
}

/// @title NetRateLib
/// @notice Net-rate bounds on a batch of Midnight takes, computed from the batch's taker units with Midnight.take's fee
/// formulas.
/// @dev Units are the taker's own fills, never a position delta: maker callbacks can move the position mid-batch.
/// @dev Batch-level rounding is never looser than Midnight's per-take rounding.
library NetRateLib {
    /// @dev `user`'s up-to-date credit and pending fee, and debt, in market `id`.
    function snapshot(IMidnight midnight, Market memory market, bytes32 id, address user)
        internal
        view
        returns (PositionSnapshot memory s)
    {
        (uint128 credit, uint128 pendingFee,) = midnight.updatePositionView(market, id, user);
        s = PositionSnapshot({credit: credit, pendingFee: pendingFee, debt: midnight.debt(id, user)});
    }

    /// @dev Units bought net of `buyerPendingFeeIncrease`: only units beyond the debt become credit and carry the fee.
    function netUnitsBought(PositionSnapshot memory s, uint256 units, uint256 continuousFee, uint256 ttm)
        internal
        pure
        returns (uint256)
    {
        uint256 creditIncrease = UtilsLib.zeroFloorSub(units, s.debt);
        return units - UtilsLib.mulDivUp(creditIncrease, continuousFee * ttm, WAD);
    }

    /// @dev Units sold net of `sellerPendingFeeDecrease`: the credit sold releases its pro-rata pending fee, units
    /// beyond the credit become debt.
    function netUnitsSold(PositionSnapshot memory s, uint256 units) internal pure returns (uint256) {
        if (s.credit == 0) return units;
        uint256 creditDecrease = UtilsLib.min(units, s.credit);
        return units - UtilsLib.mulDivDown(s.pendingFee, creditDecrease, s.credit);
    }

    /// @dev MidnightAdapter's buy guardrail on a batch: `(netUnits - assets) * WAD >= minRate * ttm * assets`.
    function buyWithin(uint256 netUnits, uint256 assets, uint256 minRate, uint256 ttm) internal pure returns (bool) {
        if (minRate == 0) return true;
        return netUnits >= assets && (netUnits - assets) * WAD >= minRate * ttm * assets;
    }

    /// @dev MidnightAdapter's sale guardrail on a batch: `assets >= netUnits * WAD / (WAD + maxRate * ttm)`, rounded
    /// up.
    function sellWithin(uint256 netUnits, uint256 assets, uint256 maxRate, uint256 ttm) internal pure returns (bool) {
        if (maxRate == type(uint256).max) return true;
        return assets >= UtilsLib.mulDivUp(netUnits, WAD, WAD + maxRate * ttm);
    }
}
