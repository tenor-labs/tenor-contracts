// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Les entreprises shippooor inc.
pragma solidity 0.8.34;

import {CoreAdapter, IERC20} from "@bundler3/adapters/CoreAdapter.sol";
import {Market} from "@midnight/interfaces/IMidnight.sol";
import {IdLib} from "@midnight/libraries/IdLib.sol";
import {WAD} from "@midnight/libraries/ConstantsLib.sol";
import {UtilsLib} from "@midnight/libraries/UtilsLib.sol";
import {TenorRouter, ExecuteParams, Action, FillAxis} from "../router/TenorRouter.sol";
import {RouterLib} from "../libraries/RouterLib.sol";
import {CallbackLib} from "../libraries/CallbackLib.sol";
import {MidnightRenewalAdapterBase} from "./MidnightRenewalAdapterBase.sol";

/// @title MidnightLendRenewalAdapter
/// @notice Standalone Bundler3 adapter for Midnight to Midnight lend renewals.
contract MidnightLendRenewalAdapter is MidnightRenewalAdapterBase {
    using UtilsLib for uint256;

    constructor(address bundler3, address morphoMidnight) CoreAdapter(bundler3) TenorRouter(morphoMidnight) {}

    /// @notice Rolls the initiator's source credit into the target market.
    /// @dev The exit first withdraws from the source pool at par, up to what the pool holds, then sells the rest into
    /// the source market's buy offers. The lend leg spends exactly the combined proceeds, so no outside liquidity is
    /// needed.
    /// @dev The withdrawal is capped onchain because the pool's withdrawable liquidity is shared: another lender
    /// withdrawing first shrinks it, and whatever is missed is left to the exit batch or to a later roll.
    /// @param sourceMarket The Midnight market to exit.
    /// @param withdrawUnits Most source credit to withdraw at par. Capped at the pool's withdrawable liquidity and
    /// at the initiator's credit. Zero skips the withdrawal.
    /// @param exitParams Batch params for the exit batch; `fillAxis` must be `UNITS` and `reduceOnly` true. `maxFill`
    /// and `minFill` bound the credit sold; `type(uint256).max` on either resolves to the credit left after the
    /// withdrawal.
    /// @param exitActions Buy offers on the source market, with `receiverIfTakerIsSeller` set to this adapter. May be
    /// empty: the roll is then funded by the withdrawal alone.
    /// @param lendParams Batch params for the lend leg; `fillAxis` must be `ASSETS`. `maxFill` and `minFill` are
    /// ignored: the leg lends exactly the exit proceeds.
    /// @param lendActions Sell offers on the target market, taken without a taker callback. The adapter must pay
    /// the whole leg from the exit proceeds and end holding no more than it started with (`LoanBalanceIncreased`).
    /// @param minForwardRate Floor on the forward rate of the roll, per second, in WAD. Zero requires at least one unit
    /// of new credit per unit of source credit closed; negative accepts less. `type(int256).min` disables.
    /// @param consumeGroup Group of the initiator's resting roll offer to count the lend leg against, for mixed
    /// execution. `bytes32(0)` skips it.
    /// @param maxConsumed Cap on that group's consumed amount after the lend leg.
    function midnightRenewLend(
        Market calldata sourceMarket,
        uint256 withdrawUnits,
        ExecuteParams calldata exitParams,
        Action[] calldata exitActions,
        ExecuteParams calldata lendParams,
        Action[] calldata lendActions,
        int256 minForwardRate,
        bytes32 consumeGroup,
        uint128 maxConsumed
    ) external onlyBundler3 {
        require(lendActions.length != 0, EmptyActions());
        Market calldata targetMarket = lendActions[0].offer.market;
        require(sourceMarket.loanToken == targetMarket.loanToken, CallbackLib.TokenMismatch());
        require(targetMarket.maturity > sourceMarket.maturity, InvalidMaturities());
        require(lendParams.fillAxis == FillAxis.ASSETS, WrongFillAxis());

        address lender = _initiator();
        IERC20 loanToken = IERC20(sourceMarket.loanToken);
        bytes32 sourceId = IdLib.toId(sourceMarket);
        uint256 balanceBefore = loanToken.balanceOf(address(this));

        // Par is the lender's best exit price, so the pool is drawn before any credit is sold.
        uint256 closed = _fillAtPar(sourceMarket, sourceId, lender, false, withdrawUnits, address(this));

        if (exitActions.length != 0) {
            require(IdLib.toId(exitActions[0].offer.market) == sourceId, WrongMarket());
            require(exitParams.fillAxis == FillAxis.UNITS, WrongFillAxis());
            require(exitParams.reduceOnly, ExitNotReduceOnly());
            uint256 maxFill = exitParams.maxFill;
            uint256 minFill = exitParams.minFill;
            if (maxFill == type(uint256).max || minFill == type(uint256).max) {
                uint256 credit = _updatedCredit(sourceMarket, sourceId, lender);
                if (maxFill == type(uint256).max) maxFill = credit;
                if (minFill == type(uint256).max) minFill = credit;
            }
            (uint256[3] memory sold,) = _execute(exitParams, exitActions, maxFill, minFill, false, address(0));
            closed += sold[RouterLib.FILL_UNITS];
        }

        require(closed != 0, CallbackLib.ZeroAmount());

        uint256 proceeds = loanToken.balanceOf(address(this)) - balanceBefore;

        (uint256[3] memory lent, uint256[3] memory lentRaw) =
            _execute(lendParams, lendActions, proceeds, proceeds, false, address(0));
        _consume(consumeGroup, maxConsumed, lentRaw[RouterLib.FILL_BUYER_ASSETS]);

        if (minForwardRate != type(int256).min) {
            uint256 newCredit = lent[RouterLib.FILL_UNITS];
            uint256 minNewCredit =
                closed.mulDivUp(_forwardFactor(minForwardRate, targetMarket.maturity - sourceMarket.maturity), WAD);
            require(newCredit >= minNewCredit, ForwardRateBelowMin(newCredit, minNewCredit));
        }

        require(loanToken.balanceOf(address(this)) <= balanceBefore, LoanBalanceIncreased());
    }

    /// @dev Withdraws up to `maxUnits` of `lender`'s credit to `receiver`, capped at the market's withdrawable assets.
    function _fillAtPar(Market calldata market, bytes32 id, address lender, bool, uint256 maxUnits, address receiver)
        internal
        override
        returns (uint256 units)
    {
        units = _capWithdrawUnits(market, id, lender, maxUnits);
        if (units == 0) return 0;
        _MORPHO_MIDNIGHT.withdraw(market, units, lender, receiver);
    }
}
