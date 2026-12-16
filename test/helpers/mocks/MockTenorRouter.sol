// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Les entreprises shippooor inc.
pragma solidity ^0.8.0;

import {Market} from "@midnight/interfaces/IMidnight.sol";
import {TenorRouter} from "../../../src/router/TenorRouter.sol";

contract MockTenorRouter is TenorRouter {
    constructor(address morphoMidnight) TenorRouter(morphoMidnight) {}

    function _fillAtPar(Market calldata, bytes32, address, bool, uint256, address)
        internal
        pure
        override
        returns (uint256)
    {
        return 0;
    }
}
