// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.19;

import {AdaptiveCurveIrm} from "../../lib/vault-v2/lib/morpho-blue-irm/src/adaptive-curve-irm/AdaptiveCurveIrm.sol";

/// @dev Compile-only shim so `deployCode("AdaptiveCurveIrm.sol:AdaptiveCurveIrm", ...)` finds an artifact.
contract CompileAdaptiveCurveIrm {
    function _unused(AdaptiveCurveIrm) external pure {}
}
