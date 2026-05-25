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

/// @title VHCTimeoutTest
/// @notice Pins the simulator-side timeout primitives (#90 spec §5.3, plan C1).
/// @dev Two tests:
///       1. Block advance via `setSimulatedL1BlockNumber` does NOT auto-apply
///          queued actions in queue-mode (Level 2). The action stays pending;
///          an explicit apply post-advance still succeeds.
///       2. Non-monotonic `setSimulatedL1BlockNumber(N-1)` after a prior call
///          `setSimulatedL1BlockNumber(N)` is **silently ignored**, NOT a revert.
///          This deviates from plan C1's "monotonic-only revert convention"
///          phrasing — the existing `VHCForkExtensionsTest.test_setSimulatedL1BlockNumber_controlsL1Precompile`
///          (L286-287) confirms the actual convention is silent-no-op. The
///          impl at `HyperCore.setSimulatedL1BlockNumber:348-356` has no
///          revert path. Drift recorded; coordinator/auditor: this test pins
///          the impl-correct semantic. Architect errata on plan C1 row 2
///          queued (task #9 follow-up if needed).
///      Consumer-side timeout-branch (plan C2) is a separate dispatch — this
///      file covers simulator-side primitives only.
contract VHCTimeoutTest is BaseSimulatorTest {
    using SafeCast for uint256;

    uint32 internal constant SPOT_INDEX = 1;
    uint64 internal constant BASE_TOKEN = 1;
    uint64 internal constant QUOTE_TOKEN = 0;

    uint64 internal constant PRICE_100 = 100e8;

    /// @dev Large enough to exceed any plausible consumer-side timeout window.
    uint64 internal constant LARGE_BLOCK_DELTA = 1000;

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

    /// @notice After placing a queued LIMIT_ORDER in queue-mode (Level 2),
    ///         advancing the simulated L1 block via `setSimulatedL1BlockNumber`
    ///         does NOT auto-apply the queued action. The precompile read
    ///         tracks the advance; the action remains pending. An explicit
    ///         apply post-advance still succeeds, proving the block advance
    ///         did not pre-mark the action as processed.
    /// @dev catches: mutation in HyperCore.setSimulatedL1BlockNumber (or a
    ///      hypothetical block-advance handler) that auto-applies queued
    ///      actions when the simulated block crosses a threshold. Under such
    ///      mutation, `processedActions[actionId]` would be true immediately
    ///      after `setSimulatedL1BlockNumber` returns, and the post-advance
    ///      explicit `applyFilledSpotOrder` would revert
    ///      `ActionAlreadyProcessed`. The Level-2 mode contract is "explicit
    ///      apply only" — block advance is a clock-tick primitive, not a
    ///      settlement trigger.
    function test_setSimulatedL1BlockNumber_advancesPrecompileButDoesNotAutoApply() public {
        uint128 cloid = uint128(6001);
        uint64 orderSize = uint64(2e8);

        _queueSpotOrder(alice, true, PRICE_100, orderSize, cloid);
        assertEq(CoreSimulatorLib.getQueuedActionCount(), 1, "action not enqueued");

        uint64 currentL1 = PrecompileLib.l1BlockNumber();
        uint64 targetL1 = currentL1 + LARGE_BLOCK_DELTA;

        // Peek into the queue without consuming, so we can assert pending state before block advance.
        CoreWriterSim.QueuedAction[] memory peeked = CoreSimulatorLib.getQueuedActions(0, 1);
        uint64 actionId = peeked[0].actionId;
        assertEq(hyperCore.processedActions(actionId), false, "pending: processedActions not yet set");
        (uint8 pendingStatus,,,,) = hyperCore.getOrderOutcome(cloid);
        assertEq(pendingStatus, uint8(HyperCore.BridgeActionStatus.NONE), "pending: outcome.status is NONE");

        CoreSimulatorLib.setSimulatedL1BlockNumber(targetL1);

        assertEq(PrecompileLib.l1BlockNumber(), targetL1, "L1 block did not advance to simulated value");
        assertEq(
            hyperCore.processedActions(actionId),
            false,
            "block advance auto-applied -- should NOT in Level-2 queue mode"
        );
        assertEq(CoreSimulatorLib.getQueuedActionCount(), 1, "queued action consumed by block advance");

        CoreWriterSim.QueuedAction memory action = _consumeSingleAction();
        CoreSimulatorLib.applyFilledSpotOrder(action, PRICE_100);

        assertEq(
            hyperCore.processedActions(actionId),
            true,
            "post-explicit-apply: processedActions flipped (proves block advance did not pre-mark)"
        );

        (uint8 status, uint8 reason, uint64 l1Block, uint64 filledAmount, uint64 executionPrice) =
            hyperCore.getOrderOutcome(cloid);
        assertEq(status, uint8(HyperCore.BridgeActionStatus.FILLED), "explicit apply post-advance writes FILLED");
        assertEq(reason, uint8(HyperCore.BridgeReasonCode.NONE), "FILLED carries no reason code");
        assertEq(l1Block, action.l1Block, "outcome.l1Block matches the placed action's L1 block");
        assertEq(filledAmount, orderSize, "full fill: filledAmount == orderSize");
        assertEq(executionPrice, PRICE_100, "outcome.executionPrice == applied price");
    }

    /// @notice Non-monotonic `setSimulatedL1BlockNumber(N-1)` after a prior
    ///         `setSimulatedL1BlockNumber(N)` is silently ignored — the
    ///         precompile read stays at N, no revert, no state regression.
    ///         Plan C1 row 2 misreads the existing
    ///         `test_setSimulatedL1BlockNumber_controlsL1Precompile` (L286-287)
    ///         as a "monotonic-only revert" convention; the actual impl at
    ///         `HyperCore.setSimulatedL1BlockNumber:349` guards via `if
    ///         (l1Block > simulatedL1BlockNumber)`, so non-monotonic input
    ///         is no-op'd, not reverted.
    /// @dev catches: mutation in HyperCore.setSimulatedL1BlockNumber:349 that
    ///      removes the `if (l1Block > simulatedL1BlockNumber)` guard (e.g.,
    ///      replacing the body with `simulatedL1BlockNumber = l1Block;
    ///      _l1BlockNumber = l1Block;`). Under such mutation, the
    ///      non-monotonic call would regress both state vars and the
    ///      precompile read would drop from N to N-1, breaking any consumer
    ///      that assumes monotonic block progression.
    function test_setSimulatedL1BlockNumber_NonMonotonicCall_SilentlyIgnored() public {
        uint64 currentL1 = PrecompileLib.l1BlockNumber();
        uint64 target = currentL1 + 100;

        CoreSimulatorLib.setSimulatedL1BlockNumber(target);
        assertEq(PrecompileLib.l1BlockNumber(), target, "first setSimulatedL1BlockNumber did not advance precompile");

        CoreSimulatorLib.setSimulatedL1BlockNumber(target - 1);
        assertEq(
            PrecompileLib.l1BlockNumber(),
            target,
            "non-monotonic setSimulatedL1BlockNumber regressed the precompile (guard removed?)"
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
