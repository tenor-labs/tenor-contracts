// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Les entreprises shippooor inc.
pragma solidity 0.8.34;

import {ITakeClamp} from "../interfaces/ITakeClamp.sol";
import {IMidnight, Offer} from "@midnight/interfaces/IMidnight.sol";
import {TickLib} from "@midnight/libraries/TickLib.sol";
import {UtilsLib} from "@midnight/libraries/UtilsLib.sol";
import {WAD} from "@midnight/libraries/ConstantsLib.sol";
import {IMorpho, Id, Market as BlueMarket} from "@morphoBlue/interfaces/IMorpho.sol";
import {SharesMathLib} from "@morphoBlue/libraries/SharesMathLib.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TakeMathLib} from "../../libraries/TakeMathLib.sol";

/// @title FundingLiquidityClamp
/// @notice Clamp that bounds takeUnits for BUY offers by the liquidity of the source funding the buyer's callback.
/// @dev Only reads the funding liquidity; every other constraint on the buy (caps, maker settings, the buyer's
/// position in the funding source) is expected in takeUnits.
/// @dev clampData is trusted to describe the source the offer's callback actually withdraws from.
/// @dev Blue liquidity and position are read without accruing interest: liquidity does not change with accrual, and
/// the position is under-estimated by the unaccrued interest.
/// @dev Ignores a Blue loan token balance below liquidity, which only happens during a Blue flash loan.
/// @dev Offer consumption is checked structurally by TenorRouter.
contract FundingLiquidityClamp is ITakeClamp {
    using SharesMathLib for uint256;

    /// @notice Where the buyer's callback takes the loan token from.
    enum Source {
        BALANCE, // `holder`'s loan token balance.
        BLUE, // `holder`'s supply on the Blue market `id`, withdrawable within the market's liquidity.
        MIDNIGHT_WITHDRAWABLE // Withdrawable liquidity of the Midnight market `id`.
    }

    /// @notice Data decoded from clampData.
    struct FundingLiquidityClampData {
        Source source;
        address holder; // Unused by MIDNIGHT_WITHDRAWABLE.
        bytes32 id; // Unused by BALANCE.
    }

    /// @notice The Morpho Midnight protocol contract.
    IMidnight public immutable MORPHO_MIDNIGHT;

    /// @notice The Morpho Blue protocol contract.
    IMorpho public immutable MORPHO_BLUE;

    constructor(IMidnight morphoMidnight, IMorpho morphoBlue) {
        MORPHO_MIDNIGHT = morphoMidnight;
        MORPHO_BLUE = morphoBlue;
    }

    /// @inheritdoc ITakeClamp
    function maxUnits(Offer calldata offer, bytes calldata clampData) external view override returns (uint256) {
        // BUY-only: the funding is pulled by onBuy.
        if (!offer.buy) return 0;

        FundingLiquidityClampData memory data = abi.decode(clampData, (FundingLiquidityClampData));

        uint256 assets = fundingAssets(offer.market.loanToken, data);
        if (assets == 0) return 0;

        // Tight inverse: largest units such that units.mulDivDown(buyerPrice, WAD) <= assets.
        return TakeMathLib.mulDivDownInverse(assets, WAD, TickLib.tickToPrice(offer.tick));
    }

    /// @notice Returns the loan token assets the source described by `data` can fund.
    function fundingAssets(address loanToken, FundingLiquidityClampData memory data) public view returns (uint256) {
        if (data.source == Source.BALANCE) return IERC20(loanToken).balanceOf(data.holder);
        if (data.source == Source.MIDNIGHT_WITHDRAWABLE) return MORPHO_MIDNIGHT.withdrawable(data.id);

        BlueMarket memory blueMarket = MORPHO_BLUE.market(Id.wrap(data.id));
        uint256 supplyAssets = uint256(MORPHO_BLUE.position(Id.wrap(data.id), data.holder).supplyShares)
            .toAssetsDown(blueMarket.totalSupplyAssets, blueMarket.totalSupplyShares);
        return UtilsLib.min(supplyAssets, blueMarket.totalSupplyAssets - blueMarket.totalBorrowAssets);
    }
}
