// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {Midnight} from "@midnight/Midnight.sol";
import {Market, CollateralParams, Offer} from "@midnight/interfaces/IMidnight.sol";
import {IdLib} from "@midnight/libraries/IdLib.sol";
import {TickLib} from "@midnight/libraries/TickLib.sol";
import {UtilsLib} from "@midnight/libraries/UtilsLib.sol";
import {DEFAULT_TICK_SPACING, WAD} from "@midnight/libraries/ConstantsLib.sol";
import {DummyRatifier} from "../../lib/midnight/test/helpers/DummyRatifier.sol";
import {Oracle} from "../../lib/midnight/test/helpers/Oracle.sol";
import {IMorpho, Id, MarketParams} from "@morphoBlue/interfaces/IMorpho.sol";
import {MarketParamsLib} from "@morphoBlue/libraries/MarketParamsLib.sol";
import {OracleMock} from "../../lib/morpho-blue/src/mocks/OracleMock.sol";
import {IVaultV2} from "@vault-v2/interfaces/IVaultV2.sol";
import {IVaultV2Factory} from "@vault-v2/interfaces/IVaultV2Factory.sol";
import {FundingLiquidityClamp} from "../../src/router/clamps/FundingLiquidityClamp.sol";
import {TenorRouter, ExecuteParams, Action, FillAxis, MidnightTakeData} from "../../src/router/TenorRouter.sol";
import {MockTenorRouter} from "../helpers/mocks/MockTenorRouter.sol";
import {MockERC20} from "../helpers/mocks/MockERC20.sol";
import {Fixtures} from "../helpers/Fixtures.sol";
import {enableDefaultLltvs} from "../helpers/LltvHelper.sol";
import {LIQUIDATION_CURSOR} from "../helpers/MaxLifLib.sol";

/// @dev The MidnightAdapter functions the tests call, typed with this repo's Midnight types.
interface ITestMidnightAdapter {
    function submit(bytes calldata data) external;
    function increaseMaxTtm(uint256 newMaxTtm) external;
    function setIsSubRatifier(address subRatifier, bool newIsSubRatifier) external;
}

interface ITestMidnightAdapterFactory {
    function createMidnightAdapter(
        address parentVault,
        uint256[] calldata durations,
        address enterGateFactory,
        bytes32 preSalt
    ) external returns (address);
}

/// @dev A Vault V2 lends on Midnight through its MidnightAdapter, funding buys from a Blue liquidity adapter, its idle
/// assets, or its own repaid Midnight credit; borrowers take the vault's buy offers.
contract FundingLiquidityClampIntegrationTest is Fixtures {
    using MarketParamsLib for MarketParams;

    uint256 internal constant VAULT_ASSETS = 1_000e18;
    uint256 internal constant BLUE_LLTV = 0.8e18;

    Midnight internal midnight;
    IMorpho internal blue;
    FundingLiquidityClamp internal clamp;
    TenorRouter internal router;
    DummyRatifier internal subRatifier;
    MockERC20 internal loanToken;
    MockERC20 internal collateralToken;
    MockERC20 internal blueCollateralToken;

    IVaultV2 internal vault;
    ITestMidnightAdapter internal adapter;
    address internal blueAdapter;

    Oracle internal midnightOracle;
    Market internal market;
    Market internal laterMarket;
    MarketParams internal blueParams;
    bytes32 internal blueId;
    uint256 internal buyTick;

    address internal owner = makeAddr("owner");
    address internal curator = makeAddr("curator");
    address internal allocator = makeAddr("allocator");
    address internal depositor = makeAddr("depositor");
    address internal borrower = makeAddr("borrower");
    address internal blueSupplier = makeAddr("blueSupplier");
    address internal blueBorrower = makeAddr("blueBorrower");

    function setUp() public {
        midnight = new Midnight();
        enableDefaultLltvs(midnight);
        midnight.setFeeClaimer(address(this));
        blue = deployMorphoBlue(address(this));
        clamp = new FundingLiquidityClamp(midnight, blue);
        router = new MockTenorRouter(address(midnight));
        subRatifier = new DummyRatifier();

        loanToken = new MockERC20("Loan", "LOAN", 18);
        collateralToken = new MockERC20("Collateral", "COL", 18);
        blueCollateralToken = new MockERC20("Blue collateral", "BCOL", 18);

        midnightOracle = new Oracle();
        market = _midnightMarket(block.timestamp + 30 days);
        laterMarket = _midnightMarket(block.timestamp + 60 days);
        midnight.touchMarket(market);
        midnight.touchMarket(laterMarket);
        buyTick = TickLib.priceToTick(0.99e18, DEFAULT_TICK_SPACING);

        address irm = deployCode("AdaptiveCurveIrm.sol:AdaptiveCurveIrm", abi.encode(address(blue)));
        OracleMock blueOracle = new OracleMock();
        blueOracle.setPrice(1e36);
        blue.enableIrm(irm);
        blue.enableLltv(BLUE_LLTV);
        blueParams = MarketParams({
            loanToken: address(loanToken),
            collateralToken: address(blueCollateralToken),
            oracle: address(blueOracle),
            irm: irm,
            lltv: BLUE_LLTV
        });
        blue.createMarket(blueParams);
        blueId = Id.unwrap(blueParams.id());

        _deployVault(irm);

        loanToken.mint(depositor, VAULT_ASSETS);
        vm.startPrank(depositor);
        loanToken.approve(address(vault), VAULT_ASSETS);
        vault.deposit(VAULT_ASSETS, depositor);
        vm.stopPrank();

        _collateralize(market, borrower, 4 * VAULT_ASSETS);
        _collateralize(laterMarket, borrower, 4 * VAULT_ASSETS);
    }

    /* SETUP HELPERS */

    function _midnightMarket(uint256 maturity) internal returns (Market memory m) {
        CollateralParams[] memory collaterals = new CollateralParams[](1);
        collaterals[0] = CollateralParams({
            token: address(collateralToken),
            lltv: 0.77e18,
            liquidationCursor: LIQUIDATION_CURSOR,
            oracle: address(midnightOracle)
        });
        m = Market({
            chainId: block.chainid,
            midnight: address(midnight),
            loanToken: address(loanToken),
            collateralParams: collaterals,
            maturity: maturity,
            rcfThreshold: 0,
            enterGate: address(0),
            liquidatorGate: address(0)
        });
    }

    /// @dev Deposits go to the Blue liquidity adapter; the MidnightAdapter can buy and ratifies offers through
    /// `subRatifier`.
    function _deployVault(address irm) internal {
        IVaultV2Factory vaultFactory = IVaultV2Factory(deployCode("VaultV2Factory.sol:VaultV2Factory"));
        ITestMidnightAdapterFactory adapterFactory = ITestMidnightAdapterFactory(
            deployCode("MidnightAdapterFactory.sol:MidnightAdapterFactory", abi.encode(address(midnight)))
        );

        vault = IVaultV2(vaultFactory.createVaultV2(owner, address(loanToken), bytes32(0)));
        vm.prank(owner);
        vault.setCurator(curator);
        adapter = ITestMidnightAdapter(
            adapterFactory.createMidnightAdapter(address(vault), new uint256[](0), address(0), bytes32(0))
        );
        blueAdapter = deployCode(
            "MorphoMarketV1AdapterV2.sol:MorphoMarketV1AdapterV2", abi.encode(address(vault), address(blue), irm)
        );

        _submitAndExecAdapter(abi.encodeCall(ITestMidnightAdapter.increaseMaxTtm, (365 days)));
        _submitAndExec(abi.encodeCall(IVaultV2.addAdapter, (address(adapter))));
        _submitAndExec(abi.encodeCall(IVaultV2.addAdapter, (blueAdapter)));
        _submitAndExec(abi.encodeCall(IVaultV2.setIsAllocator, (address(adapter), true)));
        _submitAndExec(abi.encodeCall(IVaultV2.setIsAllocator, (allocator, true)));

        _increaseCaps(abi.encode("this", address(adapter)));
        _increaseCaps(
            abi.encode(
                "collateralParams/rcfThreshold/liquidatorGate/enterGate",
                market.collateralParams,
                market.rcfThreshold,
                market.liquidatorGate,
                market.enterGate
            )
        );
        _increaseCaps(abi.encode("collateralToken", address(collateralToken)));
        _increaseCaps(abi.encode("this", blueAdapter));
        _increaseCaps(abi.encode("collateralToken", address(blueCollateralToken)));
        _increaseCaps(abi.encode("this/marketParams", blueAdapter, blueParams));

        vm.startPrank(allocator);
        vault.setLiquidityAdapterAndData(blueAdapter, abi.encode(blueParams));
        adapter.setIsSubRatifier(address(subRatifier), true);
        vm.stopPrank();
    }

    function _submitAndExec(bytes memory data) internal {
        vm.prank(curator);
        vault.submit(data);
        (bool success, bytes memory returnData) = address(vault).call(data);
        _bubble(success, returnData);
    }

    function _submitAndExecAdapter(bytes memory data) internal {
        vm.prank(curator);
        adapter.submit(data);
        (bool success, bytes memory returnData) = address(adapter).call(data);
        _bubble(success, returnData);
    }

    function _bubble(bool success, bytes memory returnData) internal pure {
        if (!success) {
            assembly ("memory-safe") {
                revert(add(32, returnData), mload(returnData))
            }
        }
    }

    function _increaseCaps(bytes memory idData) internal {
        _submitAndExec(abi.encodeCall(IVaultV2.increaseAbsoluteCap, (idData, type(uint128).max)));
        _submitAndExec(abi.encodeCall(IVaultV2.increaseRelativeCap, (idData, WAD)));
    }

    function _collateralize(Market memory m, address who, uint256 collateral) internal {
        collateralToken.mint(who, collateral);
        vm.startPrank(who);
        collateralToken.approve(address(midnight), collateral);
        midnight.supplyCollateral(m, 0, collateral, who);
        vm.stopPrank();
    }

    function _blueSupply(uint256 assets) internal {
        if (assets == 0) return;
        loanToken.mint(blueSupplier, assets);
        vm.startPrank(blueSupplier);
        loanToken.approve(address(blue), assets);
        blue.supply(blueParams, assets, 0, blueSupplier, "");
        vm.stopPrank();
    }

    function _blueBorrow(uint256 assets) internal {
        if (assets == 0) return;
        uint256 collateral = assets * 2;
        blueCollateralToken.mint(blueBorrower, collateral);
        vm.startPrank(blueBorrower);
        blueCollateralToken.approve(address(blue), collateral);
        blue.supplyCollateral(blueParams, collateral, blueBorrower, "");
        blue.borrow(blueParams, assets, 0, blueBorrower, blueBorrower);
        vm.stopPrank();
    }

    /* OFFER AND CLAMP BUILDERS */

    function _vaultBuyOffer(Market memory m, bytes memory callbackData) internal view returns (Offer memory offer) {
        offer.market = m;
        offer.buy = true;
        offer.maker = address(adapter);
        offer.start = block.timestamp;
        offer.expiry = m.maturity;
        offer.tick = buyTick;
        offer.callback = address(adapter);
        offer.callbackData = callbackData;
        offer.ratifier = address(adapter);
        offer.maxUnits = type(uint128).max;
        offer.continuousFeeCap = type(uint256).max;
    }

    function _blueFundedOffer() internal view returns (Offer memory) {
        return _vaultBuyOffer(market, abi.encode(blueAdapter, abi.encode(blueParams)));
    }

    function _clampData(FundingLiquidityClamp.Source source, address holder, bytes32 id)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encode(FundingLiquidityClamp.FundingLiquidityClampData({source: source, holder: holder, id: id}));
    }

    function _blueClampData() internal view returns (bytes memory) {
        return _clampData(FundingLiquidityClamp.Source.BLUE, blueAdapter, blueId);
    }

    function _ratifierData() internal view returns (bytes memory) {
        return abi.encode(address(subRatifier), bytes(""));
    }

    function _take(Offer memory offer, uint256 units) internal returns (uint256 buyerAssets) {
        vm.prank(borrower);
        (buyerAssets,) = midnight.take(offer, _ratifierData(), units, borrower, borrower, address(0), "");
    }

    /// @dev The clamped units fill, and one more unit reverts.
    function _assertTight(Offer memory offer, uint256 maxUnits, uint256 fundingAssets) internal {
        vm.prank(borrower);
        vm.expectRevert();
        midnight.take(offer, _ratifierData(), maxUnits + 1, borrower, borrower, address(0), "");

        uint256 buyerAssets = _take(offer, maxUnits);
        assertLe(buyerAssets, fundingAssets, "buyerAssets");
    }

    /* BLUE LIQUIDITY ADAPTER */

    function testFuzz_blueBoundIsTight(uint256 otherSupply, uint256 borrowed) public {
        otherSupply = bound(otherSupply, 0, 2 * VAULT_ASSETS);
        borrowed = bound(borrowed, 0, VAULT_ASSETS + otherSupply - 1e18);
        _blueSupply(otherSupply);
        _blueBorrow(borrowed);

        uint256 funding = clamp.fundingAssets(
            address(loanToken), abi.decode(_blueClampData(), (FundingLiquidityClamp.FundingLiquidityClampData))
        );
        uint256 expected = UtilsLib.min(VAULT_ASSETS, VAULT_ASSETS + otherSupply - borrowed);
        assertApproxEqAbs(funding, expected, 1, "funding assets");

        Offer memory offer = _blueFundedOffer();
        _assertTight(offer, clamp.maxUnits(offer, _blueClampData()), funding);
    }

    function testFuzz_blueBoundStaysExecutableAfterAccrual(uint256 otherSupply, uint256 borrowed, uint256 elapsed)
        public
    {
        otherSupply = bound(otherSupply, 0, 2 * VAULT_ASSETS);
        borrowed = bound(borrowed, 1e18, VAULT_ASSETS + otherSupply - 1e18);
        elapsed = bound(elapsed, 1, 20 days);
        _blueSupply(otherSupply);
        _blueBorrow(borrowed);
        vm.warp(block.timestamp + elapsed);

        Offer memory offer = _blueFundedOffer();
        uint256 maxUnits = clamp.maxUnits(offer, _blueClampData());
        assertGt(maxUnits, 0, "maxUnits");
        _take(offer, maxUnits);
    }

    /// @dev Accrual leaves Blue liquidity unchanged, so the bound only moves when the vault's position binds.
    function test_blueLiquidityBoundIgnoresAccrual() public {
        _blueBorrow(VAULT_ASSETS / 2);
        Offer memory offer = _blueFundedOffer();
        uint256 before = clamp.maxUnits(offer, _blueClampData());

        vm.warp(block.timestamp + 10 days);
        blue.accrueInterest(blueParams);

        assertEq(clamp.maxUnits(offer, _blueClampData()), before, "maxUnits");
    }

    function test_blueBoundFollowsOtherBorrows() public {
        Offer memory offer = _blueFundedOffer();
        uint256 before = clamp.maxUnits(offer, _blueClampData());

        _blueBorrow(VAULT_ASSETS / 4);

        uint256 afterBorrow = clamp.maxUnits(offer, _blueClampData());
        assertLt(afterBorrow, before, "maxUnits");
        _take(offer, afterBorrow);
    }

    /* VAULT IDLE ASSETS */

    function testFuzz_balanceBoundIsTight(uint256 idle) public {
        idle = bound(idle, 1e18, VAULT_ASSETS);
        vm.prank(allocator);
        vault.deallocate(blueAdapter, abi.encode(blueParams), idle);

        Offer memory offer = _vaultBuyOffer(market, abi.encode(address(0), bytes("")));
        bytes memory clampData = _clampData(FundingLiquidityClamp.Source.BALANCE, address(vault), bytes32(0));
        _assertTight(offer, clamp.maxUnits(offer, clampData), idle);
    }

    /* SELF-FUNDED FROM REPAID MIDNIGHT CREDIT */

    function testFuzz_midnightWithdrawableBoundIsTight(uint256 repaid) public {
        repaid = bound(repaid, 1e18, VAULT_ASSETS / 2);
        // The vault lends in `market`, then the borrower repays early, making `repaid` withdrawable.
        _take(_blueFundedOffer(), VAULT_ASSETS / 2);
        loanToken.mint(borrower, repaid);
        vm.startPrank(borrower);
        loanToken.approve(address(midnight), repaid);
        midnight.repay(market, repaid, borrower, address(0), "");
        vm.stopPrank();
        assertEq(midnight.withdrawable(IdLib.toId(market)), repaid, "withdrawable");

        Offer memory offer = _vaultBuyOffer(laterMarket, abi.encode(address(adapter), abi.encode(market)));
        bytes memory clampData =
            _clampData(FundingLiquidityClamp.Source.MIDNIGHT_WITHDRAWABLE, address(0), IdLib.toId(market));
        _assertTight(offer, clamp.maxUnits(offer, clampData), repaid);
    }

    /* EDGES */

    function test_sellOfferIsZero() public view {
        Offer memory offer = _blueFundedOffer();
        offer.buy = false;
        assertEq(clamp.maxUnits(offer, _blueClampData()), 0);
    }

    function test_emptyFundingIsZero() public {
        _blueBorrow(VAULT_ASSETS);
        assertEq(clamp.maxUnits(_blueFundedOffer(), _blueClampData()), 0);
    }

    /* ROUTER */

    function test_routerClampsVaultOfferToBlueLiquidity() public {
        _blueBorrow(VAULT_ASSETS / 2);
        Offer memory offer = _blueFundedOffer();
        uint256 maxUnits = clamp.maxUnits(offer, _blueClampData());

        Action[] memory actions = new Action[](1);
        actions[0] = Action({
            take: MidnightTakeData({
                takeUnits: 2 * VAULT_ASSETS,
                takerCallback: address(0),
                takerCallbackData: "",
                receiverIfTakerIsSeller: borrower,
                ratifierData: _ratifierData()
            }),
            allowRevert: false,
            offer: offer,
            clamp: address(clamp),
            clampData: _blueClampData(),
            feeAdjuster: address(0),
            feeAdjusterData: ""
        });
        ExecuteParams memory params;
        params.fillAxis = FillAxis.UNITS;
        params.maxFill = type(uint128).max;
        params.maxPrice = type(uint256).max;
        params.maxContinuousFee = type(uint256).max;

        vm.startPrank(borrower);
        midnight.setIsAuthorized(address(router), true, borrower);
        (,, uint256 units) = router.execute(params, actions);
        vm.stopPrank();

        assertEq(units, maxUnits, "filled units");
    }
}
