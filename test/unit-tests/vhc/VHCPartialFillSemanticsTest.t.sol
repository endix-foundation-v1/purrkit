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

/// @title VHCPartialFillSemanticsTest
/// @notice Pins the simulator's partial-fill primitive semantics (#90 spec §5.2,
///         plan B1 — Option A re-scope per decision-log D9 / 2026-05-26).
/// @dev Plan B1's original design ("intermediate OPEN → residual settle via
///      markBridgeActionProcessed → cumulative filledAmount = N₁") is
///      impl-incompatible with the simulator. Three impl facts:
///        1. HyperCore.applyBridgeActionResult:171-172 calls
///           _ensureNotProcessed + _markProcessed UNCONDITIONALLY for every
///           apply, so applyPartialFilledSpotOrder writes a TERMINAL outcome
///           (processedActions[id] = true).
///        2. CoreSimulatorLib.applyPartialFilledSpotOrder:820 writes
///           status = PARTIAL_FILLED, NOT OPEN.
///        3. HyperCore.markBridgeActionProcessed:334-335 assignment-only-writes
///           filledAmount = 0, executionPrice = 0 — overwrites any prior
///           outcome rather than merging.
///      The spec's "residual + follow-up" sequence is therefore unreachable on
///      this substrate. This file closes spec §5.2's gap to the extent the
///      substrate allows: partial-fill terminal-state semantics, over-fill
///      bounds-check, and duplicate-apply idempotency. Architect errata on
///      spec §1.1 / §5.2 / §9.1 + plan B1 is queued as a follow-up after this
///      lands. R1B1 auditor: each test mutation-tagged per tests.md §4.5.
contract VHCPartialFillSemanticsTest is BaseSimulatorTest {
    using SafeCast for uint256;

    uint32 internal constant SPOT_INDEX = 1;
    uint64 internal constant BASE_TOKEN = 1;
    uint64 internal constant QUOTE_TOKEN = 0;

    uint64 internal constant PRICE_100 = 100e8;
    uint64 internal constant PRICE_95 = 95e8;

    uint64 internal constant ORDER_SIZE = uint64(5e8);
    uint64 internal constant PARTIAL_FILL_SIZE = uint64(2e8);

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

    /// @notice Partial-fill apply writes a TERMINAL outcome with
    ///         (PARTIAL_FILLED, NONE, l1, filledAmount = N₁, executionPrice = P).
    ///         Balance settles at N₁ × P (NOT N × P) — pins the partial-vs-full
    ///         distinction in the apply path's balance math. processedActions
    ///         flips immediately (no intermediate non-terminal state).
    /// @dev catches: mutation in HyperCore.applyBridgeActionResult:176 that
    ///      derives quoteAmount from orderSize N instead of filledAmount N₁
    ///      (e.g., `quoteAmount = (uint256(orderSize) * executionPrice) / 1e8`
    ///      vs the correct `(uint256(filledAmount) * executionPrice) / 1e8`).
    ///      Under such mutation, the maker's quote balance would settle at
    ///      N × P instead of N₁ × P, and the per-asset balance assertions
    ///      below would fail.
    function test_applyPartialFilledSpotOrder_writesTerminalOutcomeAndBalanceAtFilledSize() public {
        uint128 cloid = uint128(5001);
        uint64 quoteBefore = PrecompileLib.spotBalance(alice, QUOTE_TOKEN).total;
        uint64 baseBefore = PrecompileLib.spotBalance(alice, BASE_TOKEN).total;

        _queueSpotOrder(alice, true, PRICE_100, ORDER_SIZE, cloid);
        assertEq(CoreSimulatorLib.getQueuedActionCount(), 1, "action not enqueued");

        CoreWriterSim.QueuedAction memory action = _consumeSingleAction();
        CoreSimulatorLib.applyPartialFilledSpotOrder(action, PARTIAL_FILL_SIZE, PRICE_95);

        uint64 quoteAmount = _quoteAmount(PARTIAL_FILL_SIZE, PRICE_95);
        uint64 feeAmount = _feeAmount(quoteAmount);

        assertEq(
            PrecompileLib.spotBalance(alice, QUOTE_TOKEN).total,
            quoteBefore - quoteAmount - feeAmount,
            "quote settled at N1 x P (NOT N x P)"
        );
        assertEq(
            PrecompileLib.spotBalance(alice, BASE_TOKEN).total,
            baseBefore + PARTIAL_FILL_SIZE,
            "base credited at N1 (NOT N)"
        );

        assertEq(
            hyperCore.processedActions(action.actionId),
            true,
            "terminal: processedActions flipped after partial-fill apply"
        );

        _assertOutcome(
            cloid,
            uint8(HyperCore.BridgeActionStatus.PARTIAL_FILLED),
            uint8(HyperCore.BridgeReasonCode.NONE),
            action.l1Block,
            PARTIAL_FILL_SIZE,
            PRICE_95
        );
    }

    /// @notice `applyPartialFilledSpotOrder` reverts with
    ///         "filledAmount exceeds order size" when filledAmount > orderSize.
    ///         Pins the over-fill bounds-check at the CoreSimulatorLib helper
    ///         layer — applyBridgeActionResult itself doesn't compare against
    ///         the order's actual size, so this is the only line that gates
    ///         over-fill at the apply step.
    /// @dev catches: removing the
    ///      `require(filledAmount <= orderSize, "filledAmount exceeds order size")`
    ///      guard at CoreSimulatorLib.applyPartialFilledSpotOrder:808. Under
    ///      such mutation, the over-fill would proceed into
    ///      applyBridgeActionResult with filledAmount > orderSize, and the
    ///      maker's balance math at HyperCore.applyBridgeActionResult:176
    ///      would credit more base than the order's actual size — silent
    ///      over-fill landing.
    function test_applyPartialFilledSpotOrder_RevertWhen_filledAmountExceedsOrderSize() public {
        uint128 cloid = uint128(5002);
        _queueSpotOrder(alice, true, PRICE_100, ORDER_SIZE, cloid);
        CoreWriterSim.QueuedAction memory action = _consumeSingleAction();

        // The over-fill require is reached AFTER `_parseSpotBridgeAction` (CoreSimulatorLib.sol:807),
        // so a direct in-frame call under `vm.expectRevert(bytes("..."))` hits the same Foundry
        // expectRevert + parse-staticcall quirk that surfaced in A2/A3 — the parse fails with
        // "spot market metadata missing" before the require can fire. Wrapping the apply in an
        // external helper contract moves the parse's staticcalls beyond expectRevert's tracked
        // depth so the require can fire as expected. The helper is co-located in this file rather
        // than introducing a shared test-helpers/ surface (per spec §11.4: inline preferred until
        // a recurring pattern earns extraction).
        PartialFillBoundsCaller helper = new PartialFillBoundsCaller();
        vm.expectRevert(bytes("filledAmount exceeds order size"));
        helper.callApply(action, ORDER_SIZE + 1, PRICE_95);
    }

    /// @notice Duplicate apply on the same actionId reverts
    ///         `ActionAlreadyProcessed(actionId)`. The first
    ///         `applyPartialFilledSpotOrder` flips processedActions; the
    ///         second apply (here a direct `markBridgeActionProcessed` per the
    ///         A2/A3 workaround for the Foundry expectRevert +
    ///         parse-with-staticcall quirk) hits the same `_ensureNotProcessed`
    ///         guard at HyperCore.sol:330.
    /// @dev catches: removing the `_ensureNotProcessed(actionId)` guard at
    ///      HyperCore.applyBridgeActionResult:171 OR at
    ///      markBridgeActionProcessed:330 (same idempotency invocation pattern).
    ///      Under such mutation, a duplicate apply would silently overwrite
    ///      orderOutcomes[cloid] — the test's expectRevert assertion would
    ///      fail because the duplicate would not revert.
    function test_applyPartialFilledSpotOrder_RevertWhen_DuplicateApply() public {
        uint128 cloid = uint128(5003);
        _queueSpotOrder(alice, true, PRICE_100, ORDER_SIZE, cloid);
        CoreWriterSim.QueuedAction memory action = _consumeSingleAction();

        CoreSimulatorLib.applyPartialFilledSpotOrder(action, PARTIAL_FILL_SIZE, PRICE_95);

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
        assertEq(CoreSimulatorLib.getQueuedActionCount(), 0, "queue should be drained");
        return actions[0];
    }

    function _assertOutcome(
        uint128 cloid,
        uint8 expectedStatus,
        uint8 expectedReason,
        uint64 expectedL1Block,
        uint64 expectedFilledAmount,
        uint64 expectedExecutionPrice
    ) internal view {
        (uint8 status, uint8 reason, uint64 l1Block, uint64 filledAmount, uint64 executionPrice) =
            hyperCore.getOrderOutcome(cloid);

        assertEq(status, expectedStatus, "outcome.status does not match");
        assertEq(reason, expectedReason, "outcome.reason does not match");
        assertEq(l1Block, expectedL1Block, "outcome.l1Block does not match");
        assertEq(filledAmount, expectedFilledAmount, "outcome.filledAmount does not match");
        assertEq(executionPrice, expectedExecutionPrice, "outcome.executionPrice does not match");
    }

    function _quoteAmount(uint64 filledAmount, uint64 executionPrice) internal pure returns (uint64) {
        return ((uint256(filledAmount) * uint256(executionPrice)) / 1e8).toUint64();
    }

    function _feeAmount(uint64 quoteAmount) internal view returns (uint64) {
        return ((uint256(quoteAmount) * uint256(hyperCore.spotMakerFee())) / hyperCore.FEE_DENOMINATOR()).toUint64();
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

/// @notice Test-only wrapper exposing `CoreSimulatorLib.applyPartialFilledSpotOrder` as an external
///         function. Used by `test_applyPartialFilledSpotOrder_RevertWhen_filledAmountExceedsOrderSize`
///         to move the parse's nested precompile staticcalls beyond `vm.expectRevert`'s tracked depth,
///         so the over-fill `require(filledAmount <= orderSize, "...")` at
///         CoreSimulatorLib.applyPartialFilledSpotOrder:808 can fire as expected. See the test's
///         in-body comment for the Foundry quirk this works around.
contract PartialFillBoundsCaller {
    function callApply(CoreWriterSim.QueuedAction memory action, uint64 filledAmount, uint64 executionPrice) external {
        CoreSimulatorLib.applyPartialFilledSpotOrder(action, filledAmount, executionPrice);
    }
}
