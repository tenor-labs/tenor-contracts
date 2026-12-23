// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {IBundler3, Call} from "@bundler3/interfaces/IBundler3.sol";
import {ErrorsLib as BundlerErrorsLib} from "@bundler3/libraries/ErrorsLib.sol";
import {Offer} from "@midnight/interfaces/IMidnight.sol";
import {MAX_TICK, TickLib} from "@midnight/libraries/TickLib.sol";
import {UtilsLib} from "@midnight/libraries/UtilsLib.sol";
import {DEFAULT_TICK_SPACING, WAD} from "@midnight/libraries/ConstantsLib.sol";
import {TenorAdapterV2} from "../../src/bundler/TenorAdapterV2.sol";
import {ITenorRouter} from "../../src/router/interfaces/ITenorRouter.sol";
import {ExecuteParams, Action, FillAxis} from "../../src/router/TenorRouter.sol";
import {Fixtures} from "../helpers/Fixtures.sol";
import {MidnightWithdrawableTestBase} from "../helpers/MidnightWithdrawableTestBase.sol";

/// @dev `borrower` owes 900 units in a market with max fees. Two lend exits at 0.96 offer 100 and 500 units; the other
/// 300 can only be repaid at par.
contract ExecuteWithParFillTest is MidnightWithdrawableTestBase, Fixtures {
    uint256 internal constant DEBT = 900e18;
    uint256 internal constant OFFER_1 = 100e18;
    uint256 internal constant OFFER_2 = 500e18;
    uint256 internal constant OFFERED = OFFER_1 + OFFER_2;

    IBundler3 internal bundler3;
    TenorAdapterV2 internal adapter;
    address internal maker1 = makeAddr("maker1");
    address internal maker2 = makeAddr("maker2");
    uint256 internal tick;

    function setUp() public override {
        super.setUp();
        bundler3 = deployBundler3();
        adapter = new TenorAdapterV2(address(bundler3), address(midnight), makeAddr("ratifier"));
        tick = TickLib.priceToTick(0.96e18, DEFAULT_TICK_SPACING);

        _take(_offer(market), DEBT, borrower);
        vm.prank(borrower);
        midnight.setIsAuthorized(address(adapter), true, borrower);
        _setupMaker(maker1);
        _setupMaker(maker2);
        loanToken.mint(address(adapter), 2 * DEBT);
    }

    function _setupMaker(address maker) internal {
        _supplyCollateral(market, maker, COLLATERAL);
        vm.prank(maker);
        midnight.setIsAuthorized(address(acceptAllRatifier), true, maker);
    }

    function _sellAction(address maker, uint256 units) internal view returns (Action memory a) {
        a = _routerAction(units, address(0));
        a.allowRevert = true;
        a.clamp = address(0);
        a.offer.buy = false;
        a.offer.maker = maker;
        a.offer.tick = tick;
        a.offer.callback = address(0);
        a.offer.ratifier = address(acceptAllRatifier);
        a.offer.receiverIfMakerIsSeller = maker;
        a.offer.maxUnits = uint128(units);
    }

    function _actions() internal view returns (Action[] memory actions) {
        actions = new Action[](2);
        actions[0] = _sellAction(maker1, OFFER_1);
        actions[1] = _sellAction(maker2, OFFER_2);
    }

    function _params(FillAxis axis, uint256 maxFill, uint256 minFill, uint256 maxPrice)
        internal
        pure
        returns (ExecuteParams memory p)
    {
        p.fillAxis = axis;
        p.maxFill = maxFill;
        p.minFill = minFill;
        p.maxPrice = maxPrice;
        p.maxContinuousFee = type(uint256).max;
    }

    function _cancel(address maker) internal {
        vm.prank(maker);
        midnight.setConsumed(bytes32(0), type(uint128).max, maker);
    }

    function _execute(ExecuteParams memory params, Action[] memory actions) internal {
        _execute(borrower, params, actions, address(0));
    }

    function _execute(address as_, ExecuteParams memory params, Action[] memory actions, address parReceiver) internal {
        Call[] memory calls = new Call[](1);
        calls[0] = _call(address(adapter), abi.encodeCall(adapter.executeWithParFill, (params, actions, parReceiver)));
        vm.prank(as_);
        bundler3.multicall(calls);
    }

    function _cost(uint256 units) internal view returns (uint256) {
        uint256 fee = midnight.settlementFee(marketId, market.maturity - block.timestamp);
        return UtilsLib.mulDivUp(units, TickLib.tickToPrice(tick) + fee, WAD);
    }

    /// @dev Assets per unit of the whole repayment as quoted, plus 10 bps.
    function _blendedMaxPrice() internal view returns (uint256) {
        uint256 quote = _cost(OFFER_1) + _cost(OFFER_2) + DEBT - OFFERED;
        return quote * WAD / DEBT * 10_010 / 10_000;
    }

    function _debt() internal view returns (uint256) {
        return midnight.debt(marketId, borrower);
    }

    /* FULL REPAY */

    function test_fullRepayClosesTheDebtAndPaysNoFeeOnPar() public {
        uint256 balanceBefore = loanToken.balanceOf(address(adapter));
        uint256 paid = _cost(OFFER_1) + _cost(OFFER_2) + DEBT - OFFERED;
        ExecuteParams memory params = _params(FillAxis.UNITS, type(uint256).max, type(uint256).max, _blendedMaxPrice());

        vm.expectEmit(address(adapter));
        emit ITenorRouter.BatchExecuted(
            borrower, address(bundler3), params, 2, paid, _proceeds(OFFER_1) + _proceeds(OFFER_2), DEBT
        );
        _execute(params, _actions());

        assertEq(_debt(), 0, "debt closed");
        assertEq(balanceBefore - loanToken.balanceOf(address(adapter)), paid, "par units cost one asset each");
    }

    function _proceeds(uint256 units) internal view returns (uint256) {
        return UtilsLib.mulDivUp(units, TickLib.tickToPrice(tick), WAD);
    }

    function test_fullRepayRevertsWhenAnOfferIsGone() public {
        ExecuteParams memory params = _params(FillAxis.UNITS, type(uint256).max, type(uint256).max, _blendedMaxPrice());
        _cancel(maker2);
        vm.expectPartialRevert(ITenorRouter.PriceSlippageExceeded.selector);
        _execute(params, _actions());
    }

    function test_fullRepayRevertsWhenAllOffersAreGone() public {
        ExecuteParams memory params = _params(FillAxis.UNITS, type(uint256).max, type(uint256).max, _blendedMaxPrice());
        _cancel(maker1);
        _cancel(maker2);
        vm.expectRevert(abi.encodeWithSelector(ITenorRouter.PriceSlippageExceeded.selector, WAD, 0, params.maxPrice));
        _execute(params, _actions());
    }

    function test_parOnlyWhenTheBoundAllowsPar() public {
        _cancel(maker1);
        _cancel(maker2);
        _execute(_params(FillAxis.UNITS, type(uint256).max, type(uint256).max, WAD), _actions());
        assertEq(_debt(), 0, "repaid at par");
    }

    function test_revertsWhenTheBalanceDoesNotCoverTheRepay() public {
        uint256 excess = loanToken.balanceOf(address(adapter)) - _cost(OFFERED) - 1e18;
        vm.prank(address(adapter));
        loanToken.transfer(address(1), excess);
        vm.expectRevert();
        _execute(_params(FillAxis.UNITS, type(uint256).max, 0, type(uint256).max), _actions());
    }

    /* PARTIAL REPAY */

    function test_partialRepaySpendsTheBudget() public {
        uint256 budget = _cost(OFFER_1) + _cost(OFFER_2) + 200e18;
        uint256 balanceBefore = loanToken.balanceOf(address(adapter));
        _execute(_params(FillAxis.ASSETS, budget, budget, WAD), _actions());

        assertEq(balanceBefore - loanToken.balanceOf(address(adapter)), budget, "budget spent");
        assertEq(_debt(), DEBT - OFFERED - 200e18, "offers then par");
    }

    function test_partialRepayRevertsWhenAnOfferIsGone() public {
        uint256 budget = _cost(OFFER_1) + _cost(OFFER_2) + 200e18;
        uint256 maxPrice = budget * WAD / (OFFERED + 200e18) * 10_010 / 10_000;
        _cancel(maker2);
        vm.expectPartialRevert(ITenorRouter.PriceSlippageExceeded.selector);
        _execute(_params(FillAxis.ASSETS, budget, 0, maxPrice), _actions());
    }

    function test_noParRepayWhenOffersFillTheBatch() public {
        _execute(_params(FillAxis.UNITS, OFFERED, OFFERED, 0.97e18), _actions());
        assertEq(_debt(), DEBT - OFFERED, "offers only");
    }

    function test_parRepayIsCappedByTheDebt() public {
        _execute(_params(FillAxis.UNITS, 2 * DEBT, DEBT, type(uint256).max), _actions());
        assertEq(_debt(), 0, "closed, not overpaid");
    }

    function testFuzz_fillNeverExceedsMaxFill(uint256 maxFill, bool units, bool cancel1, bool cancel2) public {
        maxFill = bound(maxFill, 1, 2 * DEBT);
        if (cancel1) _cancel(maker1);
        if (cancel2) _cancel(maker2);
        uint256 balanceBefore = loanToken.balanceOf(address(adapter));
        _execute(_params(units ? FillAxis.UNITS : FillAxis.ASSETS, maxFill, 0, type(uint256).max), _actions());

        uint256 spent = balanceBefore - loanToken.balanceOf(address(adapter));
        uint256 closed = DEBT - _debt();
        assertLe(units ? closed : spent, maxFill, "max fill");
        assertTrue((units ? closed : spent) == maxFill || _debt() == 0, "fills the rest at par");
    }

    /* RESELL */

    address internal parReceiver = makeAddr("parReceiver");

    /// @dev `lender` holds about 1000 credit and the market has 100 withdrawable. maker1 bids 0.96 for the rest.
    function _resell(uint256 units, uint256 minPrice) internal {
        _resell(units, units, minPrice);
    }

    function _resell(uint256 units, uint256 minFill, uint256 minPrice) internal {
        loanToken.mint(maker1, 2 * LENDER_CREDIT);
        vm.prank(maker1);
        loanToken.approve(address(midnight), type(uint256).max);
        vm.prank(lender);
        midnight.setIsAuthorized(address(adapter), true, lender);

        Action[] memory actions = new Action[](1);
        actions[0] = _sellAction(maker1, units);
        actions[0].offer.buy = true;
        actions[0].offer.receiverIfMakerIsSeller = address(0);
        actions[0].offer.maxUnits = type(uint128).max;
        actions[0].take.receiverIfTakerIsSeller = lender;

        ExecuteParams memory params = _params(FillAxis.UNITS, units, minFill, type(uint256).max);
        params.minPrice = minPrice;
        _execute(lender, params, actions, parReceiver);
    }

    function _lenderCredit() internal view returns (uint256 credit) {
        (credit,,) = midnight.updatePositionView(market, marketId, lender);
    }

    /// @dev 100 at par and 100 at about 0.96.
    uint256 internal constant RESELL_MIN_PRICE = 0.979e18;

    function test_resellWithdrawsAtParFirstWithoutFee() public {
        assertEq(midnight.withdrawable(marketId), 100e18, "withdrawable");
        uint256 creditBefore = _lenderCredit();

        _resell(200e18, RESELL_MIN_PRICE);

        assertEq(loanToken.balanceOf(parReceiver), 100e18, "one asset per unit");
        assertEq(midnight.withdrawable(marketId), 0, "withdrawn");
        assertEq(midnight.consumed(maker1, bytes32(0)), 100e18, "rest sold");
        assertEq(_lenderCredit(), creditBefore - 200e18, "credit closed");
    }

    function test_resellWithinWithdrawableTakesNoOffer() public {
        _resell(60e18, WAD);
        assertEq(loanToken.balanceOf(parReceiver), 60e18, "withdrawn at par");
        assertEq(midnight.consumed(maker1, bytes32(0)), 0, "no offer taken");
    }

    function test_resellRevertsWhenWithdrawableIsDrained() public {
        _take(_offer(market), 100e18, tempBorrower);
        vm.expectPartialRevert(ITenorRouter.PriceSlippageExceeded.selector);
        this.resell(200e18, RESELL_MIN_PRICE);
    }

    function resell(uint256 units, uint256 minPrice) external {
        _resell(units, minPrice);
    }

    function test_withdrawsAtParAfterMaturity() public {
        vm.warp(market.maturity + 1);
        _resell(60e18, WAD);
        assertEq(loanToken.balanceOf(parReceiver), 60e18, "withdrawn at par");
    }

    /// @dev 10 of credit left against a 20 sale: the rest would open debt the lender has no collateral for, so the
    /// offer is skipped.
    function test_parWithdrawalIsCappedByTheCredit() public {
        uint256 credit = _lenderCredit();
        loanToken.mint(borrower, DEBT);
        vm.startPrank(borrower);
        loanToken.approve(address(midnight), DEBT);
        midnight.repay(market, DEBT, borrower, address(0), "");
        vm.stopPrank();
        vm.prank(lender);
        midnight.withdraw(market, credit - 10e18, lender, lender);

        _setupLenderWithCredit(market, makeAddr("otherLender"), 100e18);

        _resell(20e18, 10e18, WAD);
        assertEq(loanToken.balanceOf(parReceiver), 10e18, "credit withdrawn");
        assertEq(_lenderCredit(), 0, "closed");
        assertEq(midnight.debt(marketId, lender), 0, "no debt opened");
    }

    /* SCOPE */

    function test_executeDoesNotFillAtPar() public {
        Call[] memory calls = new Call[](1);
        calls[0] = _call(
            address(adapter),
            abi.encodeCall(adapter.execute, (_params(FillAxis.UNITS, DEBT, 0, type(uint256).max), _actions()))
        );
        vm.prank(borrower);
        bundler3.multicall(calls);
        assertEq(_debt(), DEBT - OFFERED, "takes only");
    }

    function test_onlyBundler3() public {
        vm.expectRevert(BundlerErrorsLib.UnauthorizedSender.selector);
        adapter.executeWithParFill(_params(FillAxis.UNITS, DEBT, 0, type(uint256).max), _actions(), address(0));
    }
}
