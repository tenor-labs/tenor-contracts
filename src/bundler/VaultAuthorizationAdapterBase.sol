// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Les entreprises shippooor inc.
pragma solidity 0.8.34;

import {CoreAdapter} from "@bundler3/adapters/CoreAdapter.sol";
import {IVaultV2MidnightAdapterRatifier} from "./interfaces/IVaultV2MidnightAdapterRatifier.sol";
import {IVaultAuthorizationAdapter} from "./interfaces/IVaultAuthorizationAdapter.sol";

/// @title VaultAuthorizationAdapterBase
/// @notice Bundler3 adapter for ratifying a Vault V2 MidnightAdapter's offer roots. Pins `onBehalf` to
/// `initiator()`.
abstract contract VaultAuthorizationAdapterBase is CoreAdapter, IVaultAuthorizationAdapter {
    /// @inheritdoc IVaultAuthorizationAdapter
    function midnightAdapterRatifierSetIsRootRatified(
        address ratifier,
        address midnightAdapter,
        bytes32 root,
        bool newIsRootRatified
    ) external onlyBundler3 {
        IVaultV2MidnightAdapterRatifier(ratifier)
            .setIsRootRatified(midnightAdapter, root, newIsRootRatified, initiator());
    }
}
