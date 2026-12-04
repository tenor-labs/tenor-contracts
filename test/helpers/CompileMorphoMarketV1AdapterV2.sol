// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {MorphoMarketV1AdapterV2} from "@vault-v2/adapters/MorphoMarketV1AdapterV2.sol";

/// @dev Compile-only shim so `deployCode("MorphoMarketV1AdapterV2.sol:MorphoMarketV1AdapterV2", ...)` finds an
/// artifact.
contract CompileMorphoMarketV1AdapterV2 {
    function _unused(MorphoMarketV1AdapterV2) external pure {}
}
