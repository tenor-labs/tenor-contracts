// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Les entreprises shippooor inc.
pragma solidity >=0.5.0;

import {ExecuteParams, Action} from "../../router/TenorRouter.sol";
import {ITenorRouter} from "../../router/interfaces/ITenorRouter.sol";

interface ITenorVaultRouterAdapter is ITenorRouter {
    // EVENTS

    /// @notice A sell batch withdrew `units` of `midnightAdapter`'s repaid credit in `marketId` to the vault at par.
    /// @dev Emitted before the batch's `BatchExecuted`, whose totals include these units.
    event WithdrawnAtPar(address indexed midnightAdapter, bytes32 indexed marketId, uint256 units);

    // ERRORS

    /// @notice The Bundler3 initiator is not an allocator of the MidnightAdapter's parent vault.
    error NotAllocator();

    /// @notice `execute` was called; vault batches go through `vaultExecute`.
    error MidnightAdapterRequired();

    /// @notice Action `index` sets `takerCallback`, `receiverIfTakerIsSeller` or `feeAdjuster`, which the
    /// MidnightAdapter does not take.
    error UnsupportedActionField(uint256 index);

    /// @notice A `type(uint256).max` `maxFill`/`minFill` was supplied for a fill index other than `FILL_UNITS`, or on
    /// a buy batch.
    error SentinelNotSupported(uint8 fillIndex);

    /// @notice A `type(uint256).max` `maxFill`/`minFill` resolved to zero.
    error SentinelResolvedToZero(uint8 fillIndex);

    /// @notice The post-execution group counter would exceed `maxConsumed`.
    error ConsumedCapExceeded(uint256 newConsumed, uint256 maxConsumed);

    // FUNCTIONS

    /// @notice Executes a batch with `midnightAdapter` as the Midnight taker for every action.
    /// @dev The Bundler3 initiator must be an allocator of `midnightAdapter`'s parent vault, and this adapter must be
    /// one too.
    /// @dev `maxFill`/`minFill` = `type(uint256).max` resolves to the adapter's credit on a `FillAxis.UNITS` sell
    /// batch, and reverts `SentinelNotSupported` otherwise.
    /// @dev A sell batch first withdraws the adapter's repaid credit at par, up to `maxFill`, then takes the rest.
    /// The withdrawal counts toward `minFill`, the price bounds and the totals.
    /// @return buyerAssets Total buyer-side asset flow across the batch.
    /// @return sellerAssets Total seller-side asset flow across the batch.
    /// @return units Total market units filled across the batch.
    function vaultExecute(address midnightAdapter, ExecuteParams calldata params, Action[] calldata actions)
        external
        returns (uint256 buyerAssets, uint256 sellerAssets, uint256 units);

    /// @notice `vaultExecute`, then adds the filled amount on `params.fillAxis` to the MidnightAdapter's
    /// `consumed[consumeGroup]`.
    /// @param maxConsumed Cap on the counter after the write; `type(uint128).max` disables.
    function vaultExecuteAndConsume(
        address midnightAdapter,
        ExecuteParams calldata params,
        Action[] calldata actions,
        bytes32 consumeGroup,
        uint128 maxConsumed
    ) external returns (uint256 buyerAssets, uint256 sellerAssets, uint256 units);
}
