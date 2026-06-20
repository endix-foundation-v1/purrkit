// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {PrecompileLib} from "../../../src/PrecompileLib.sol";
import {CoreWriterLib} from "../../../src/CoreWriterLib.sol";
import {HLConstants} from "../../../src/common/HLConstants.sol";
import {BaseSimulatorTest} from "../../BaseSimulatorTest.sol";
import {CoreSimulatorLib} from "../../simulation/CoreSimulatorLib.sol";
import {CoreWriterSim} from "../../simulation/CoreWriterSim.sol";
import {HyperCore} from "../../simulation/HyperCore.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

/**
 * @title VHCHoldLifecycleTest
 * @notice RED suite for the t1 placement-lock hold lifecycle (DESIGN v2 §9, PLAN R1). With the
 *         placement lock on, a batch of spot limit orders reserves every leg's lock at the CONSUME
 *         step (Tier-1 `nextBlock` / Tier-2 `consumeAllAndReturn`), so `hold` accumulates and the leg
 *         that overdraws the running `available` is REJECTED; each lock releases at fill / IOC-drop.
 *         Both tiers call one shared brain fn (`reserveOnProcess`) — proven by the parity test.
 *
 * @dev Canonical wei (Tester-fixed per §9, corrected from the spec's fill==limit numbers — see the
 *      design-finding note below): fund $100 = 100e8; each leg sz 4e7 @ limitPx 100e8 → lock
 *      sz*limitPx/1e8 = 40e8 ($40); FILL bridge px = 50e8 (BELOW the limit) → fill quote 20e8 ($20).
 *
 *      WHY fill < limit (load-bearing). `_autoApplyQueuedActions` fills each crossing leg INLINE,
 *      debiting `spot[quoteToken]` before the next leg's gate check. At fill==limit the inline debit
 *      ($40) equals the lock ($40), so the missing hold-accumulation is masked and leg3 is rejected
 *      ANYWAY on the current code — the test would PASS on the base commit (not red). Setting the fill
 *      ($20) below the lock ($40) decouples them: on the base commit all 3 legs fill (the GAP-16
 *      false-PASS), so the leg3-REJECT / end-quote-$60 assertions are genuinely red. This matches the
 *      design's own §1.4 (the bug requires fill < limit), correcting §9.1's fill==limit numbers.
 */
contract VHCHoldLifecycleTest is BaseSimulatorTest {
    using SafeCast for uint256;

    uint32 internal constant SPOT_INDEX = 1;
    uint64 internal constant BASE_TOKEN = 1; // szDecimals 2
    uint64 internal constant QUOTE_TOKEN = 0; // USDC, szDecimals 6

    uint64 internal constant LIMIT_PX = 100e8; // limit / lock price
    uint64 internal constant FILL_PX = 50e8; // bridge fill price (BELOW the limit)
    uint64 internal constant LOCK_SZ = 4e7; // lock = sz*LIMIT_PX/1e8 = 40e8 ($40)
    uint64 internal constant FUND = 100e8; // $100

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    function setUp() public override {
        super.setUp();
        _registerSpotMarket();
        CoreSimulatorLib.forceAccountActivation(alice);
        CoreSimulatorLib.forceAccountActivation(bob);
        CoreSimulatorLib.setSpotMakerFee(0); // isolate the lock from fee headroom except where stated
    }

    /*//////////////////////////////////////////////////////////////
                 A — observability window + accumulation (Tier-1)
    //////////////////////////////////////////////////////////////*/

    /// @notice Tier-1: 3 BUY legs ($40 lock each) against $100 reserve the SUM of locks at the consume
    ///         step, so leg3 overdraws the accumulated `available` and is REJECTED (sum-of-locks
    ///         accumulation); and `hold` stays 0 until consume (t1, not a t0 submit-time reserve).
    /// @dev catches: removing the Pass-A reserve loop in `_autoApplyQueuedActions` — leg3 would then
    ///      fill (all 3 pass, end quote $40 not $60); AND moving the reserve to `sendRawAction` (t0) —
    ///      the before-consume `hold==0` / `available==total` assertions would fail.
    function test_holdLifecycle_tier1_observabilityAndAccumulation() public {
        CoreSimulatorLib.setPlacementLockEnabled(true);
        CoreSimulatorLib.forceSpotBalance(alice, QUOTE_TOKEN, FUND);
        CoreSimulatorLib.forceSpotBalance(alice, BASE_TOKEN, 0);
        _setBridgePx(FILL_PX);

        _buyIoc(alice, LIMIT_PX, LOCK_SZ, 1);
        _buyIoc(alice, LIMIT_PX, LOCK_SZ, 2);
        _buyIoc(alice, LIMIT_PX, LOCK_SZ, 3);

        // BEFORE consume (t1 discriminator): nothing reserved yet, available stays full.
        assertEq(CoreSimulatorLib.getQueuedActionCount(), 3, "3 legs queued, not yet consumed");
        assertEq(PrecompileLib.spotBalance(alice, QUOTE_TOKEN).hold, 0, "t1: hold 0 before consume");
        assertEq(PrecompileLib.spotBalance(alice, QUOTE_TOKEN).total, FUND, "total full before consume");

        CoreSimulatorLib.nextBlock();

        // AFTER consume: leg1+leg2 fill, leg3 overdraws the accumulated reserve.
        (uint8 s1,,,,) = hyperCore.getOrderOutcome(1);
        (uint8 s2,,,,) = hyperCore.getOrderOutcome(2);
        (uint8 s3, uint8 r3,,,) = hyperCore.getOrderOutcome(3);
        assertEq(s1, uint8(HyperCore.BridgeActionStatus.FILLED), "leg1 fills");
        assertEq(s2, uint8(HyperCore.BridgeActionStatus.FILLED), "leg2 fills");
        assertEq(s3, uint8(HyperCore.BridgeActionStatus.REJECTED), "leg3 rejected: sum-of-locks accumulation");
        assertEq(r3, uint8(HyperCore.BridgeReasonCode.INSUFFICIENT_BALANCE), "leg3 reason INSUFFICIENT_BALANCE");
        // end quote = 100 - 2 fills @ $20 = $60; base = 2 * 4e7; hold released to 0.
        assertEq(PrecompileLib.spotBalance(alice, QUOTE_TOKEN).total, 60e8, "end quote $60 (2 fills @ $20)");
        assertEq(PrecompileLib.spotBalance(alice, BASE_TOKEN).total, 8e7, "end base = 2 legs filled");
        assertEq(PrecompileLib.spotBalance(alice, QUOTE_TOKEN).hold, 0, "hold released after fills");
    }

    /*//////////////////////////////////////////////////////////////
                 B — standing hold reduces available (single order)
    //////////////////////////////////////////////////////////////*/

    /// @notice A pre-existing hold reduces available: with $100 total but $70 held (avail $30), a $40
    ///         BUY cannot be funded and is REJECTED at the consume step.
    /// @dev catches: the placement gate reading `total` instead of `total - hold` — under that
    ///      mutation $100 >= $40 and the order would wrongly fill.
    function test_holdLifecycle_tier1_standingHoldReducesAvailable() public {
        CoreSimulatorLib.setPlacementLockEnabled(true);
        CoreSimulatorLib.forceSpotBalanceWithHold(alice, QUOTE_TOKEN, 100e8, 70e8); // avail $30
        CoreSimulatorLib.forceSpotBalance(alice, BASE_TOKEN, 0);
        _setBridgePx(FILL_PX);

        _buyIoc(alice, LIMIT_PX, LOCK_SZ, 1); // locks $40 > $30 available
        CoreSimulatorLib.nextBlock();

        (uint8 s, uint8 r,,,) = hyperCore.getOrderOutcome(1);
        assertEq(s, uint8(HyperCore.BridgeActionStatus.REJECTED), "rejected: $40 lock vs $30 available");
        assertEq(r, uint8(HyperCore.BridgeReasonCode.INSUFFICIENT_BALANCE), "reason INSUFFICIENT_BALANCE");
        assertEq(PrecompileLib.spotBalance(alice, BASE_TOKEN).total, 0, "no fill");
    }

    /*//////////////////////////////////////////////////////////////
                 C — Tier-2 standing-hold-before-fill (hold observable)
    //////////////////////////////////////////////////////////////*/

    /// @notice Tier-2 (consumeAllAndReturn + apply*): 3 BUY legs reserve their locks at consume, so
    ///         `hold` is directly observable ($80 for leg1+leg2; leg3 rejected at consume → no hold)
    ///         BEFORE any fill; each fill releases its lock; the consume-rejected leg3 can't be filled.
    /// @dev catches: `consumeAllAndReturn` not calling `reserveOnProcess` (hold reads 0, not $80); AND
    ///      `applyBridgeActionResult` not calling `_releaseReservation` (hold stays $80 after fills).
    function test_holdLifecycle_tier2_standingHoldBeforeFill() public {
        CoreSimulatorLib.setPlacementLockEnabled(true);
        CoreSimulatorLib.forceSpotBalance(alice, QUOTE_TOKEN, FUND);
        CoreSimulatorLib.forceSpotBalance(alice, BASE_TOKEN, 0);
        _setBridgePx(FILL_PX);

        _buyIoc(alice, LIMIT_PX, LOCK_SZ, 1);
        _buyIoc(alice, LIMIT_PX, LOCK_SZ, 2);
        _buyIoc(alice, LIMIT_PX, LOCK_SZ, 3);

        CoreWriterSim.QueuedAction[] memory legs = CoreSimulatorLib.consumeAllAndReturn();
        assertEq(legs.length, 3, "3 legs consumed");

        // After consume, before any fill: leg1+leg2 reserved ($80); leg3 rejected at consume (no hold).
        assertEq(PrecompileLib.spotBalance(alice, QUOTE_TOKEN).hold, 80e8, "hold = 2 reserved legs ($80)");
        (uint8 s3,,,,) = hyperCore.getOrderOutcome(3);
        assertEq(s3, uint8(HyperCore.BridgeActionStatus.REJECTED), "leg3 rejected at consume");

        // Each fill releases its lock.
        CoreSimulatorLib.applyFilledSpotOrder(legs[0], FILL_PX);
        assertEq(PrecompileLib.spotBalance(alice, QUOTE_TOKEN).hold, 40e8, "hold $40 after leg1 fill");
        CoreSimulatorLib.applyFilledSpotOrder(legs[1], FILL_PX);
        assertEq(PrecompileLib.spotBalance(alice, QUOTE_TOKEN).hold, 0, "hold 0 after leg2 fill");

        // leg3 was rejected (stamped processed) at consume → filling it reverts ActionAlreadyProcessed.
        // External helper moves the parse's precompile staticcalls beyond expectRevert's tracked depth
        // (the A2/A3/B1 Foundry expectRevert + parse-staticcall quirk; see VHCPartialFillSemanticsTest).
        HoldLifecycleApplyCaller caller = new HoldLifecycleApplyCaller();
        vm.expectRevert(abi.encodeWithSelector(HyperCore.ActionAlreadyProcessed.selector, legs[2].actionId));
        caller.callApplyFilled(legs[2], FILL_PX);
    }

    /*//////////////////////////////////////////////////////////////
                 D — release on IOC-drop returns the hold
    //////////////////////////////////////////////////////////////*/

    /// @notice A non-crossing IOC BUY reserves its lock at consume then — being immediate-or-cancel —
    ///         is dropped, and the lock is released (hold back to 0, available restored). No fill.
    /// @dev catches: the IOC-drop branch in `_tryApplySpotLimitOrderAction` not calling
    ///      `releaseReservation` — the reserved hold would leak (stay $40 instead of releasing to 0).
    function test_holdLifecycle_tier1_iocDropReleasesHold() public {
        CoreSimulatorLib.setPlacementLockEnabled(true);
        CoreSimulatorLib.forceSpotBalance(alice, QUOTE_TOKEN, FUND);
        CoreSimulatorLib.forceSpotBalance(alice, BASE_TOKEN, 0);
        _setBridgePx(100e8); // bridge px $100

        // Non-crossing BUY: limitPx $50 below bridge px $100 → IOC drops. Lock = 8e7*50e8/1e8 = $40.
        _buyIoc(alice, 50e8, 8e7, 1);
        CoreSimulatorLib.nextBlock();

        (uint8 s,,,,) = hyperCore.getOrderOutcome(1);
        assertTrue(s != uint8(HyperCore.BridgeActionStatus.FILLED), "non-crossing IOC must not fill");
        assertEq(PrecompileLib.spotBalance(alice, BASE_TOKEN).total, 0, "no base acquired");
        assertEq(PrecompileLib.spotBalance(alice, QUOTE_TOKEN).hold, 0, "lock released after IOC drop");
        assertEq(PrecompileLib.spotBalance(alice, QUOTE_TOKEN).total, FUND, "quote untouched");
    }

    /*//////////////////////////////////////////////////////////////
                 F — default-off non-regression (both gates)
    //////////////////////////////////////////////////////////////*/

    /// @notice Default-off (neither gate enabled): the same 3-leg sequence behaves exactly as the
    ///         pre-rework sim — every crossing leg fills, no `hold` is written, no REJECTED outcome.
    /// @dev catches: `reserveOnProcess` writing `hold` (or stamping REJECTED) when both flags are
    ///      false — that would perturb the default-off settlement and break the 87-test offline gate.
    function test_holdLifecycle_defaultOff_noRegression() public {
        // neither setPlacementLockEnabled nor setLotRejectEnabled called → both default false
        CoreSimulatorLib.forceSpotBalance(alice, QUOTE_TOKEN, FUND);
        CoreSimulatorLib.forceSpotBalance(alice, BASE_TOKEN, 0);
        _setBridgePx(FILL_PX);

        _buyIoc(alice, LIMIT_PX, LOCK_SZ, 1);
        _buyIoc(alice, LIMIT_PX, LOCK_SZ, 2);
        _buyIoc(alice, LIMIT_PX, LOCK_SZ, 3);
        CoreSimulatorLib.nextBlock();

        for (uint128 c = 1; c <= 3; c++) {
            (uint8 s,,,,) = hyperCore.getOrderOutcome(c);
            assertEq(s, uint8(HyperCore.BridgeActionStatus.FILLED), "default-off: every leg fills");
        }
        assertEq(PrecompileLib.spotBalance(alice, QUOTE_TOKEN).hold, 0, "default-off: no hold written");
        assertEq(PrecompileLib.spotBalance(alice, QUOTE_TOKEN).total, 40e8, "default-off: 3 fills @ $20 -> $40");
        assertEq(PrecompileLib.spotBalance(alice, BASE_TOKEN).total, 12e7, "default-off: 3 legs filled");
    }

    /*//////////////////////////////////////////////////////////////
                 parity — Tier-1 end-state == Tier-2 end-state
    //////////////////////////////////////////////////////////////*/

    /// @notice `reserveOnProcess` is the SHARED brain fn: the same 3-leg sequence yields the same
    ///         end-state under Tier-1 (`nextBlock`, alice) and Tier-2 (`consumeAllAndReturn` +
    ///         `applyFilledSpotOrder`, bob) — leg3 rejected, hold 0, end quote $60 in both.
    /// @dev catches: a Tier-1-only or Tier-2-only gate (the tiers would diverge — one rejects leg3,
    ///      the other fills it — so the leg3 statuses / end quotes would not match).
    function test_holdLifecycle_tier1Tier2Parity() public {
        CoreSimulatorLib.setPlacementLockEnabled(true);
        _setBridgePx(FILL_PX);
        CoreSimulatorLib.forceSpotBalance(alice, QUOTE_TOKEN, FUND);
        CoreSimulatorLib.forceSpotBalance(alice, BASE_TOKEN, 0);
        CoreSimulatorLib.forceSpotBalance(bob, QUOTE_TOKEN, FUND);
        CoreSimulatorLib.forceSpotBalance(bob, BASE_TOKEN, 0);

        // Tier-1: alice via nextBlock (queue drains and settles).
        _buyIoc(alice, LIMIT_PX, LOCK_SZ, 11);
        _buyIoc(alice, LIMIT_PX, LOCK_SZ, 12);
        _buyIoc(alice, LIMIT_PX, LOCK_SZ, 13);
        CoreSimulatorLib.nextBlock();

        // Tier-2: bob via consumeAllAndReturn + explicit fills (leg3 rejected at consume → not filled).
        _buyIoc(bob, LIMIT_PX, LOCK_SZ, 21);
        _buyIoc(bob, LIMIT_PX, LOCK_SZ, 22);
        _buyIoc(bob, LIMIT_PX, LOCK_SZ, 23);
        CoreWriterSim.QueuedAction[] memory bobLegs = CoreSimulatorLib.consumeAllAndReturn();
        CoreSimulatorLib.applyFilledSpotOrder(bobLegs[0], FILL_PX);
        CoreSimulatorLib.applyFilledSpotOrder(bobLegs[1], FILL_PX);

        (uint8 aLeg3,,,,) = hyperCore.getOrderOutcome(13);
        (uint8 bLeg3,,,,) = hyperCore.getOrderOutcome(23);
        assertEq(aLeg3, uint8(HyperCore.BridgeActionStatus.REJECTED), "Tier-1 leg3 rejected");
        assertEq(bLeg3, uint8(HyperCore.BridgeActionStatus.REJECTED), "Tier-2 leg3 rejected");
        assertEq(
            PrecompileLib.spotBalance(alice, QUOTE_TOKEN).total,
            PrecompileLib.spotBalance(bob, QUOTE_TOKEN).total,
            "Tier-1 and Tier-2 end quote match"
        );
        assertEq(PrecompileLib.spotBalance(alice, QUOTE_TOKEN).total, 60e8, "end quote $60 both tiers");
        assertEq(PrecompileLib.spotBalance(alice, QUOTE_TOKEN).hold, 0, "Tier-1 hold 0");
        assertEq(PrecompileLib.spotBalance(bob, QUOTE_TOKEN).hold, 0, "Tier-2 hold 0");
    }

    /*//////////////////////////////////////////////////////////////
                 carry-ins (LOW-1) — fee headroom + funded SELL
    //////////////////////////////////////////////////////////////*/

    /// @notice The BUY lock includes taker-fee headroom: a BUY funded for only the bare cost ($40) is
    ///         REJECTED once a 1% fee makes the lock $40.40.
    /// @dev catches: dropping the `+ fee` term from the BUY lock — a bare-cost BUY would wrongly fill.
    function test_holdLifecycle_tier1_feeHeadroomReserved() public {
        CoreSimulatorLib.setPlacementLockEnabled(true);
        CoreSimulatorLib.setSpotMakerFee(10000); // 1% of FEE_DENOMINATOR (1e6)
        CoreSimulatorLib.forceSpotBalance(alice, QUOTE_TOKEN, 40e8); // exactly the bare cost, no headroom
        CoreSimulatorLib.forceSpotBalance(alice, BASE_TOKEN, 0);
        _setBridgePx(FILL_PX);

        _buyIoc(alice, LIMIT_PX, LOCK_SZ, 1); // lock = $40 + 1% = $40.40 > $40 funded
        CoreSimulatorLib.nextBlock();

        (uint8 s, uint8 r,,,) = hyperCore.getOrderOutcome(1);
        assertEq(s, uint8(HyperCore.BridgeActionStatus.REJECTED), "bare-cost BUY rejected: fee headroom uncovered");
        assertEq(r, uint8(HyperCore.BridgeReasonCode.INSUFFICIENT_BALANCE), "reason INSUFFICIENT_BALANCE");
        assertEq(PrecompileLib.spotBalance(alice, BASE_TOKEN).total, 0, "no fill");
    }

    /// @notice A funded SELL fills with the lock on: base decreases, USDC proceeds credited (guards an
    ///         always-reject-SELL mutation of the lock).
    /// @dev catches: the SELL branch of the lock rejecting a funded order (base >= sz) — it would not fill.
    function test_holdLifecycle_tier1_fundedSellFills() public {
        CoreSimulatorLib.setPlacementLockEnabled(true);
        CoreSimulatorLib.forceSpotBalance(alice, BASE_TOKEN, 1_000_000e8);
        CoreSimulatorLib.forceSpotBalance(alice, QUOTE_TOKEN, 0);
        _setBridgePx(LIMIT_PX); // bridge px $100 so a SELL @ $100 crosses

        _sellIoc(alice, LIMIT_PX, LOCK_SZ, 1);
        CoreSimulatorLib.nextBlock();

        (uint8 s,,,,) = hyperCore.getOrderOutcome(1);
        assertEq(s, uint8(HyperCore.BridgeActionStatus.FILLED), "funded SELL fills");
        assertLt(PrecompileLib.spotBalance(alice, BASE_TOKEN).total, 1_000_000e8, "base decreased");
        assertGt(PrecompileLib.spotBalance(alice, QUOTE_TOKEN).total, 0, "USDC proceeds credited");
    }

    /*//////////////////////////////////////////////////////////////
                                HELPERS
    //////////////////////////////////////////////////////////////*/

    function _buyIoc(address trader, uint64 limitPx, uint64 sz, uint128 cloid) internal {
        vm.prank(trader);
        CoreWriterLib.placeLimitOrder(
            uint32(10000 + SPOT_INDEX), true, limitPx, sz, false, HLConstants.LIMIT_ORDER_TIF_IOC, cloid
        );
    }

    function _sellIoc(address trader, uint64 limitPx, uint64 sz, uint128 cloid) internal {
        vm.prank(trader);
        CoreWriterLib.placeLimitOrder(
            uint32(10000 + SPOT_INDEX), false, limitPx, sz, false, HLConstants.LIMIT_ORDER_TIF_IOC, cloid
        );
    }

    /// @dev Set the bridge fill price from a normalized (8-dec) value: the sim stores the raw px
    ///      (normalized / 10^szDecimals) and `_tryGetSpotPxForBridge` re-scales it by 10^szDecimals.
    function _setBridgePx(uint64 normalizedPx) internal {
        uint8 baseSzDecimals = PrecompileLib.tokenInfo(BASE_TOKEN).szDecimals;
        uint64 rawPx = (uint256(normalizedPx) / (10 ** baseSzDecimals)).toUint64();
        CoreSimulatorLib.setSpotPx(SPOT_INDEX, rawPx);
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

/// @notice Test-only wrapper exposing `CoreSimulatorLib.applyFilledSpotOrder` externally, so a
///         post-parse revert (e.g. `ActionAlreadyProcessed`) fires under `vm.expectRevert` instead of
///         the parse's nested precompile staticcalls being caught first (the A2/A3/B1 Foundry quirk;
///         see VHCPartialFillSemanticsTest's PartialFillBoundsCaller).
contract HoldLifecycleApplyCaller {
    function callApplyFilled(CoreWriterSim.QueuedAction memory action, uint64 executionPrice) external {
        CoreSimulatorLib.applyFilledSpotOrder(action, executionPrice);
    }
}
