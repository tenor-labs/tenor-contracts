// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Les entreprises shippooor inc.
pragma solidity >=0.5.0;

interface IVaultAuthorizationAdapter {
    // FUNCTIONS

    /// @notice Sets ratification of `root` for `midnightAdapter`'s offers on `ratifier`, on behalf of the initiator.
    /// @dev The initiator must have authorized this adapter on Morpho Midnight.
    function midnightAdapterRatifierSetIsRootRatified(
        address ratifier,
        address midnightAdapter,
        bytes32 root,
        bool newIsRootRatified
    ) external;
}
