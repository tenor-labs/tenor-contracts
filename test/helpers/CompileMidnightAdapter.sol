// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.37;

import {MidnightAdapterFactory} from "../../lib/vault-v2-midnight/src/adapters/midnight/MidnightAdapterFactory.sol";
import {
    MidnightAdapterRateRatifierV1
} from "../../lib/vault-v2-midnight/src/adapters/midnight/ratifiers/MidnightAdapterRateRatifierV1.sol";
import {
    MidnightAdapterPriceRatifierV1
} from "../../lib/vault-v2-midnight/src/adapters/midnight/ratifiers/MidnightAdapterPriceRatifierV1.sol";

/// @dev Compile-only shim so `deployCode` finds the artifacts of the MidnightAdapter factory and ratifiers.
/// @dev `lib/vault-v2-midnight` is a test-only pin of vault-v2 with the Midnight adapter; `src/` builds against
/// `lib/vault-v2`.
contract CompileMidnightAdapter {
    function _unused(MidnightAdapterFactory, MidnightAdapterRateRatifierV1, MidnightAdapterPriceRatifierV1)
        external
        pure {}
}
