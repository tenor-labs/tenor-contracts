// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {Midnight} from "@midnight/Midnight.sol";
import {Market, CollateralParams, Offer} from "@midnight/interfaces/IMidnight.sol";
import {IdLib} from "@midnight/libraries/IdLib.sol";
import {TickLib} from "@midnight/libraries/TickLib.sol";
import {DEFAULT_TICK_SPACING, WAD} from "@midnight/libraries/ConstantsLib.sol";
import {DummyRatifier} from "../../lib/midnight/test/helpers/DummyRatifier.sol";
import {Oracle} from "../../lib/midnight/test/helpers/Oracle.sol";
import {IBundler3, Call} from "@bundler3/interfaces/IBundler3.sol";
import {ErrorsLib as BundlerErrorsLib} from "@bundler3/libraries/ErrorsLib.sol";
import {IVaultV2} from "@vault-v2/interfaces/IVaultV2.sol";
import {IVaultV2Factory} from "@vault-v2/interfaces/IVaultV2Factory.sol";
import {TenorVaultRouterAdapter} from "../../src/bundler/TenorVaultRouterAdapter.sol";
import {ITenorVaultRouterAdapter, NetRateBounds} from "../../src/bundler/interfaces/ITenorVaultRouterAdapter.sol";
import {ITenorRouter} from "../../src/router/interfaces/ITenorRouter.sol";
import {ExecuteParams, FillAxis, Action, MidnightTakeData} from "../../src/router/TenorRouter.sol";
import {SellOfferClamp} from "../../src/router/clamps/SellOfferClamp.sol";
import {MockERC20} from "../helpers/mocks/MockERC20.sol";
import {Fixtures} from "../helpers/Fixtures.sol";
import {enableDefaultLltvs} from "../helpers/LltvHelper.sol";
import {LIQUIDATION_CURSOR} from "../helpers/MaxLifLib.sol";

/// @dev The MidnightAdapter functions the tests call, typed with this repo's Midnight types.
interface ITestMidnightAdapter {
    function parentVault() external view returns (address);
    function submit(bytes calldata data) external;
    function increaseMaxTtm(uint256 newMaxTtm) external;
    function increaseMaxNetSellRate(uint256 newMaxNetSellRate) external;
    function increaseShortfallAllowance(uint256 allowanceIncrease) external;
}

interface ITestMidnightAdapterFactory {
    function createMidnightAdapter(
        address parentVault,
        uint256[] calldata durations,
        address enterGateFactory,
        bytes32 preSalt
    ) external returns (address);
}

contract TenorVaultRouterAdapterTest is Fixtures {
    uint256 internal constant VAULT_ASSETS = 1_000e18;
    uint256 internal constant OFFER_UNITS = 100e18;

    Midnight internal midnight;
    IBundler3 internal bundler3;
    TenorVaultRouterAdapter internal router;
    DummyRatifier internal ratifier;
    MockERC20 internal loanToken;
    MockERC20 internal collateralToken;
    Oracle internal oracle;

    IVaultV2 internal vault;
    ITestMidnightAdapter internal adapter;

    Market internal market;
    bytes32 internal id;
    uint256 internal sellTick;
    uint256 internal buyTick;

    address internal owner = makeAddr("owner");
    address internal curator = makeAddr("curator");
    address internal allocator = makeAddr("allocator");
    address internal stranger = makeAddr("stranger");
    address internal depositor = makeAddr("depositor");
    address internal borrower = makeAddr("borrower");
    address internal borrower2 = makeAddr("borrower2");
    address internal lender = makeAddr("lender");

    function setUp() public {
        midnight = new Midnight();
        enableDefaultLltvs(midnight);
        midnight.setFeeClaimer(address(this));
        ratifier = new DummyRatifier();
        bundler3 = deployBundler3();
        router = new TenorVaultRouterAdapter(address(bundler3), address(midnight));

        loanToken = new MockERC20("Loan", "LOAN", 18);
        collateralToken = new MockERC20("Collateral", "COL", 18);
        oracle = new Oracle();

        CollateralParams[] memory collaterals = new CollateralParams[](1);
        collaterals[0] = CollateralParams({
            token: address(collateralToken),
            lltv: 0.77e18,
            liquidationCursor: LIQUIDATION_CURSOR,
            oracle: address(oracle)
        });
        market = Market({
            chainId: block.chainid,
            midnight: address(midnight),
            loanToken: address(loanToken),
            collateralParams: collaterals,
            maturity: block.timestamp + 30 days,
            rcfThreshold: 0,
            enterGate: address(0),
            liquidatorGate: address(0)
        });
        id = midnight.touchMarket(market);
        sellTick = TickLib.priceToTick(0.98e18, DEFAULT_TICK_SPACING);
        buyTick = TickLib.priceToTick(0.99e18, DEFAULT_TICK_SPACING);

        _deployVaultWithAdapter();
        _submitAndExec(abi.encodeCall(IVaultV2.setIsAllocator, (address(router), true)));

        loanToken.mint(depositor, VAULT_ASSETS);
        vm.startPrank(depositor);
        loanToken.approve(address(vault), VAULT_ASSETS);
        vault.deposit(VAULT_ASSETS, depositor);
        vm.stopPrank();

        _collateralize(borrower, 2 * OFFER_UNITS);
        _collateralize(borrower2, 2 * OFFER_UNITS);
        vm.prank(lender);
        midnight.setIsAuthorized(address(ratifier), true, lender);
        loanToken.mint(lender, 10 * OFFER_UNITS);
        vm.prank(lender);
        loanToken.approve(address(midnight), type(uint256).max);
    }

    /* SETUP HELPERS */

    function _deployVaultWithAdapter() internal {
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

        _submitAndExecAdapter(abi.encodeCall(ITestMidnightAdapter.increaseMaxTtm, (365 days)));
        _submitAndExec(abi.encodeCall(IVaultV2.addAdapter, (address(adapter))));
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

    function _relaxSaleGuardrails() internal {
        _submitAndExecAdapter(abi.encodeCall(ITestMidnightAdapter.increaseMaxNetSellRate, (type(uint64).max)));
        _submitAndExecAdapter(abi.encodeCall(ITestMidnightAdapter.increaseShortfallAllowance, (type(uint128).max)));
    }

    function _collateralize(address who, uint256 units) internal {
        uint256 collateral = units * 2;
        collateralToken.mint(who, collateral);
        vm.startPrank(who);
        midnight.setIsAuthorized(address(ratifier), true, who);
        collateralToken.approve(address(midnight), collateral);
        midnight.supplyCollateral(market, 0, collateral, who);
        vm.stopPrank();
    }

    /* OFFER AND ACTION BUILDERS */

    function _sellOffer(address maker, bytes32 group) internal view returns (Offer memory offer) {
        offer.market = market;
        offer.buy = false;
        offer.maker = maker;
        offer.start = block.timestamp;
        offer.expiry = market.maturity;
        offer.tick = sellTick;
        offer.group = group;
        offer.receiverIfMakerIsSeller = maker;
        offer.ratifier = address(ratifier);
        offer.maxUnits = uint128(OFFER_UNITS);
        offer.continuousFeeCap = type(uint256).max;
    }

    function _buyOffer(bytes32 group) internal view returns (Offer memory offer) {
        offer.market = market;
        offer.buy = true;
        offer.maker = lender;
        offer.start = block.timestamp;
        offer.expiry = market.maturity;
        offer.tick = buyTick;
        offer.group = group;
        offer.ratifier = address(ratifier);
        offer.maxUnits = uint128(10 * OFFER_UNITS);
        offer.continuousFeeCap = type(uint256).max;
    }

    function _action(Offer memory offer, bytes memory takerCallbackData) internal pure returns (Action memory a) {
        a.offer = offer;
        a.allowRevert = true;
        a.take = MidnightTakeData({
            takeUnits: type(uint128).max,
            takerCallback: address(0),
            takerCallbackData: takerCallbackData,
            receiverIfTakerIsSeller: address(0),
            ratifierData: ""
        });
    }

    /// @dev Buys fund from the vault's idle assets.
    function _buyAction(Offer memory offer) internal pure returns (Action memory) {
        return _action(offer, abi.encode(address(0), bytes("")));
    }

    function _sellAction(Offer memory offer) internal pure returns (Action memory) {
        return _action(offer, "");
    }

    function _params(uint256 maxFill, uint256 minFill) internal pure returns (ExecuteParams memory p) {
        p.fillAxis = FillAxis.UNITS;
        p.maxFill = maxFill;
        p.minFill = minFill;
        p.maxPrice = type(uint256).max;
        p.maxContinuousFee = type(uint256).max;
    }

    function _noBounds() internal pure returns (NetRateBounds memory) {
        return NetRateBounds({minNetBuyRate: 0, maxNetSellRate: type(uint256).max});
    }

    function _twoSellOffers() internal view returns (Action[] memory actions) {
        actions = new Action[](2);
        actions[0] = _buyAction(_sellOffer(borrower, bytes32(uint256(1))));
        actions[1] = _buyAction(_sellOffer(borrower2, bytes32(uint256(2))));
    }

    function _execute(address as_, ExecuteParams memory params, Action[] memory actions) internal {
        _execute(as_, params, _noBounds(), actions);
    }

    function _execute(address as_, ExecuteParams memory params, NetRateBounds memory bounds, Action[] memory actions)
        internal
    {
        Call[] memory calls = new Call[](1);
        calls[0] =
            _call(address(router), abi.encodeCall(router.vaultExecute, (address(adapter), params, bounds, actions)));
        vm.prank(as_);
        bundler3.multicall(calls);
    }

    function _credit() internal view returns (uint256 newCredit) {
        (newCredit,,) = midnight.updatePositionView(market, id, address(adapter));
    }

    function _repay(address who, uint256 units) internal {
        loanToken.mint(who, units);
        vm.startPrank(who);
        loanToken.approve(address(midnight), units);
        midnight.repay(market, units, who, address(0), "");
        vm.stopPrank();
    }

    /// @dev The vault holds 150 units of credit, 100 of them repaid by `borrower`.
    function _creditWithRepaid() internal {
        _execute(allocator, _params(150e18, 150e18), _twoSellOffers());
        _repay(borrower, OFFER_UNITS);
        _relaxSaleGuardrails();
        assertEq(midnight.withdrawable(id), OFFER_UNITS, "repaid");
    }

    function _sellIntoLender(uint256 units) internal {
        Action[] memory actions = new Action[](1);
        actions[0] = _sellAction(_buyOffer(bytes32(uint256(3))));
        _execute(allocator, _params(units, units), actions);
    }

    /* BUYS */

    function test_buyAcrossOffers() public {
        uint256 idleBefore = loanToken.balanceOf(address(vault));

        _execute(allocator, _params(150e18, 150e18), _twoSellOffers());

        assertEq(_credit(), 150e18, "adapter credit");
        assertEq(midnight.consumed(borrower, bytes32(uint256(1))), OFFER_UNITS, "first offer filled");
        assertEq(midnight.consumed(borrower2, bytes32(uint256(2))), 50e18, "second offer partly filled");
        assertLt(loanToken.balanceOf(address(vault)), idleBefore, "vault paid from idle");
        assertEq(loanToken.balanceOf(address(router)), 0, "router holds nothing");
    }

    function test_skipsRevertingOffer() public {
        Action[] memory actions = _twoSellOffers();
        actions[0].offer.maker = stranger; // No collateral: the take reverts.
        actions[0].offer.receiverIfMakerIsSeller = stranger;
        vm.prank(stranger);
        midnight.setIsAuthorized(address(ratifier), true, stranger);

        _execute(allocator, _params(OFFER_UNITS, OFFER_UNITS), actions);

        assertEq(_credit(), OFFER_UNITS, "filled from the second offer");
    }

    function test_revertsOnPriceSlippage() public {
        ExecuteParams memory params = _params(150e18, 0);
        params.maxPrice = 0.97e18;

        vm.expectPartialRevert(ITenorRouter.PriceSlippageExceeded.selector);
        _execute(allocator, params, _twoSellOffers());
    }

    function test_revertsOnInsufficientFill() public {
        vm.expectRevert(abi.encodeWithSelector(ITenorRouter.InsufficientFill.selector, 2 * OFFER_UNITS, 300e18));
        _execute(allocator, _params(300e18, 300e18), _twoSellOffers());
    }

    /* ACCESS */

    function test_revertsWhenInitiatorNotAllocator() public {
        vm.expectRevert(ITenorVaultRouterAdapter.NotAllocator.selector);
        _execute(stranger, _params(OFFER_UNITS, 0), _twoSellOffers());
    }

    function test_revertsWhenRouterNotAllocator() public {
        _submitAndExec(abi.encodeCall(IVaultV2.setIsAllocator, (address(router), false)));
        Action[] memory actions = _twoSellOffers();
        actions[0].allowRevert = false;

        vm.expectRevert(
            abi.encodeWithSelector(
                ITenorRouter.ActionFailed.selector, 0, abi.encodeWithSelector(bytes4(keccak256("NotAuthorized()")))
            )
        );
        _execute(allocator, _params(OFFER_UNITS, 0), actions);
    }

    function test_revertsWhenNotCalledByBundler3() public {
        vm.prank(allocator);
        vm.expectRevert(BundlerErrorsLib.UnauthorizedSender.selector);
        router.vaultExecute(address(adapter), _params(OFFER_UNITS, 0), _noBounds(), _twoSellOffers());
    }

    function test_executeWithoutAdapterReverts() public {
        vm.expectRevert(ITenorVaultRouterAdapter.MidnightAdapterRequired.selector);
        router.execute(_params(OFFER_UNITS, 0), _twoSellOffers());
    }

    /* UNSUPPORTED FIELDS */

    function test_revertsOnTakerCallback() public {
        Action[] memory actions = _twoSellOffers();
        actions[1].take.takerCallback = makeAddr("callback");

        vm.expectRevert(abi.encodeWithSelector(ITenorVaultRouterAdapter.UnsupportedActionField.selector, 1));
        _execute(allocator, _params(OFFER_UNITS, 0), actions);
    }

    function test_revertsOnReceiver() public {
        Action[] memory actions = _twoSellOffers();
        actions[0].take.receiverIfTakerIsSeller = stranger;

        vm.expectRevert(abi.encodeWithSelector(ITenorVaultRouterAdapter.UnsupportedActionField.selector, 0));
        _execute(allocator, _params(OFFER_UNITS, 0), actions);
    }

    function test_revertsOnFeeAdjuster() public {
        Action[] memory actions = _twoSellOffers();
        actions[0].feeAdjuster = makeAddr("feeAdjuster");

        vm.expectRevert(abi.encodeWithSelector(ITenorVaultRouterAdapter.UnsupportedActionField.selector, 0));
        _execute(allocator, _params(OFFER_UNITS, 0), actions);
    }

    /* SELLS AND SENTINELS */

    function test_sellSentinelClosesCredit() public {
        _execute(allocator, _params(150e18, 150e18), _twoSellOffers());
        _relaxSaleGuardrails();
        uint256 idleBefore = loanToken.balanceOf(address(vault));

        Action[] memory actions = new Action[](1);
        actions[0] = _sellAction(_buyOffer(bytes32(uint256(3))));
        _execute(allocator, _params(type(uint256).max, type(uint256).max), actions);

        assertEq(_credit(), 0, "credit closed");
        assertGt(loanToken.balanceOf(address(vault)), idleBefore, "proceeds back in the vault");
    }

    function test_assetsSentinelNotSupported() public {
        ExecuteParams memory params = _params(type(uint256).max, 0);
        params.fillAxis = FillAxis.ASSETS;

        vm.expectPartialRevert(ITenorVaultRouterAdapter.SentinelNotSupported.selector);
        _execute(allocator, params, _twoSellOffers());
    }

    function test_buySentinelNotSupported() public {
        vm.expectPartialRevert(ITenorVaultRouterAdapter.SentinelNotSupported.selector);
        _execute(allocator, _params(type(uint256).max, 0), _twoSellOffers());
    }

    /* CLAMPS */

    /// @dev `borrower`'s collateral falls in price after the quote: its offer now backs about 40 of its 100 units.
    function _borrowerHealthDrops() internal returns (Action[] memory actions) {
        _collateralize(borrower2, 10_000e18);
        oracle.setPrice(0.13e36);
        actions = _twoSellOffers();
        actions[0].clamp = address(new SellOfferClamp(midnight));
        actions[0].clampData = abi.encode(SellOfferClamp.SellOfferClampData({marketId: id, taker: address(adapter)}));
    }

    function test_clampSizesTheTakeToTheMakersHealth() public {
        Action[] memory actions = _borrowerHealthDrops();

        _execute(allocator, _params(150e18, 130e18), actions);

        uint256 fromBorrower = midnight.consumed(borrower, bytes32(uint256(1)));
        assertApproxEqRel(fromBorrower, 40e18, 0.01e18, "clamped to the borrower's health");
        assertEq(midnight.consumed(borrower2, bytes32(uint256(2))), OFFER_UNITS, "rest from the second offer");
        assertEq(_credit(), fromBorrower + OFFER_UNITS, "adapter credit");
    }

    function test_withoutClampTheOfferIsSkippedWhole() public {
        Action[] memory actions = _borrowerHealthDrops();
        actions[0].clamp = address(0);

        vm.expectPartialRevert(ITenorRouter.InsufficientFill.selector);
        _execute(allocator, _params(150e18, 130e18), actions);
    }

    /* NET RATE BOUNDS */

    function _apr(uint256 aprWad) internal pure returns (uint256) {
        return aprWad / 365 days;
    }

    function _buyBounds(uint256 minAprWad) internal pure returns (NetRateBounds memory b) {
        b = _noBounds();
        b.minNetBuyRate = _apr(minAprWad);
    }

    function _sellBounds(uint256 maxAprWad) internal pure returns (NetRateBounds memory b) {
        b = _noBounds();
        b.maxNetSellRate = _apr(maxAprWad);
    }

    /// @dev Sell offers at 0.98 over 30 days: about 24.8% APR before fees.
    function test_buyAboveMinNetRate() public {
        _execute(allocator, _params(150e18, 150e18), _buyBounds(0.2e18), _twoSellOffers());
        assertEq(_credit(), 150e18, "bought");
    }

    function test_buyBelowMinNetRateReverts() public {
        vm.expectPartialRevert(ITenorVaultRouterAdapter.NetRateOutOfBounds.selector);
        _execute(allocator, _params(150e18, 150e18), _buyBounds(0.3e18), _twoSellOffers());
    }

    /// @dev The lender's buy offer at 0.99 with about 30 days left: about 12.3% APR before fees.
    function test_sellBelowMaxNetRate() public {
        _execute(allocator, _params(150e18, 150e18), _twoSellOffers());
        _relaxSaleGuardrails();
        Action[] memory actions = new Action[](1);
        actions[0] = _sellAction(_buyOffer(bytes32(uint256(3))));

        _execute(allocator, _params(150e18, 150e18), _sellBounds(0.15e18), actions);
        assertEq(_credit(), 0, "sold");
    }

    function test_sellAboveMaxNetRateReverts() public {
        _execute(allocator, _params(150e18, 150e18), _twoSellOffers());
        _relaxSaleGuardrails();
        Action[] memory actions = new Action[](1);
        actions[0] = _sellAction(_buyOffer(bytes32(uint256(3))));

        vm.expectPartialRevert(ITenorVaultRouterAdapter.NetRateOutOfBounds.selector);
        _execute(allocator, _params(150e18, 150e18), _sellBounds(0.1e18), actions);
    }

    function test_parWithdrawalPassesZeroSellRate() public {
        _creditWithRepaid();
        Action[] memory actions = new Action[](1);
        actions[0] = _sellAction(_buyOffer(bytes32(uint256(3))));

        _execute(allocator, _params(80e18, 80e18), _sellBounds(0), actions);
        assertEq(_credit(), 70e18, "withdrawn at par under a zero sell rate");
    }

    uint256 internal constant BLENDED_APR_BELOW = 0.04e18;
    uint256 internal constant BLENDED_APR_ABOVE = 0.0415e18;

    /// @dev 100 withdrawn at par, 50 sold at about 12.3% APR: about 4.07% APR on the 150.
    function test_netRateBoundsTheBlendedSale() public {
        _creditWithRepaid();
        Action[] memory actions = new Action[](1);
        actions[0] = _sellAction(_buyOffer(bytes32(uint256(3))));

        uint256 snap = vm.snapshotState();
        vm.expectPartialRevert(ITenorVaultRouterAdapter.NetRateOutOfBounds.selector);
        _execute(allocator, _params(150e18, 150e18), _sellBounds(BLENDED_APR_BELOW), actions);

        vm.revertToState(snap);
        _execute(allocator, _params(150e18, 150e18), _sellBounds(BLENDED_APR_ABOVE), actions);
        assertEq(_credit(), 0, "withdrawn and sold");
        assertEq(midnight.consumed(lender, bytes32(uint256(3))), 50e18, "50 sold");
    }

    /// @dev `lender` buys credit from `borrower2` and withdraws the market's repaid assets with it.
    function _drainWithdrawable(uint256 units) internal {
        Offer memory offer = _buyOffer(bytes32(uint256(9)));
        vm.prank(borrower2);
        midnight.take(offer, "", units, borrower2, borrower2, address(0), "");
        vm.prank(lender);
        midnight.withdraw(market, units, lender, lender);
    }

    function test_netRateCatchesDrainedWithdrawable() public {
        _creditWithRepaid();
        _collateralize(borrower2, 2 * OFFER_UNITS);
        _drainWithdrawable(OFFER_UNITS);
        Action[] memory actions = new Action[](1);
        actions[0] = _sellAction(_buyOffer(bytes32(uint256(3))));

        vm.expectPartialRevert(ITenorVaultRouterAdapter.NetRateOutOfBounds.selector);
        _execute(allocator, _params(150e18, 150e18), _sellBounds(BLENDED_APR_ABOVE), actions);
    }

    uint256 internal constant BLENDED_PRICE_BELOW = 0.996e18;

    function test_minPriceCoversParWithdrawal() public {
        _creditWithRepaid();
        Action[] memory actions = new Action[](1);
        actions[0] = _sellAction(_buyOffer(bytes32(uint256(3))));
        ExecuteParams memory params = _params(150e18, 150e18);
        params.minPrice = BLENDED_PRICE_BELOW;

        uint256 snap = vm.snapshotState();
        _execute(allocator, params, actions);
        assertEq(_credit(), 0, "0.99 sale passes a blended 0.996 floor");

        vm.revertToState(snap);
        _collateralize(borrower2, 2 * OFFER_UNITS);
        _drainWithdrawable(OFFER_UNITS);
        vm.expectPartialRevert(ITenorRouter.PriceSlippageExceeded.selector);
        _execute(allocator, params, actions);
    }

    /* PAR WITHDRAWAL */

    function test_sellWithdrawsRepaidCreditAtParFirst() public {
        _creditWithRepaid();
        uint256 idleBefore = loanToken.balanceOf(address(vault));

        vm.expectEmit(address(router));
        emit ITenorVaultRouterAdapter.WithdrawnAtPar(address(adapter), id, OFFER_UNITS);
        _sellIntoLender(150e18);

        assertEq(_credit(), 0, "credit closed");
        assertEq(midnight.consumed(lender, bytes32(uint256(3))), 50e18, "only the rest sold to the offer");
        assertGt(loanToken.balanceOf(address(vault)), idleBefore + OFFER_UNITS, "par withdrawal plus proceeds");
    }

    function test_parWithdrawalCoversTheWholeSell() public {
        _creditWithRepaid();
        uint256 idleBefore = loanToken.balanceOf(address(vault));

        _sellIntoLender(80e18);

        assertEq(_credit(), 70e18, "credit left");
        assertEq(midnight.consumed(lender, bytes32(uint256(3))), 0, "no offer taken");
        assertEq(loanToken.balanceOf(address(vault)), idleBefore + 80e18, "withdrawn at par");
    }

    function test_buyDoesNotWithdraw() public {
        _creditWithRepaid();

        Action[] memory actions = new Action[](1);
        actions[0] = _buyAction(_sellOffer(borrower2, bytes32(uint256(4))));
        _execute(allocator, _params(10e18, 10e18), actions);

        assertEq(midnight.withdrawable(id), OFFER_UNITS, "repaid credit untouched");
    }

    /* CONSUME */

    function test_consumeCountsParWithdrawal() public {
        _creditWithRepaid();
        bytes32 group = keccak256("vault-resell");
        Action[] memory actions = new Action[](1);
        actions[0] = _sellAction(_buyOffer(bytes32(uint256(3))));
        Call[] memory calls = new Call[](1);
        calls[0] = _call(
            address(router),
            abi.encodeCall(
                router.vaultExecuteAndConsume,
                (address(adapter), _params(150e18, 150e18), _noBounds(), actions, group, type(uint128).max)
            )
        );
        vm.prank(allocator);
        bundler3.multicall(calls);

        assertEq(midnight.consumed(address(adapter), group), 150e18, "withdrawn and sold units consumed");
    }

    function test_vaultExecuteAndConsume() public {
        bytes32 group = keccak256("vault-limit");
        Call[] memory calls = new Call[](1);
        calls[0] = _call(
            address(router),
            abi.encodeCall(
                router.vaultExecuteAndConsume,
                (address(adapter), _params(150e18, 150e18), _noBounds(), _twoSellOffers(), group, type(uint128).max)
            )
        );
        vm.prank(allocator);
        bundler3.multicall(calls);

        assertEq(midnight.consumed(address(adapter), group), 150e18, "consumed on the adapter");
    }

    function test_vaultExecuteAndConsumeCap() public {
        Call[] memory calls = new Call[](1);
        calls[0] = _call(
            address(router),
            abi.encodeCall(
                router.vaultExecuteAndConsume,
                (
                    address(adapter),
                    _params(150e18, 150e18),
                    _noBounds(),
                    _twoSellOffers(),
                    keccak256("vault-limit"),
                    100e18
                )
            )
        );
        vm.prank(allocator);
        vm.expectRevert(abi.encodeWithSelector(ITenorVaultRouterAdapter.ConsumedCapExceeded.selector, 150e18, 100e18));
        bundler3.multicall(calls);
    }
}
