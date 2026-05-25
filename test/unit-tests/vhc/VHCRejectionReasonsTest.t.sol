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

/// @title VHCRejectionReasonsTest
/// @notice Closes the §1.1 gap from issue endix-foundation-v1/contracts#90 spec:
///         focused per-reason rejection coverage for SYMBOL_NOT_MAPPED,
///         DECODE_FAILED, UNSUPPORTED_TIF, and UNSUPPORTED_KIND.
///         INSUFFICIENT_BALANCE already covered by VHCLevel2Test.test_level2_rejectedOrder;
///         UNSUPPORTED_KIND previously surfaced only as one cell of
///         VHCLevel2Test.test_level2_multipleActionsExplicit — this file pins
///         it in a single-action focused test.
///         Each test follows the spec §9.1 canonical sequence:
///         place → assert pending → consume → apply rejection → assert reason +
///         balance unchanged + processedActions[id] == true + duplicate-revert.
contract VHCRejectionReasonsTest is BaseSimulatorTest {
    using SafeCast for uint256;

    uint32 internal constant SPOT_INDEX = 1;
    uint64 internal constant BASE_TOKEN = 1;
    uint64 internal constant QUOTE_TOKEN = 0;

    uint64 internal constant PRICE_100 = 100e8;

    uint16 internal constant PERP_INDEX = 150;
    uint32 internal constant PERP_ASSET = 150;
    uint64 internal constant PERP_MARK_PX = 20e8;
    uint64 internal constant PERP_LIMIT_PX = 2000e8;
    uint64 internal constant PERP_SIZE = uint64(10e8);

    address internal alice = makeAddr("alice");

    function setUp() public override {
        super.setUp();

        _registerSpotMarket();

        CoreSimulatorLib.forceAccountActivation(alice);
        CoreSimulatorLib.forceSpotBalance(alice, QUOTE_TOKEN, 2_000_000e8);
        CoreSimulatorLib.forceSpotBalance(alice, BASE_TOKEN, 5_000e8);
        CoreSimulatorLib.forcePerpBalance(alice, 100_000e8);
        CoreSimulatorLib.forcePerpLeverage(alice, PERP_INDEX, 5);

        _setSpotPxNormalized(PRICE_100);
        CoreSimulatorLib.setMarkPx(PERP_ASSET, PERP_MARK_PX);
        CoreSimulatorLib.setCoreWriterQueueMode();
    }

    /// @notice REJECTED + SYMBOL_NOT_MAPPED preserves balance; outcome carries the
    ///         passed-in reason; duplicate apply reverts ActionAlreadyProcessed.
    /// @dev catches: mutation in HyperCore.markBridgeActionProcessed at L335 that
    ///      substitutes a default reason (e.g., NONE or INSUFFICIENT_BALANCE) when
    ///      writing orderOutcomes[cloid].reason instead of forwarding the
    ///      passed-in `reason` argument verbatim. A test that only asserted
    ///      status=REJECTED would pass under such a mutation; this test pins
    ///      the per-reason propagation.
    function test_applyRejectedAction_SYMBOL_NOT_MAPPED_propagatesReasonAndPreservesBalance() public {
        _runRejectedActionScenario(uint128(4001), uint8(HyperCore.BridgeReasonCode.SYMBOL_NOT_MAPPED));
    }

    /// @notice REJECTED + DECODE_FAILED preserves balance; outcome carries the
    ///         passed-in reason; duplicate apply reverts ActionAlreadyProcessed.
    /// @dev catches: mutation in HyperCore.markBridgeActionProcessed at L335 that
    ///      writes a default reason to orderOutcomes[cloid].reason. Paired with
    ///      the SYMBOL_NOT_MAPPED test, the two together pin that the per-reason
    ///      value lands in the outcome and is not coerced to a single fallback.
    function test_applyRejectedAction_DECODE_FAILED_propagatesReasonAndPreservesBalance() public {
        _runRejectedActionScenario(uint128(4002), uint8(HyperCore.BridgeReasonCode.DECODE_FAILED));
    }

    /// @notice REJECTED + UNSUPPORTED_TIF preserves balance; outcome carries the
    ///         passed-in reason; duplicate apply reverts ActionAlreadyProcessed.
    /// @dev catches: mutation in HyperCore.markBridgeActionProcessed at L335 that
    ///      writes a default reason to orderOutcomes[cloid].reason. Distinct
    ///      reason value from the SYMBOL_NOT_MAPPED / DECODE_FAILED pair —
    ///      a mutation that hard-codes any one of the three would still fail
    ///      the other two tests.
    function test_applyRejectedAction_UNSUPPORTED_TIF_propagatesReasonAndPreservesBalance() public {
        _runRejectedActionScenario(uint128(4003), uint8(HyperCore.BridgeReasonCode.UNSUPPORTED_TIF));
    }

    /// @notice UNSUPPORTED_KIND uses `markBridgeActionProcessed` directly with
    ///         terminal status UNSUPPORTED (NOT REJECTED). Pins that the
    ///         simulator's `_validateBridgeOutcome` accepts UNSUPPORTED as a
    ///         valid non-balance-update terminal status and stores both the
    ///         status and reason in the outcome.
    /// @dev catches: mutation in HyperCore._isStatusWithBalanceUpdate (L418) that
    ///      misclassifies UNSUPPORTED as a balance-update status — would cause
    ///      `markBridgeActionProcessed` to revert InvalidBridgeActionStatus at
    ///      L327 instead of recording the outcome. Also catches a mutation that
    ///      writes the REJECTED status to orderOutcomes[cloid].status when the
    ///      caller passed UNSUPPORTED.
    function test_markBridgeActionProcessed_UNSUPPORTED_KIND_singleAction() public {
        uint128 cloid = uint128(4004);
        uint8 status = uint8(HyperCore.BridgeActionStatus.UNSUPPORTED);
        uint8 reason = uint8(HyperCore.BridgeReasonCode.UNSUPPORTED_KIND);

        uint64 quoteBefore = PrecompileLib.spotBalance(alice, QUOTE_TOKEN).total;
        uint64 baseBefore = PrecompileLib.spotBalance(alice, BASE_TOKEN).total;

        _queueSpotOrder(alice, true, PRICE_100, uint64(2e8), cloid);
        assertEq(CoreSimulatorLib.getQueuedActionCount(), 1, "action not enqueued");

        CoreWriterSim.QueuedAction memory action = _consumeSingleAction();

        CoreSimulatorLib.markBridgeActionProcessed(action.actionId, status, reason, action.l1Block, cloid);

        assertEq(
            PrecompileLib.spotBalance(alice, QUOTE_TOKEN).total,
            quoteBefore,
            "quote balance moved on UNSUPPORTED terminal"
        );
        assertEq(
            PrecompileLib.spotBalance(alice, BASE_TOKEN).total, baseBefore, "base balance moved on UNSUPPORTED terminal"
        );
        assertEq(
            hyperCore.processedActions(action.actionId), true, "processedActions[id] not set on UNSUPPORTED terminal"
        );

        _assertOutcome(cloid, status, reason, action.l1Block);

        vm.expectRevert(abi.encodeWithSelector(HyperCore.ActionAlreadyProcessed.selector, action.actionId));
        CoreSimulatorLib.markBridgeActionProcessed(action.actionId, status, reason, action.l1Block, cloid);
    }

    // ═══════════════════════════════════════════════════════
    // Perp parallels — same reason-code propagation pinned for the perp side
    // ═══════════════════════════════════════════════════════

    /// @notice Perp REJECTED + SYMBOL_NOT_MAPPED preserves position and balance;
    ///         outcome carries the passed-in reason; duplicate apply reverts.
    /// @dev catches: same `markBridgeActionProcessed` reason-substitution mutation as
    ///      the spot test, exercised through the perp path
    ///      (`applyRejectedPerpAction` -> `_parsePerpBridgeAction` ->
    ///      `markBridgeActionProcessed`). A mutation that only affected one of the
    ///      spot / perp paths would fail one half of this pair.
    function test_applyRejectedPerpAction_SYMBOL_NOT_MAPPED_propagatesReasonAndPreservesBalance() public {
        _runRejectedPerpActionScenario(uint128(4101), uint8(HyperCore.BridgeReasonCode.SYMBOL_NOT_MAPPED));
    }

    /// @notice Perp REJECTED + DECODE_FAILED preserves position and balance;
    ///         outcome carries the passed-in reason; duplicate apply reverts.
    /// @dev catches: same reason-substitution mutation as the spot DECODE_FAILED
    ///      test, exercised through the perp path.
    function test_applyRejectedPerpAction_DECODE_FAILED_propagatesReasonAndPreservesBalance() public {
        _runRejectedPerpActionScenario(uint128(4102), uint8(HyperCore.BridgeReasonCode.DECODE_FAILED));
    }

    /// @notice Perp REJECTED + UNSUPPORTED_TIF preserves position and balance;
    ///         outcome carries the passed-in reason; duplicate apply reverts.
    /// @dev catches: same reason-substitution mutation as the spot UNSUPPORTED_TIF
    ///      test, exercised through the perp path.
    function test_applyRejectedPerpAction_UNSUPPORTED_TIF_propagatesReasonAndPreservesBalance() public {
        _runRejectedPerpActionScenario(uint128(4103), uint8(HyperCore.BridgeReasonCode.UNSUPPORTED_TIF));
    }

    /// @notice Perp UNSUPPORTED + UNSUPPORTED_KIND via `markBridgeActionProcessed`
    ///         direct (no perp-specific helper exists — UNSUPPORTED is not a
    ///         REJECTED variant). Pins that the simulator accepts the
    ///         (UNSUPPORTED, UNSUPPORTED_KIND) tuple for a perp action.
    /// @dev catches: same `_isStatusWithBalanceUpdate` misclassification mutation
    ///      as the spot UNSUPPORTED_KIND test, exercised through a perp-placed
    ///      action.
    function test_markBridgeActionProcessed_UNSUPPORTED_KIND_perpSingleAction() public {
        uint128 cloid = uint128(4104);
        uint8 status = uint8(HyperCore.BridgeActionStatus.UNSUPPORTED);
        uint8 reason = uint8(HyperCore.BridgeReasonCode.UNSUPPORTED_KIND);

        uint64 perpBalBefore = PrecompileLib.withdrawable(alice);
        int64 posBefore = PrecompileLib.position(alice, PERP_INDEX).szi;

        _placePerpOrder(alice, true, PERP_LIMIT_PX, PERP_SIZE, cloid);
        assertEq(CoreSimulatorLib.getQueuedActionCount(), 1, "perp action not enqueued");

        CoreWriterSim.QueuedAction memory action = _consumeSingleAction();

        CoreSimulatorLib.markBridgeActionProcessed(action.actionId, status, reason, action.l1Block, cloid);

        assertEq(PrecompileLib.withdrawable(alice), perpBalBefore, "perp balance moved on UNSUPPORTED");
        assertEq(PrecompileLib.position(alice, PERP_INDEX).szi, posBefore, "perp position changed on UNSUPPORTED");
        assertEq(hyperCore.processedActions(action.actionId), true, "processedActions[id] not set on UNSUPPORTED");

        _assertOutcome(cloid, status, reason, action.l1Block);

        vm.expectRevert(abi.encodeWithSelector(HyperCore.ActionAlreadyProcessed.selector, action.actionId));
        CoreSimulatorLib.markBridgeActionProcessed(action.actionId, status, reason, action.l1Block, cloid);
    }

    function _runRejectedPerpActionScenario(uint128 cloid, uint8 reason) internal {
        uint64 perpBalBefore = PrecompileLib.withdrawable(alice);
        int64 posBefore = PrecompileLib.position(alice, PERP_INDEX).szi;

        _placePerpOrder(alice, true, PERP_LIMIT_PX, PERP_SIZE, cloid);
        assertEq(CoreSimulatorLib.getQueuedActionCount(), 1, "perp action not enqueued");

        CoreWriterSim.QueuedAction memory action = _consumeSingleAction();
        CoreSimulatorLib.applyRejectedPerpAction(action, reason);

        assertEq(PrecompileLib.withdrawable(alice), perpBalBefore, "perp balance moved on perp REJECTED");
        assertEq(PrecompileLib.position(alice, PERP_INDEX).szi, posBefore, "perp position changed on perp REJECTED");
        assertEq(hyperCore.processedActions(action.actionId), true, "processedActions[id] not set on perp REJECTED");

        _assertOutcome(cloid, uint8(HyperCore.BridgeActionStatus.REJECTED), reason, action.l1Block);

        // Duplicate-revert via direct `markBridgeActionProcessed` — same workaround
        // as the spot path: `applyRejectedPerpAction`'s internal precompile staticcalls
        // (`_parsePerpBridgeAction` -> `_tryGetPerpSzDecimals`) interact poorly with
        // `vm.expectRevert(selector)`. Direct `markBridgeActionProcessed` hits
        // `_ensureNotProcessed` at HyperCore.sol L330 — same guard fires.
        vm.expectRevert(abi.encodeWithSelector(HyperCore.ActionAlreadyProcessed.selector, action.actionId));
        CoreSimulatorLib.markBridgeActionProcessed(
            action.actionId, uint8(HyperCore.BridgeActionStatus.REJECTED), reason, action.l1Block, cloid
        );
    }

    function _placePerpOrder(address trader, bool isBuy, uint64 limitPx, uint64 sz, uint128 cloid) internal {
        vm.prank(trader);
        CoreWriterLib.placeLimitOrder(PERP_ASSET, isBuy, limitPx, sz, false, HLConstants.LIMIT_ORDER_TIF_GTC, cloid);
    }

    function _runRejectedActionScenario(uint128 cloid, uint8 reason) internal {
        uint64 quoteBefore = PrecompileLib.spotBalance(alice, QUOTE_TOKEN).total;
        uint64 baseBefore = PrecompileLib.spotBalance(alice, BASE_TOKEN).total;

        _queueSpotOrder(alice, true, PRICE_100, uint64(2e8), cloid);
        assertEq(CoreSimulatorLib.getQueuedActionCount(), 1, "action not enqueued");

        CoreWriterSim.QueuedAction memory action = _consumeSingleAction();
        CoreSimulatorLib.applyRejectedAction(action, reason);

        assertEq(PrecompileLib.spotBalance(alice, QUOTE_TOKEN).total, quoteBefore, "quote balance moved on REJECTED");
        assertEq(PrecompileLib.spotBalance(alice, BASE_TOKEN).total, baseBefore, "base balance moved on REJECTED");
        assertEq(hyperCore.processedActions(action.actionId), true, "processedActions[id] not set on REJECTED");

        _assertOutcome(cloid, uint8(HyperCore.BridgeActionStatus.REJECTED), reason, action.l1Block);

        // Duplicate-revert via direct `markBridgeActionProcessed` rather than re-calling
        // `applyRejectedAction`. Reason: `applyRejectedAction` internally calls
        // `_parseSpotBridgeAction` -> `_tryReadSpotAndBaseTokenInfo`, whose nested
        // precompile staticcalls (SPOT_INFO at 0x080b + TOKEN_INFO at 0x080c) interact
        // poorly with `vm.expectRevert(selector)` in Foundry — the second precompile
        // call's return path is corrupted, surfacing as "spot market metadata missing"
        // before reaching `_ensureNotProcessed`. Direct `markBridgeActionProcessed`
        // bypasses the parse step and hits the same `_ensureNotProcessed` guard at
        // HyperCore.sol L330, so the revert-path mutation tag is still pinned.
        vm.expectRevert(abi.encodeWithSelector(HyperCore.ActionAlreadyProcessed.selector, action.actionId));
        CoreSimulatorLib.markBridgeActionProcessed(
            action.actionId, uint8(HyperCore.BridgeActionStatus.REJECTED), reason, action.l1Block, cloid
        );
    }

    function _queueSpotOrder(address trader, bool isBuy, uint64 limitPx, uint64 sz, uint128 cloid) internal {
        vm.prank(trader);
        CoreWriterLib.placeLimitOrder(
            uint32(10000 + SPOT_INDEX), isBuy, limitPx, sz, false, HLConstants.LIMIT_ORDER_TIF_GTC, cloid
        );
    }

    function _consumeSingleAction() internal returns (CoreWriterSim.QueuedAction memory) {
        CoreWriterSim.QueuedAction[] memory actions = CoreSimulatorLib.consumeAllAndReturn();
        assertEq(actions.length, 1, "expected exactly one consumed action");
        assertEq(CoreSimulatorLib.getQueuedActionCount(), 0, "queue should be drained");
        return actions[0];
    }

    function _assertOutcome(uint128 cloid, uint8 expectedStatus, uint8 expectedReason, uint64 expectedL1Block)
        internal
        view
    {
        (uint8 status, uint8 reason, uint64 l1Block, uint64 filledAmount, uint64 executionPrice) =
            hyperCore.getOrderOutcome(cloid);

        assertEq(status, expectedStatus, "outcome.status does not match");
        assertEq(reason, expectedReason, "outcome.reason does not match (per-reason propagation broken)");
        assertEq(l1Block, expectedL1Block, "outcome.l1Block does not match");
        assertEq(filledAmount, 0, "rejection outcome should report zero filledAmount");
        assertEq(executionPrice, 0, "rejection outcome should report zero executionPrice");
    }

    function _setSpotPxNormalized(uint64 normalizedSpotPx) internal {
        uint8 baseSzDecimals = PrecompileLib.tokenInfo(BASE_TOKEN).szDecimals;
        uint64 rawSpotPx = (uint256(normalizedSpotPx) / (10 ** baseSzDecimals)).toUint64();
        CoreSimulatorLib.setSpotPx(SPOT_INDEX, rawSpotPx);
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
                szDecimals: 8,
                weiDecimals: 8,
                evmExtraWeiDecimals: 0
            })
        );

        hyperCore.registerSpotMarket(
            SPOT_INDEX, PrecompileLib.SpotInfo({name: "BASE/USDC", tokens: [BASE_TOKEN, QUOTE_TOKEN]})
        );
    }
}
