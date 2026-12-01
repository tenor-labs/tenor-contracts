// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Les entreprises shippooor inc.
pragma solidity 0.8.34;

import {CoreAdapter} from "@bundler3/adapters/CoreAdapter.sol";
import {Market} from "@midnight/interfaces/IMidnight.sol";
import {IdLib} from "@midnight/libraries/IdLib.sol";
import {UtilsLib} from "@midnight/libraries/UtilsLib.sol";
import {WAD} from "@midnight/libraries/ConstantsLib.sol";
import {IVaultV2} from "@vault-v2/interfaces/IVaultV2.sol";
import {TenorRouter, ExecuteParams, Action, MidnightTakeData} from "../router/TenorRouter.sol";
import {ITenorRouter} from "../router/interfaces/ITenorRouter.sol";
import {RouterLib} from "../libraries/RouterLib.sol";
import {IVaultV2MidnightAdapter} from "./interfaces/IVaultV2MidnightAdapter.sol";
import {ITenorVaultRouterAdapter, NetRateBounds} from "./interfaces/ITenorVaultRouterAdapter.sol";

/// @title TenorVaultRouterAdapter
/// @notice Bundler3 adapter running TenorRouter batches with a Vault V2 MidnightAdapter as the Midnight taker.
/// @dev The vault's curator makes this contract an allocator; the vault's allocators then call it through Bundler3.
contract TenorVaultRouterAdapter is TenorRouter, CoreAdapter, ITenorVaultRouterAdapter {
    /// @dev The MidnightAdapter taking in the running batch, zero outside a batch.
    address internal transient _midnightAdapter;

    constructor(address bundler3, address morphoMidnight) CoreAdapter(bundler3) TenorRouter(morphoMidnight) {}

    modifier withMidnightAdapter(address midnightAdapter) {
        if (_midnightAdapter != address(0)) revert NestedExecution();
        address vault = IVaultV2MidnightAdapter(midnightAdapter).parentVault();
        if (!IVaultV2(vault).isAllocator(initiator())) revert NotAllocator();
        _midnightAdapter = midnightAdapter;
        _;
        _midnightAdapter = address(0);
    }

    /// @dev The Midnight taker is the batch's MidnightAdapter, not the Bundler3 initiator.
    function _initiator() internal view override returns (address) {
        return _midnightAdapter;
    }

    /* EXTERNAL */

    /// @inheritdoc ITenorRouter
    function execute(ExecuteParams calldata, Action[] calldata)
        external
        pure
        override(TenorRouter, ITenorRouter)
        returns (uint256, uint256, uint256)
    {
        revert MidnightAdapterRequired();
    }

    /// @inheritdoc ITenorVaultRouterAdapter
    function vaultExecute(
        address midnightAdapter,
        ExecuteParams calldata params,
        NetRateBounds calldata rateBounds,
        Action[] calldata actions
    ) external onlyBundler3 withMidnightAdapter(midnightAdapter) returns (uint256, uint256, uint256) {
        (uint256[3] memory totals,) = _executeVault(params, rateBounds, actions);
        return (totals[0], totals[1], totals[2]);
    }

    /// @inheritdoc ITenorVaultRouterAdapter
    function vaultExecuteAndConsume(
        address midnightAdapter,
        ExecuteParams calldata params,
        NetRateBounds calldata rateBounds,
        Action[] calldata actions,
        bytes32 consumeGroup,
        uint128 maxConsumed
    ) external onlyBundler3 withMidnightAdapter(midnightAdapter) returns (uint256, uint256, uint256) {
        (uint256[3] memory totals, uint256[3] memory rawTotals) = _executeVault(params, rateBounds, actions);

        uint8 fillIndex = _fillIndex(params.fillAxis, actions, midnightAdapter);
        uint256 newConsumed = _MORPHO_MIDNIGHT.consumed(midnightAdapter, consumeGroup) + rawTotals[fillIndex];
        if (newConsumed > maxConsumed) revert ConsumedCapExceeded(newConsumed, maxConsumed);
        // Cast safe: newConsumed <= maxConsumed <= type(uint128).max.
        // forge-lint: disable-next-line(unsafe-typecast)
        IVaultV2MidnightAdapter(midnightAdapter).setConsumed(consumeGroup, uint128(newConsumed));
        return (totals[0], totals[1], totals[2]);
    }

    /* INTERNAL */

    /// @dev Rejects unsupported action fields, resolves sentinels, withdraws repaid credit at par on a sell batch,
    /// takes the rest and checks its net rate; the withdrawal counts toward the fill and the totals.
    function _executeVault(ExecuteParams calldata params, NetRateBounds calldata rateBounds, Action[] calldata actions)
        internal
        returns (uint256[3] memory totals, uint256[3] memory rawTotals)
    {
        if (actions.length == 0) revert EmptyActions();
        for (uint256 i; i < actions.length; i++) {
            MidnightTakeData calldata d = actions[i].take;
            if (
                d.takerCallback != address(0) || d.receiverIfTakerIsSeller != address(0)
                    || actions[i].feeAdjuster != address(0)
            ) revert UnsupportedActionField(i);
        }

        uint256 maxFill = params.maxFill;
        uint256 minFill = params.minFill;
        if (maxFill == type(uint256).max || minFill == type(uint256).max) {
            uint8 fillIndex = _fillIndex(params.fillAxis, actions, _midnightAdapter);
            uint256 resolved = _resolveSentinel(fillIndex, actions);
            if (resolved == 0) revert SentinelResolvedToZero(fillIndex);
            if (maxFill == type(uint256).max) maxFill = resolved;
            if (minFill == type(uint256).max) minFill = resolved;
        }

        Market calldata market = actions[0].offer.market;
        bool sell = !_initiatorIsBuyer(actions[0], _midnightAdapter);
        uint256 withdrawn;
        if (sell) {
            withdrawn = _withdrawAtPar(market, maxFill);
            maxFill -= withdrawn;
            minFill = UtilsLib.zeroFloorSub(minFill, withdrawn);
        }

        bytes32 id = _MORPHO_MIDNIGHT.touchMarket(market);
        (uint128 creditBefore, uint128 pendingFeeBefore,) =
            _MORPHO_MIDNIGHT.updatePositionView(market, id, _midnightAdapter);
        uint256 debtBefore = _MORPHO_MIDNIGHT.debt(id, _midnightAdapter);
        (totals, rawTotals) = _execute(params, actions, maxFill, minFill);
        _checkNetRate(market, id, rateBounds, sell, creditBefore, pendingFeeBefore, debtBefore, rawTotals);

        totals[RouterLib.FILL_SELLER_ASSETS] += withdrawn;
        totals[RouterLib.FILL_UNITS] += withdrawn;
        rawTotals[RouterLib.FILL_SELLER_ASSETS] += withdrawn;
        rawTotals[RouterLib.FILL_UNITS] += withdrawn;
    }

    /// @dev Withdraws up to `maxUnits` of the MidnightAdapter's repaid credit in `market` to the vault, one asset per
    /// unit; returns the units withdrawn.
    function _withdrawAtPar(Market calldata market, uint256 maxUnits) internal returns (uint256 units) {
        bytes32 id = _MORPHO_MIDNIGHT.touchMarket(market);
        units = UtilsLib.min(
            UtilsLib.min(maxUnits, _updatedCredit(market, id, _midnightAdapter)), _MORPHO_MIDNIGHT.withdrawable(id)
        );
        if (units == 0) return 0;
        address vault = IVaultV2MidnightAdapter(_midnightAdapter).parentVault();
        IVaultV2(vault).deallocate(_midnightAdapter, abi.encode(market), units);
        emit WithdrawnAtPar(_midnightAdapter, id, units);
    }

    /// @dev Mirrors MidnightAdapter's buy and sale guardrails on the batch's taker fills: net credit bought against
    /// buyer assets, net credit sold against seller assets.
    /// @dev Net units come from the router's taker units with Midnight.take's fee formulas, not from the position,
    /// which maker callbacks can move by filling the adapter's own offers mid-batch. Batch-level rounding is never
    /// looser than Midnight's per-take rounding.
    function _checkNetRate(
        Market calldata market,
        bytes32 id,
        NetRateBounds calldata rateBounds,
        bool sell,
        uint256 creditBefore,
        uint256 pendingFeeBefore,
        uint256 debtBefore,
        uint256[3] memory rawTotals
    ) internal view {
        uint256 units = rawTotals[RouterLib.FILL_UNITS];
        uint256 ttm = UtilsLib.zeroFloorSub(market.maturity, block.timestamp);
        if (sell) {
            if (rateBounds.maxNetSellRate == type(uint256).max) return;
            uint256 creditDecrease = UtilsLib.min(units, creditBefore);
            uint256 pendingFeeDecrease =
                creditBefore > 0 ? UtilsLib.mulDivDown(pendingFeeBefore, creditDecrease, creditBefore) : 0;
            uint256 sold = units - pendingFeeDecrease;
            uint256 assets = rawTotals[RouterLib.FILL_SELLER_ASSETS];
            if (assets < UtilsLib.mulDivUp(sold, WAD, WAD + rateBounds.maxNetSellRate * ttm)) {
                revert NetRateOutOfBounds(sold, assets);
            }
        } else {
            if (rateBounds.minNetBuyRate == 0) return;
            uint256 creditIncrease = UtilsLib.zeroFloorSub(units, debtBefore);
            uint256 pendingFeeIncrease =
                UtilsLib.mulDivUp(creditIncrease, _MORPHO_MIDNIGHT.continuousFee(id) * ttm, WAD);
            uint256 bought = units - pendingFeeIncrease;
            uint256 assets = rawTotals[RouterLib.FILL_BUYER_ASSETS];
            if (bought < assets || (bought - assets) * WAD < rateBounds.minNetBuyRate * ttm * assets) {
                revert NetRateOutOfBounds(bought, assets);
            }
        }
    }

    /// @dev `FILL_UNITS` resolves to the MidnightAdapter's debt on a buy batch, its up-to-date credit on a sell batch.
    function _resolveSentinel(uint8 fillIndex, Action[] calldata actions) internal view returns (uint256) {
        if (fillIndex != RouterLib.FILL_UNITS) revert SentinelNotSupported(fillIndex);
        bytes32 id = IdLib.toId(actions[0].offer.market);
        if (_initiatorIsBuyer(actions[0], _midnightAdapter)) return _MORPHO_MIDNIGHT.debt(id, _midnightAdapter);
        if (_MORPHO_MIDNIGHT.tickSpacing(id) == 0) return 0;
        return _updatedCredit(actions[0].offer.market, id, _midnightAdapter);
    }

    /// @dev Caps the take as TenorRouter does, then takes through the MidnightAdapter, which is the taker, the payer
    /// and its own taker callback.
    function _dispatchMidnightTake(Action calldata action, address taker, uint8 fillIndex, uint256 remaining)
        internal
        override
        returns (bool, uint256, uint256, uint256, bytes32, bytes memory)
    {
        bytes32 marketId = IdLib.toId(action.offer.market);
        uint256 takeUnits = _capTakeUnits(action, action.take.takeUnits, fillIndex, remaining, marketId);
        if (takeUnits == 0) return (true, 0, 0, 0, marketId, "");

        try IVaultV2MidnightAdapter(taker)
            .take(action.offer, action.take.ratifierData, takeUnits, action.take.takerCallbackData) returns (
            uint256 buyerAssets, uint256 sellerAssets
        ) {
            return (true, buyerAssets, sellerAssets, takeUnits, marketId, "");
        } catch (bytes memory reason) {
            return (false, 0, 0, 0, marketId, reason);
        }
    }
}
