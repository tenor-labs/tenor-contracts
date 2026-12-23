// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Les entreprises shippooor inc.
pragma solidity 0.8.34;

import {CoreAdapter} from "@bundler3/adapters/CoreAdapter.sol";
import {WAD} from "@midnight/libraries/ConstantsLib.sol";
import {TenorRouter, ExecuteParams, Action} from "../router/TenorRouter.sol";
import {ITenorRouter} from "../router/interfaces/ITenorRouter.sol";
import {ITenorRouterAdapter} from "./interfaces/ITenorRouterAdapter.sol";

/// @title MidnightRenewalAdapterBase
/// @notice Shared base of the adapters that roll the initiator's debt or credit from a source to a target Midnight
/// market in one call.
/// @dev Each roll runs two router batches, an exit on the source market and an entry on the target market, and sizes
/// the entry onchain from what the exit did.
/// @dev Slippage is bounded on the roll as a whole, as a forward rate between the two maturities: the new position
/// per unit of source position closed is `1 + forwardRate * (targetMaturity - sourceMaturity)`. That interval is
/// fixed, so the bound does not drift with the time of inclusion. The legs' own price bounds still apply.
/// @dev Forward rates are signed: an exit through discounted offers can close more source position than the new
/// position it opens, and both bounds can require that.
/// @dev The initiator must authorize this adapter on Morpho Midnight.
/// @dev Inherits the bare router rather than `TenorRouterAdapterBase`: this adapter only runs batches as legs of a
/// roll, so the router's own `execute` is disabled. A contract combining both bases must override `_initiator` and
/// `execute` itself.
/// @dev This adapter implements no Midnight callback, so a third party can never make it the payer of a take, repay
/// or flash loan. Its standing loan-token approval to Morpho Midnight relies on that.
abstract contract MidnightRenewalAdapterBase is TenorRouter, CoreAdapter {
    /* ERRORS */

    error WrongMarket();
    error WrongFillAxis();
    error ExitNotReduceOnly();
    error InvalidRepayUnits();
    error InvalidMaturities();
    error ForwardRateAboveMax(uint256 newDebt, uint256 maxNewDebt);
    error ForwardRateBelowMin(uint256 newCredit, uint256 minNewCredit);
    error InvalidForwardRate();
    error LoanBalanceDecreased();
    /// @dev A roll left loan tokens in the adapter: the target leg did not settle exactly the exit amount.
    error LoanBalanceIncreased();
    error ExecuteDisabled();

    /* ROUTER OVERRIDES */

    /// @dev The bundle initiator is the Midnight taker on every leg.
    function _initiator() internal view virtual override returns (address) {
        return initiator();
    }

    /// @inheritdoc ITenorRouter
    /// @dev Disabled: the bare router's `execute` is open to any caller.
    function execute(ExecuteParams calldata, Action[] calldata)
        external
        virtual
        override
        returns (uint256, uint256, uint256)
    {
        revert ExecuteDisabled();
    }

    /* INTERNAL */

    /// @dev Returns the growth factor over `delta`, `1 + rate * delta`, in WAD. `rate` is per unit of `delta`'s time
    /// unit; callers pass a rate per second and a `delta` in seconds.
    /// @dev Negative rates are valid down to `-1 / delta` excluded. At or below it the factor is not positive, which
    /// reverts with `InvalidForwardRate`: it would require a new position of zero or less, and on the lend side it
    /// would silently drop the floor. Reverts on overflow.
    function _forwardFactor(int256 rate, uint256 delta) internal pure returns (uint256) {
        // Cast safe: the target leg touched the target market, so delta < targetMaturity <= now + 100 years.
        // forge-lint: disable-next-line(unsafe-typecast)
        int256 factor = int256(WAD) + rate * int256(delta);
        require(factor > 0, InvalidForwardRate());
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint256(factor);
    }

    /// @dev Counts a market leg against the initiator's resting offer group, as `executeAndConsume` does, so the
    /// market and limit parts of a mixed roll share one size. Unlike `executeAndConsume`, group zero skips it.
    function _consume(bytes32 group, uint128 maxConsumed, uint256 filled) internal {
        if (group == bytes32(0)) return;
        address initiator = _initiator();
        uint256 newConsumed = _MORPHO_MIDNIGHT.consumed(initiator, group) + filled;
        require(newConsumed <= maxConsumed, ITenorRouterAdapter.ConsumedCapExceeded(newConsumed, maxConsumed));
        // Cast safe: newConsumed <= maxConsumed <= type(uint128).max.
        // forge-lint: disable-next-line(unsafe-typecast)
        _MORPHO_MIDNIGHT.setConsumed(group, uint128(newConsumed), initiator);
    }
}
