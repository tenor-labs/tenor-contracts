// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Les entreprises shippooor inc.
pragma solidity >=0.5.0;

/// @title IVaultV2MidnightAdapterRatifier
/// @notice The function of Vault V2's `MidnightAdapter` ratifiers that `VaultAuthorizationAdapter` calls.
interface IVaultV2MidnightAdapterRatifier {
    function setIsRootRatified(address maker, bytes32 root, bool newIsRootRatified, address onBehalf)
        external
        returns (bytes32);
}
