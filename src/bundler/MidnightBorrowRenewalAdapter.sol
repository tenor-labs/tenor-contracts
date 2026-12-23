// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Les entreprises shippooor inc.
pragma solidity 0.8.34;

import {CoreAdapter, IERC20, SafeERC20} from "@bundler3/adapters/CoreAdapter.sol";
import {IMidnight, Market} from "@midnight/interfaces/IMidnight.sol";
import {IdLib} from "@midnight/libraries/IdLib.sol";
import {WAD} from "@midnight/libraries/ConstantsLib.sol";
import {UtilsLib} from "@midnight/libraries/UtilsLib.sol";
import {TenorRouter, ExecuteParams, Action, FillAxis} from "../router/TenorRouter.sol";
import {RouterLib} from "../libraries/RouterLib.sol";
import {CallbackLib} from "../libraries/CallbackLib.sol";
import {CollateralTransferLib} from "../libraries/CollateralTransferLib.sol";
import {MidnightRenewalAdapterBase} from "./MidnightRenewalAdapterBase.sol";

/// @title MidnightBorrowRenewalAdapter
/// @notice Standalone Bundler3 adapter for Midnight to Midnight borrow renewals.
contract MidnightBorrowRenewalAdapter is MidnightRenewalAdapterBase {
    using CollateralTransferLib for IMidnight;
    using UtilsLib for uint256;

    constructor(address bundler3, address morphoMidnight) CoreAdapter(bundler3) TenorRouter(morphoMidnight) {}

    /// @notice Rolls `repayUnits` of the initiator's source debt into the target market.
    /// @dev The adapter must hold enough loan tokens to pay for the exit, e.g. from a flash loan wrapping this call.
    /// It ends the call holding exactly what it started with.
    /// @dev Collateral moves pro-rata to the debt closed. The source and target markets must list the same collateral
    /// token set; see CollateralTransferLib.
    /// @param sourceMarket The Midnight market to exit.
    /// @param repayUnits Source debt to roll. `type(uint256).max` rolls all of it.
    /// @param exitParams Batch params for the exit leg; `fillAxis` must be `UNITS`. `maxFill` is ignored: the leg
    /// takes up to `repayUnits` and the rest is repaid at par. `minFill` is the least debt the offers must close,
    /// capped at `repayUnits`; zero lets the whole debt be repaid at par.
    /// @param exitActions Sell offers on the source market. May be empty: the debt is then repaid at par.
    /// @param borrowParams Batch params for the borrow leg; `fillAxis` must be `ASSETS`. `maxFill` and `minFill` are
    /// ignored: the leg fills exactly what the exit cost.
    /// @param borrowActions Buy offers on the target market, with `receiverIfTakerIsSeller` set to this adapter.
    /// @param maxForwardRate Ceiling on the forward rate of the roll, per second, in WAD. Negative requires less new
    /// debt than the debt closed. `type(int256).max` disables.
    /// @param consumeGroup Group of the initiator's resting roll offer to count the borrow leg against, for mixed
    /// execution. `bytes32(0)` skips it.
    /// @param maxConsumed Cap on that group's consumed amount after the borrow leg.
    function midnightRenew(
        Market calldata sourceMarket,
        uint256 repayUnits,
        ExecuteParams calldata exitParams,
        Action[] calldata exitActions,
        ExecuteParams calldata borrowParams,
        Action[] calldata borrowActions,
        int256 maxForwardRate,
        bytes32 consumeGroup,
        uint128 maxConsumed
    ) external onlyBundler3 {
        require(borrowActions.length != 0, EmptyActions());
        Market calldata targetMarket = borrowActions[0].offer.market;
        require(sourceMarket.loanToken == targetMarket.loanToken, CallbackLib.TokenMismatch());
        require(targetMarket.maturity > sourceMarket.maturity, InvalidMaturities());
        require(borrowParams.fillAxis == FillAxis.ASSETS, WrongFillAxis());

        address borrower = _initiator();
        IERC20 loanToken = IERC20(sourceMarket.loanToken);
        bytes32 sourceId = IdLib.toId(sourceMarket);

        uint256 debtBefore = _MORPHO_MIDNIGHT.debt(sourceId, borrower);
        if (repayUnits == type(uint256).max) repayUnits = debtBefore;
        require(repayUnits != 0 && repayUnits <= debtBefore, InvalidRepayUnits());

        uint256 balanceBefore = loanToken.balanceOf(address(this));

        if (exitActions.length != 0) {
            require(IdLib.toId(exitActions[0].offer.market) == sourceId, WrongMarket());
            require(exitParams.fillAxis == FillAxis.UNITS, WrongFillAxis());
            _execute(
                exitParams, exitActions, repayUnits, UtilsLib.min(exitParams.minFill, repayUnits), false, address(0)
            );
        }

        // Reverts by underflow if the exit batch was not on the source market's repay side.
        uint256 closed = debtBefore - _MORPHO_MIDNIGHT.debt(sourceId, borrower);
        if (closed < repayUnits) _fillAtPar(sourceMarket, sourceId, borrower, true, repayUnits - closed, address(0));

        uint256 spent = balanceBefore - loanToken.balanceOf(address(this));

        _MORPHO_MIDNIGHT.transferCollaterals(sourceMarket, targetMarket, borrower, sourceId, debtBefore, repayUnits);

        (uint256[3] memory borrowed, uint256[3] memory borrowedRaw) =
            _execute(borrowParams, borrowActions, spent, spent, false, address(0));
        _consume(consumeGroup, maxConsumed, borrowedRaw[RouterLib.FILL_SELLER_ASSETS]);

        if (maxForwardRate != type(int256).max) {
            uint256 newDebt = borrowed[RouterLib.FILL_UNITS];
            uint256 maxNewDebt = repayUnits.mulDivDown(
                _forwardFactor(maxForwardRate, targetMarket.maturity - sourceMarket.maturity), WAD
            );
            require(newDebt <= maxNewDebt, ForwardRateAboveMax(newDebt, maxNewDebt));
        }

        uint256 balanceAfter = loanToken.balanceOf(address(this));
        require(balanceAfter >= balanceBefore, LoanBalanceDecreased());
        require(balanceAfter <= balanceBefore, LoanBalanceIncreased());
    }

    /// @dev Repays up to `maxUnits` of `borrower`'s debt from this adapter's loan token balance.
    function _fillAtPar(Market calldata market, bytes32 id, address borrower, bool, uint256 maxUnits, address)
        internal
        override
        returns (uint256 units)
    {
        units = UtilsLib.min(maxUnits, _MORPHO_MIDNIGHT.debt(id, borrower));
        if (units == 0) return 0;
        SafeERC20.forceApprove(IERC20(market.loanToken), address(_MORPHO_MIDNIGHT), type(uint256).max);
        _MORPHO_MIDNIGHT.repay(market, units, borrower, address(0), "");
    }
}
