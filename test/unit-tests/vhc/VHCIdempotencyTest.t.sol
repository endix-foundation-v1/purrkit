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

/// @title VHCIdempotencyTest
/// @notice Closes spec §5.4 idempotency gap with two focused tests:
///         1. `markBridgeActionProcessed` duplicate-mark on the same actionId
///            reverts `ActionAlreadyProcessed`. Baseline coverage at
///            `VHCForkExtensionsTest.test_applyBridgeActionResult_updatesBalancesOutcomeAndIdempotency`
///            (L85) + `test_applySpotSendAction_transfersAndPreventsReplay`
///            (L265) covers the other two terminal helpers; `markBridgeActionProcessed`
///            duplicate is only inside the multi-step `test_level2_canceledOrder` —
///            this file adds the focused standalone version per spec §5.4 first bullet.
///         2. Cross-helper duplicate: `applyFilledSpotOrder` (which routes
///            through `applyBridgeActionResult`) followed by
///            `markBridgeActionProcessed` on the same actionId reverts
///            `ActionAlreadyProcessed`. Pins that the idempotency guard is
///            per-actionId, not per-helper.
/// @dev Both tests use the direct-`markBridgeActionProcessed` workaround
///      pattern from A2/A3 for the duplicate-revert assertion — but here
///      it's actually the FIRST-class form since the spec calls for the
///      duplicate to be a `markBridgeActionProcessed` call regardless of the
///      first helper. `markBridgeActionProcessed` has no precompile
///      staticcalls (verified at HyperCore.sol:322-337), so the Foundry
///      expectRevert + parse-with-staticcall quirk from B1 doesn't fire here.
contract VHCIdempotencyTest is BaseSimulatorTest {
    using SafeCast for uint256;

    uint32 internal constant SPOT_INDEX = 1;
    uint64 internal constant BASE_TOKEN = 1;
    uint64 internal constant QUOTE_TOKEN = 0;

    uint64 internal constant PRICE_100 = 100e8;
    uint64 internal constant ORDER_SIZE = uint64(2e8);

    address internal alice = makeAddr("alice");

    function setUp() public override {
        super.setUp();

        _registerSpotMarket();

        CoreSimulatorLib.forceAccountActivation(alice);
        CoreSimulatorLib.forceSpotBalance(alice, QUOTE_TOKEN, 2_000_000e8);
        CoreSimulatorLib.forceSpotBalance(alice, BASE_TOKEN, 5_000e8);

        _setSpotPxNormalized(PRICE_100);
        CoreSimulatorLib.setCoreWriterQueueMode();
    }

    /// @notice Focused `markBridgeActionProcessed` duplicate-mark test: the
    ///         first call succeeds and writes terminal state; the second call
    ///         with the same actionId reverts `ActionAlreadyProcessed`. Pins
    ///         the idempotency guard inside `markBridgeActionProcessed`
    ///         distinct from the multi-step `test_level2_canceledOrder` flow.
    /// @dev catches: removing or weakening the `_ensureNotProcessed(actionId)`
    ///      guard at HyperCore.markBridgeActionProcessed:330 (e.g., dropping
    ///      the call entirely, or changing `if (processedActions[id]) revert`
    ///      to `if (false) revert`). Under such mutation, the duplicate mark
    ///      would silently succeed and overwrite `orderOutcomes[cloid]` with
    ///      the second call's (status, reason). The test asserts the second
    ///      call reverts at the guard before reaching the outcome write.
    function test_markBridgeActionProcessed_RevertWhen_DuplicateMark() public {
        uint128 cloid = uint128(7001);
        uint8 status = uint8(HyperCore.BridgeActionStatus.CANCELED);
        uint8 reason = uint8(HyperCore.BridgeReasonCode.ORDER_NOT_FOUND);

        _queueSpotOrder(alice, true, PRICE_100, ORDER_SIZE, cloid);
        CoreWriterSim.QueuedAction memory action = _consumeSingleAction();

        CoreSimulatorLib.markBridgeActionProcessed(action.actionId, status, reason, action.l1Block, cloid);

        assertEq(hyperCore.processedActions(action.actionId), true, "1st mark flipped processedActions");
        (uint8 status1, uint8 reason1, uint64 l1Block1, uint64 filledAmount1, uint64 executionPrice1) =
            hyperCore.getOrderOutcome(cloid);
        assertEq(status1, status, "1st mark wrote status");
        assertEq(reason1, reason, "1st mark wrote reason");
        assertEq(l1Block1, action.l1Block, "1st mark wrote l1Block");
        assertEq(filledAmount1, 0, "1st mark wrote filledAmount=0 (markBridgeActionProcessed hardcodes)");
        assertEq(executionPrice1, 0, "1st mark wrote executionPrice=0 (markBridgeActionProcessed hardcodes)");

        vm.expectRevert(abi.encodeWithSelector(HyperCore.ActionAlreadyProcessed.selector, action.actionId));
        CoreSimulatorLib.markBridgeActionProcessed(action.actionId, status, reason, action.l1Block, cloid);
    }

    /// @notice Cross-helper duplicate-revert test: `applyFilledSpotOrder`
    ///         (which routes through `applyBridgeActionResult`'s
    ///         `_ensureNotProcessed` guard at HyperCore.sol:171) followed by
    ///         `markBridgeActionProcessed` on the same actionId reverts
    ///         `ActionAlreadyProcessed`. Pins that the idempotency guard is
    ///         per-actionId, not per-helper — the second helper consults the
    ///         same `processedActions` set as the first.
    /// @dev catches: making the idempotency guard helper-specific instead of
    ///      actionId-specific (e.g., a mutation that introduces a
    ///      `processedByMark` set separate from `processedByApply` — under
    ///      that mutation, the cross-helper duplicate would silently succeed
    ///      because `markBridgeActionProcessed` would consult an empty
    ///      `processedByMark` set while the first helper's apply lives in a
    ///      separate `processedByApply` set). The test asserts the
    ///      per-actionId invariant by exercising the cross-helper path with
    ///      `applyBridgeActionResult` first, `markBridgeActionProcessed`
    ///      second.
    function test_crossHelper_RevertWhen_applyBridgeActionResult_thenMarkBridgeActionProcessed() public {
        uint128 cloid = uint128(7002);

        _queueSpotOrder(alice, true, PRICE_100, ORDER_SIZE, cloid);
        CoreWriterSim.QueuedAction memory action = _consumeSingleAction();

        CoreSimulatorLib.applyFilledSpotOrder(action, PRICE_100);

        assertEq(
            hyperCore.processedActions(action.actionId),
            true,
            "1st helper (applyBridgeActionResult) flipped processedActions"
        );
        (uint8 status1, uint8 reason1,, uint64 filledAmount1, uint64 executionPrice1) = hyperCore.getOrderOutcome(cloid);
        assertEq(status1, uint8(HyperCore.BridgeActionStatus.FILLED), "1st apply wrote FILLED status");
        assertEq(reason1, uint8(HyperCore.BridgeReasonCode.NONE), "FILLED carries no reason");
        assertEq(filledAmount1, ORDER_SIZE, "1st apply wrote filledAmount = order size");
        assertEq(executionPrice1, PRICE_100, "1st apply wrote executionPrice");

        vm.expectRevert(abi.encodeWithSelector(HyperCore.ActionAlreadyProcessed.selector, action.actionId));
        CoreSimulatorLib.markBridgeActionProcessed(
            action.actionId,
            uint8(HyperCore.BridgeActionStatus.CANCELED),
            uint8(HyperCore.BridgeReasonCode.ORDER_NOT_FOUND),
            action.l1Block,
            cloid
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
        return actions[0];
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
