// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Les entreprises shippooor inc.
pragma solidity >=0.5.0;

import {Offer} from "@midnight/interfaces/IMidnight.sol";

/// @title IVaultV2MidnightAdapter
/// @notice The functions of Vault V2's `MidnightAdapter` that `TenorVaultRouterAdapter` calls.
interface IVaultV2MidnightAdapter {
    function parentVault() external view returns (address);

    function take(Offer memory offer, bytes calldata ratifierData, uint256 units, bytes calldata takerCallbackData)
        external
        returns (uint256 buyerAssets, uint256 sellerAssets);

    function setConsumed(bytes32 group, uint128 amount) external;
}
