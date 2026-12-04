// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Les entreprises shippooor inc.
pragma solidity 0.8.34;

import {CoreAdapter} from "@bundler3/adapters/CoreAdapter.sol";
import {Market} from "@midnight/interfaces/IMidnight.sol";
import {IdLib} from "@midnight/libraries/IdLib.sol";
import {UtilsLib} from "@midnight/libraries/UtilsLib.sol";
import {IVaultV2} from "@vault-v2/interfaces/IVaultV2.sol";
import {TenorRouter, ExecuteParams, Action, MidnightTakeData} from "../router/TenorRouter.sol";
import {ITenorRouter} from "../router/interfaces/ITenorRouter.sol";
import {RouterLib} from "../libraries/RouterLib.sol";
import {NetRateLib, NetRateBounds, PositionSnapshot} from "../libraries/NetRateLib.sol";
import {IVaultV2MidnightAdapter} from "./interfaces/IVaultV2MidnightAdapter.sol";
import {ITenorVaultRouterAdapter} from "./interfaces/ITenorVaultRouterAdapter.sol";

/// @title TenorVaultRouterAdapter
/// @notice Bundler3 adapter running TenorRouter batches with a Vault V2 MidnightAdapter as the Midnight taker.
/// @dev The vault's curator makes this contract an allocator; the vault's allocators then call it through Bundler3.
contract TenorVaultRouterAdapter is TenorRouter, CoreAdapter, ITenorVaultRouterAdapter {
    /// @dev The MidnightAdapter taking in the running batch, zero outside a batch.
    address internal transient _midnightAdapter;

    /// @dev The MidnightAdapter's parent vault, as checked by `withMidnightAdapter`; zero outside a batch.
    address internal transient _vault;

    constructor(address bundler3, address morphoMidnight) CoreAdapter(bundler3) TenorRouter(morphoMidnight) {}

    modifier withMidnightAdapter(address midnightAdapter) {
        if (_midnightAdapter != address(0)) revert NestedExecution();
        address vault = IVaultV2MidnightAdapter(midnightAdapter).parentVault();
        if (!IVaultV2(vault).isAllocator(initiator())) revert NotAllocator();
        _midnightAdapter = midnightAdapter;
        _vault = vault;
        _;
        _midnightAdapter = address(0);
        _vault = address(0);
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
        bytes32 id = _MORPHO_MIDNIGHT.touchMarket(market);
        uint256 withdrawn;
        if (sell) {
            withdrawn = _withdrawAtPar(market, id, maxFill);
            maxFill -= withdrawn;
            minFill = UtilsLib.zeroFloorSub(minFill, withdrawn);
        }

        PositionSnapshot memory before = NetRateLib.snapshot(_MORPHO_MIDNIGHT, market, id, _midnightAdapter);
        (totals, rawTotals) = _execute(params, actions, maxFill, minFill);
        _checkNetRate(market, id, rateBounds, sell, before, rawTotals);

        totals[RouterLib.FILL_SELLER_ASSETS] += withdrawn;
        totals[RouterLib.FILL_UNITS] += withdrawn;
        rawTotals[RouterLib.FILL_SELLER_ASSETS] += withdrawn;
        rawTotals[RouterLib.FILL_UNITS] += withdrawn;
    }

    /// @dev Withdraws up to `maxUnits` of the MidnightAdapter's repaid credit in `market` (id `id`, touched) to the
    /// vault, one asset per unit; returns the units withdrawn.
    function _withdrawAtPar(Market calldata market, bytes32 id, uint256 maxUnits) internal returns (uint256 units) {
        units = UtilsLib.min(
            UtilsLib.min(maxUnits, _updatedCredit(market, id, _midnightAdapter)), _MORPHO_MIDNIGHT.withdrawable(id)
        );
        if (units == 0) return 0;
        IVaultV2(_vault).deallocate(_midnightAdapter, abi.encode(market), units);
        emit WithdrawnAtPar(_midnightAdapter, id, units);
    }

    /// @dev Checks the batch's taker fills against `rateBounds` with NetRateLib.
    function _checkNetRate(
        Market calldata market,
        bytes32 id,
        NetRateBounds calldata rateBounds,
        bool sell,
        PositionSnapshot memory before,
        uint256[3] memory rawTotals
    ) internal view {
        uint256 units = rawTotals[RouterLib.FILL_UNITS];
        uint256 ttm = UtilsLib.zeroFloorSub(market.maturity, block.timestamp);
        if (sell) {
            uint256 sold = NetRateLib.netUnitsSold(before, units);
            uint256 assets = rawTotals[RouterLib.FILL_SELLER_ASSETS];
            if (!NetRateLib.sellWithin(sold, assets, rateBounds.maxNetSellRate, ttm)) {
                revert NetRateOutOfBounds(sold, assets);
            }
        } else {
            uint256 bought = NetRateLib.netUnitsBought(before, units, _MORPHO_MIDNIGHT.continuousFee(id), ttm);
            uint256 assets = rawTotals[RouterLib.FILL_BUYER_ASSETS];
            if (!NetRateLib.buyWithin(bought, assets, rateBounds.minNetBuyRate, ttm)) {
                revert NetRateOutOfBounds(bought, assets);
            }
        }
    }

    /// @dev `FILL_UNITS` resolves to the MidnightAdapter's up-to-date credit on a sell batch. Buy batches have no
    /// sentinel: the MidnightAdapter holds no collateral, so it never has debt to close.
    function _resolveSentinel(uint8 fillIndex, Action[] calldata actions) internal view returns (uint256) {
        if (fillIndex != RouterLib.FILL_UNITS || _initiatorIsBuyer(actions[0], _midnightAdapter)) {
            revert SentinelNotSupported(fillIndex);
        }
        bytes32 id = IdLib.toId(actions[0].offer.market);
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
