// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {Test} from "forge-std/Test.sol";
import {Midnight} from "@midnight/Midnight.sol";
import {IMidnight, Market, CollateralParams, Offer} from "@midnight/interfaces/IMidnight.sol";
import {TickLib} from "@midnight/libraries/TickLib.sol";
import {DEFAULT_TICK_SPACING, MAX_CONTINUOUS_FEE} from "@midnight/libraries/ConstantsLib.sol";
import {DummyRatifier} from "../../lib/midnight/test/helpers/DummyRatifier.sol";
import {Oracle} from "../../lib/midnight/test/helpers/Oracle.sol";
import {NetRateLib, PositionSnapshot} from "../../src/libraries/NetRateLib.sol";
import {MockERC20} from "../helpers/mocks/MockERC20.sol";
import {enableDefaultLltvs} from "../helpers/LltvHelper.sol";
import {LIQUIDATION_CURSOR} from "../helpers/MaxLifLib.sol";

/// @notice NetRateLib's net units against what Midnight.take books, over batches of several takes.
contract NetRateLibTest is Test {
    Midnight internal midnight;
    DummyRatifier internal ratifier;
    MockERC20 internal loanToken;
    MockERC20 internal collateralToken;
    Market internal market;
    bytes32 internal id;

    address internal taker = makeAddr("taker");
    address internal borrower = makeAddr("borrower");
    address internal lender = makeAddr("lender");

    function setUp() public {
        midnight = new Midnight();
        enableDefaultLltvs(midnight);
        midnight.setFeeClaimer(address(this));
        midnight.setFeeSetter(address(this));
        ratifier = new DummyRatifier();
        loanToken = new MockERC20("Loan", "LOAN", 18);
        collateralToken = new MockERC20("Collateral", "COL", 18);
    }

    function _createMarket(uint256 continuousFee) internal {
        midnight.setDefaultContinuousFee(address(loanToken), continuousFee);
        CollateralParams[] memory collaterals = new CollateralParams[](1);
        collaterals[0] = CollateralParams({
            token: address(collateralToken),
            lltv: 0.77e18,
            liquidationCursor: LIQUIDATION_CURSOR,
            oracle: address(new Oracle())
        });
        market = Market({
            chainId: block.chainid,
            midnight: address(midnight),
            loanToken: address(loanToken),
            collateralParams: collaterals,
            maturity: block.timestamp + 365 days,
            rcfThreshold: 0,
            enterGate: address(0),
            liquidatorGate: address(0)
        });
        id = midnight.touchMarket(market);

        collateralToken.mint(borrower, 1e30);
        loanToken.mint(taker, 1e30);
        loanToken.mint(lender, 1e30);
        vm.startPrank(borrower);
        midnight.setIsAuthorized(address(ratifier), true, borrower);
        collateralToken.approve(address(midnight), type(uint256).max);
        midnight.supplyCollateral(market, 0, 1e30, borrower);
        vm.stopPrank();
        vm.startPrank(lender);
        midnight.setIsAuthorized(address(ratifier), true, lender);
        loanToken.approve(address(midnight), type(uint256).max);
        vm.stopPrank();
        vm.prank(taker);
        loanToken.approve(address(midnight), type(uint256).max);
    }

    function _offer(bool buy, address maker, uint256 price) internal view returns (Offer memory offer) {
        offer.market = market;
        offer.buy = buy;
        offer.maker = maker;
        offer.start = block.timestamp;
        offer.expiry = market.maturity;
        offer.tick = TickLib.priceToTick(price, DEFAULT_TICK_SPACING);
        offer.group = keccak256(abi.encode(buy, maker));
        offer.receiverIfMakerIsSeller = buy ? address(0) : maker;
        offer.ratifier = address(ratifier);
        offer.maxUnits = type(uint128).max;
        offer.continuousFeeCap = type(uint256).max;
    }

    function _netCredit() internal view returns (uint256) {
        (uint128 credit, uint128 pendingFee,) = midnight.updatePositionView(market, id, taker);
        return credit - pendingFee;
    }

    /// @dev Takes `units` of `offer` as `taker` in `parts` takes.
    function _takeInParts(Offer memory offer, uint256 units, uint256 parts) internal {
        uint256 part = units / parts;
        for (uint256 i; i < parts; i++) {
            uint256 u = i == parts - 1 ? units - part * (parts - 1) : part;
            vm.prank(taker);
            midnight.take(offer, "", u, taker, offer.buy ? taker : address(0), address(0), "");
        }
    }

    function testFuzz_netUnitsBoughtNeverAboveMidnight(uint256 fee, uint256 units, uint256 parts) public {
        fee = bound(fee, 0, MAX_CONTINUOUS_FEE);
        units = bound(units, 1e6, 1e24);
        parts = bound(parts, 1, 5);
        _createMarket(fee);

        PositionSnapshot memory before = NetRateLib.snapshot(IMidnight(address(midnight)), market, id, taker);
        uint256 netBefore = _netCredit();
        _takeInParts(_offer(false, borrower, 0.95e18), units, parts);
        uint256 booked = _netCredit() - netBefore;

        uint256 computed =
            NetRateLib.netUnitsBought(before, units, midnight.continuousFee(id), market.maturity - block.timestamp);
        assertLe(computed, booked, "never looser than Midnight");
        assertLe(booked - computed, parts, "at most a unit per take");
    }

    function testFuzz_netUnitsSoldNeverBelowMidnight(
        uint256 fee,
        uint256 held,
        uint256 sold,
        uint256 parts,
        uint256 elapsed
    ) public {
        fee = bound(fee, 1, MAX_CONTINUOUS_FEE);
        held = bound(held, 1e6, 1e24);
        parts = bound(parts, 1, 5);
        elapsed = bound(elapsed, 0, 300 days);
        _createMarket(fee);
        _takeInParts(_offer(false, borrower, 0.95e18), held, 1);
        skip(elapsed);
        (uint128 creditNow,,) = midnight.updatePositionView(market, id, taker);
        sold = bound(sold, 1, creditNow);

        PositionSnapshot memory before = NetRateLib.snapshot(IMidnight(address(midnight)), market, id, taker);
        uint256 netBefore = _netCredit();
        _takeInParts(_offer(true, lender, 0.97e18), sold, parts);
        uint256 booked = netBefore - _netCredit();

        uint256 computed = NetRateLib.netUnitsSold(before, sold);
        assertGe(computed, booked, "never looser than Midnight");
        assertLe(computed - booked, parts, "at most a unit per take");
    }

    function test_netUnitsBoughtChargesOnlyTheCreditPart() public pure {
        PositionSnapshot memory s = PositionSnapshot({credit: 0, pendingFee: 0, debt: 30e18});
        // 100 units repay 30 of debt; the fee applies to the 70 of new credit only.
        assertEq(NetRateLib.netUnitsBought(s, 100e18, 1e9, 1e8), 100e18 - 70e18 * 1e9 * 1e8 / 1e18);
    }

    function test_netUnitsSoldBeyondCreditIsDebt() public pure {
        PositionSnapshot memory s = PositionSnapshot({credit: 50e18, pendingFee: 5e18, debt: 0});
        // 50 units of credit release 5 of pending fee; the other 30 units become debt.
        assertEq(NetRateLib.netUnitsSold(s, 80e18), 75e18);
    }

    function test_disabledBoundsAlwaysPass() public pure {
        assertTrue(NetRateLib.buyWithin(0, 1e18, 0, 365 days));
        assertTrue(NetRateLib.sellWithin(1e18, 0, type(uint256).max, 365 days));
    }

    function test_boundsAtTheEdge() public pure {
        // 100 units for 95 assets over a year: (100 - 95) / 95 = 5.263...% simple.
        uint256 rate = uint256(5e18) / 95 / 365 days;
        assertTrue(NetRateLib.buyWithin(100e18, 95e18, rate, 365 days));
        assertFalse(NetRateLib.buyWithin(100e18, 95e18, rate + 1e6, 365 days));
        assertTrue(NetRateLib.sellWithin(100e18, 95e18, rate + 1e6, 365 days));
        assertFalse(NetRateLib.sellWithin(100e18, 95e18, rate - 1e6, 365 days));
    }
}
