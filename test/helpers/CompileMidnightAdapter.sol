// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.37;

import {MidnightAdapterFactory} from "../../lib/vault-v2-midnight/src/adapters/midnight/MidnightAdapterFactory.sol";

/// @dev Compile-only shim so `deployCode("MidnightAdapterFactory.sol:MidnightAdapterFactory", ...)` finds an artifact.
/// @dev `lib/vault-v2-midnight` is a test-only pin of vault-v2 with the Midnight adapter; `src/` builds against
/// `lib/vault-v2`.
contract CompileMidnightAdapter {
    function _unused(MidnightAdapterFactory) external pure {}
}
