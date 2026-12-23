// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Les entreprises shippooor inc.
pragma solidity 0.8.34;

import {CoreAdapter} from "@bundler3/adapters/CoreAdapter.sol";
import {VaultAuthorizationAdapterBase} from "./VaultAuthorizationAdapterBase.sol";

/// @title VaultAuthorizationAdapter
/// @notice Bundler3 adapter for ratifying a Vault V2 MidnightAdapter's offer roots on behalf of the bundle initiator.
contract VaultAuthorizationAdapter is VaultAuthorizationAdapterBase {
    /* CONSTRUCTOR */

    /// @param bundler3 The Bundler3 contract address.
    constructor(address bundler3) CoreAdapter(bundler3) {}
}
