// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {PrecompileLib} from "../../../src/PrecompileLib.sol";
import {CoreWriterLib} from "../../../src/CoreWriterLib.sol";
import {HLConstants} from "../../../src/common/HLConstants.sol";
import {BaseSimulatorTest} from "../../BaseSimulatorTest.sol";
import {CoreSimulatorLib} from "../../simulation/CoreSimulatorLib.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

/**
 * @title VHCPlacementLockTest
 * @notice Opt-in placement lock: real HyperCore locks `qty*limitPx` (+ taker headroom) at order
 *         placement and REJECTS the order if the available balance can't cover it — the order is
 *         never placed. Default-off; a scenario opts in to prove whether Endix's reserve can fund a
 *         BUY leg's placement (GAP-16 / contracts #434).
 *
 * Intent: with the lock on, an under-funded BUY (or SELL) settles as a zero-delta REJECT with reason
 * INSUFFICIENT_BALANCE; a funded order fills. With the lock off (default), an under-funded order is
 * NOT cleanly rejected (the existing fill-revert path), so no REJECTED outcome is recorded.
 */
contract VHCPlacementLockTest is BaseSimulatorTest {
    using SafeCast for uint256;

    uint32 internal constant SPOT_INDEX = 1;
    uint64 internal constant BASE_TOKEN = 1; // szDecimals 2
    uint64 internal constant QUOTE_TOKEN = 0;

    uint64 internal constant PRICE_100 = 100e8;
    uint8 internal constant REJECTED = 5; // BridgeActionStatus.REJECTED
    uint8 internal constant FILLED = 1; // BridgeActionStatus.FILLED
    uint8 internal constant NONE = 0; // BridgeActionStatus.NONE
    uint8 internal constant REASON_INSUFFICIENT = 5; // BridgeReasonCode.INSUFFICIENT_BALANCE

    uint64 internal constant SZ = 20_000_000; // 2e7; notional @100 = $20

    address internal alice = makeAddr("alice");

    function setUp() public override {
        super.setUp();
        _registerSpotMarket();
        CoreSimulatorLib.forceAccountActivation(alice);
        CoreSimulatorLib.setSpotMakerFee(0); // isolate the lock from fee headroom in these cases
        CoreSimulatorLib.setSpotPx(SPOT_INDEX, PRICE_100 / uint64(10) ** 2);
    }

    /// @notice A BUY whose cost exceeds available quote is rejected at placement (not filled).
    /// @dev catches: removing the `total - held < lock` BUY fund-check in `HyperCore.reserveOnProcess`
    ///      — the under-funded BUY would reserve and fill instead of settling REJECTED/INSUFFICIENT_BALANCE.
    function test_placementLock_insufficientQuote_buyRejected() public {
        CoreSimulatorLib.setPlacementLockEnabled(true);
        CoreSimulatorLib.forceSpotBalance(alice, QUOTE_TOKEN, 5e8); // $5 available; order costs $20
        CoreSimulatorLib.forceSpotBalance(alice, BASE_TOKEN, 0);

        _placeIocBuy(PRICE_100, SZ, 1);
        CoreSimulatorLib.nextBlock();

        assertEq(PrecompileLib.spotBalance(alice, BASE_TOKEN).total, 0, "under-funded BUY must not fill");
        (uint8 status, uint8 reason,,,) = hyperCore.getOrderOutcome(1);
        assertEq(status, REJECTED, "must settle REJECTED");
        assertEq(reason, REASON_INSUFFICIENT, "reason must be INSUFFICIENT_BALANCE");
    }

    /// @notice A funded BUY fills normally with the lock on.
    /// @dev catches: making `HyperCore.reserveOnProcess` return false (underfunded) for a funded BUY —
    ///      a fully funded BUY would wrongly settle REJECTED instead of FILLED.
    function test_placementLock_sufficientQuote_buyFills() public {
        CoreSimulatorLib.setPlacementLockEnabled(true);
        CoreSimulatorLib.forceSpotBalance(alice, QUOTE_TOKEN, 1_000_000e8);
        CoreSimulatorLib.forceSpotBalance(alice, BASE_TOKEN, 0);

        _placeIocBuy(PRICE_100, SZ, 2);
        CoreSimulatorLib.nextBlock();

        assertGt(PrecompileLib.spotBalance(alice, BASE_TOKEN).total, 0, "funded BUY must fill");
        (uint8 status,,,,) = hyperCore.getOrderOutcome(2);
        assertEq(status, FILLED, "funded BUY must settle FILLED");
    }

    /// @notice A SELL whose size exceeds available base is rejected at placement.
    /// @dev catches: removing the `total - held < lock` SELL fund-check (lock = sz) in
    ///      `HyperCore.reserveOnProcess` — the under-funded SELL would execute instead of settling REJECTED.
    function test_placementLock_insufficientBase_sellRejected() public {
        CoreSimulatorLib.setPlacementLockEnabled(true);
        CoreSimulatorLib.forceSpotBalance(alice, BASE_TOKEN, 1e6); // far below the 2e7 sell size
        CoreSimulatorLib.forceSpotBalance(alice, QUOTE_TOKEN, 0);

        _placeIocSell(PRICE_100, SZ, 3);
        CoreSimulatorLib.nextBlock();

        assertEq(PrecompileLib.spotBalance(alice, BASE_TOKEN).total, 1e6, "under-funded SELL must not execute");
        (uint8 status, uint8 reason,,,) = hyperCore.getOrderOutcome(3);
        assertEq(status, REJECTED, "must settle REJECTED");
        assertEq(reason, REASON_INSUFFICIENT, "reason must be INSUFFICIENT_BALANCE");
    }

    /// @notice Default-off control: an under-funded BUY is NOT cleanly rejected (no REJECTED outcome).
    /// @dev catches: dropping the `hyperCore.placementLockEnabled()` guard at the gate site — the lock
    ///      would fire even when disabled, recording a REJECTED outcome (status would be REJECTED, not NONE).
    function test_placementLock_disabledByDefault_noCleanReject() public {
        // setPlacementLockEnabled NOT called → default false
        CoreSimulatorLib.forceSpotBalance(alice, QUOTE_TOKEN, 5e8);
        CoreSimulatorLib.forceSpotBalance(alice, BASE_TOKEN, 0);

        _placeIocBuy(PRICE_100, SZ, 4);
        CoreSimulatorLib.nextBlock();

        assertEq(PrecompileLib.spotBalance(alice, BASE_TOKEN).total, 0, "under-funded BUY does not fill either way");
        (uint8 status,,,,) = hyperCore.getOrderOutcome(4);
        assertEq(status, NONE, "with the lock off, no REJECTED outcome is recorded (gate is opt-in)");
    }

    /// @notice The lock includes taker-fee headroom: a BUY funded for only the bare cost is rejected.
    /// @dev catches: dropping the `lock += lock*spotMakerFee/FEE_DENOMINATOR` taker-fee headroom in the
    ///      BUY branch of `HyperCore.reserveOnProcess` — a bare-cost-funded BUY would wrongly fill.
    function test_placementLock_feeHeadroom_rejectsBareCost() public {
        CoreSimulatorLib.setPlacementLockEnabled(true);
        CoreSimulatorLib.setSpotMakerFee(10000); // 1% — headroom is material
        // bare cost = SZ*PRICE_100/1e8 = 2e9 ($20); with 1% fee the lock needs 2.02e9.
        CoreSimulatorLib.forceSpotBalance(alice, QUOTE_TOKEN, 2e9); // exactly the bare cost, no fee headroom
        CoreSimulatorLib.forceSpotBalance(alice, BASE_TOKEN, 0);

        _placeIocBuy(PRICE_100, SZ, 5);
        CoreSimulatorLib.nextBlock();

        assertEq(PrecompileLib.spotBalance(alice, BASE_TOKEN).total, 0, "must not fill: fee headroom uncovered");
        (uint8 status, uint8 reason,,,) = hyperCore.getOrderOutcome(5);
        assertEq(status, REJECTED, "fee-headroom shortfall must REJECT at placement (not fill-revert)");
        assertEq(reason, REASON_INSUFFICIENT, "reason INSUFFICIENT_BALANCE");
    }

    /// @notice A funded SELL fills: base decreases, USDC credited (catches an always-reject-SELL mutation).
    /// @dev catches: making the SELL branch of `HyperCore.reserveOnProcess` return false for a funded
    ///      SELL — it would fail to execute (base unchanged, no USDC credited).
    function test_placementLock_sufficientBase_sellFills() public {
        CoreSimulatorLib.setPlacementLockEnabled(true);
        CoreSimulatorLib.forceSpotBalance(alice, BASE_TOKEN, 1_000_000e8);
        CoreSimulatorLib.forceSpotBalance(alice, QUOTE_TOKEN, 0);

        _placeIocSell(PRICE_100, SZ, 6);
        CoreSimulatorLib.nextBlock();

        assertLt(PrecompileLib.spotBalance(alice, BASE_TOKEN).total, 1_000_000e8, "funded SELL must execute");
        assertGt(PrecompileLib.spotBalance(alice, QUOTE_TOKEN).total, 0, "SELL proceeds credited as USDC");
        (uint8 status,,,,) = hyperCore.getOrderOutcome(6);
        assertEq(status, FILLED, "funded SELL must settle FILLED");
    }

    /*//////////////////////////////////////////////////////////////
                                HELPERS
    //////////////////////////////////////////////////////////////*/

    function _placeIocBuy(uint64 limitPx, uint64 sz, uint128 cloid) internal {
        vm.prank(alice);
        CoreWriterLib.placeLimitOrder(
            uint32(10000 + SPOT_INDEX), true, limitPx, sz, false, HLConstants.LIMIT_ORDER_TIF_IOC, cloid
        );
    }

    function _placeIocSell(uint64 limitPx, uint64 sz, uint128 cloid) internal {
        vm.prank(alice);
        CoreWriterLib.placeLimitOrder(
            uint32(10000 + SPOT_INDEX), false, limitPx, sz, false, HLConstants.LIMIT_ORDER_TIF_IOC, cloid
        );
    }

    function _registerSpotMarket() internal {
        uint64[] memory quoteSpots = new uint64[](1);
        quoteSpots[0] = SPOT_INDEX;
        uint64[] memory baseSpots = new uint64[](1);
        baseSpots[0] = SPOT_INDEX;

        hyperCore.registerToken(
            QUOTE_TOKEN,
            PrecompileLib.TokenInfo({
                name: "USDC",
                spots: quoteSpots,
                deployerTradingFeeShare: 0,
                deployer: address(0),
                evmContract: address(0),
                szDecimals: 6,
                weiDecimals: 8,
                evmExtraWeiDecimals: -2
            })
        );
        hyperCore.registerToken(
            BASE_TOKEN,
            PrecompileLib.TokenInfo({
                name: "BASE",
                spots: baseSpots,
                deployerTradingFeeShare: 0,
                deployer: address(0),
                evmContract: address(0),
                szDecimals: 2,
                weiDecimals: 8,
                evmExtraWeiDecimals: 0
            })
        );
        hyperCore.registerSpotMarket(
            SPOT_INDEX, PrecompileLib.SpotInfo({name: "BASE/USDC", tokens: [BASE_TOKEN, QUOTE_TOKEN]})
        );
    }
}
