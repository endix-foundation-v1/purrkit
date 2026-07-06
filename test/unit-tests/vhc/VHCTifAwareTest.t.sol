// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {PrecompileLib} from "../../../src/PrecompileLib.sol";
import {CoreWriterLib} from "../../../src/CoreWriterLib.sol";
import {HLConstants} from "../../../src/common/HLConstants.sol";
import {BaseSimulatorTest} from "../../BaseSimulatorTest.sol";
import {CoreSimulatorLib} from "../../simulation/CoreSimulatorLib.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

/**
 * @title VHCTifAwareTest
 * @notice Tier-1 auto-apply must honour the order's time-in-force (TIF).
 *
 * Real HyperCore CANCELS a non-crossing IOC order (immediate-or-cancel) — it never
 * rests. The simulator's Tier-1 auto-apply path historically DISCARDED the TIF
 * (`_decodeSpotLimitOrderPayload`) and deferred every non-crossing order GTC-style,
 * so a non-crossing IOC would wrongly fill on a later block once the price moved.
 *
 * Intent (not impl-derived): a non-crossing IOC is dropped; a non-crossing GTC rests
 * and fills once it crosses. The GTC case is the control that proves the fix does not
 * regress resting orders.
 */
contract VHCTifAwareTest is BaseSimulatorTest {
    using SafeCast for uint256;

    uint32 internal constant SPOT_INDEX = 1;
    uint64 internal constant BASE_TOKEN = 1;
    uint64 internal constant QUOTE_TOKEN = 0;

    /// @dev Normalized 8-dec human prices (for `_setSpotPxNormalized` only).
    uint64 internal constant PRICE_100 = 100e8;
    uint64 internal constant PRICE_110 = 110e8;
    uint64 internal constant PRICE_95 = 95e8;

    /// @dev HL wire limits for szDecimals=8 ($100 human → wire 100, not 100e8).
    uint64 internal constant WIRE_LIMIT_100 = 100;

    address internal alice = makeAddr("alice");

    function setUp() public override {
        super.setUp();
        _registerSpotMarket();

        CoreSimulatorLib.forceAccountActivation(alice);
        CoreSimulatorLib.forceSpotBalance(alice, QUOTE_TOKEN, 1_000_000e8);
        CoreSimulatorLib.forceSpotBalance(alice, BASE_TOKEN, 0);
    }

    /// @notice A non-crossing IOC buy must be cancelled — it must NOT fill on a later
    ///         block after the price moves into range.
    /// @dev catches: removing the `if (tif != HLConstants.LIMIT_ORDER_TIF_IOC)` guard before
    ///      `_deferOrder` in `_tryApplySpotLimitOrderAction` — a non-crossing IOC would then defer
    ///      GTC-style and wrongly fill once the price crosses on a later block.
    function test_tifAware_iocNonCrossing_isCancelledNotDeferred() public {
        _setSpotPxNormalized(PRICE_110); // spot 110; buy @100 does not cross
        uint64 baseBefore = PrecompileLib.spotBalance(alice, BASE_TOKEN).total;

        _placeBuy(HLConstants.LIMIT_ORDER_TIF_IOC, WIRE_LIMIT_100, 1e8, 1);
        CoreSimulatorLib.nextBlock(); // IOC non-crossing → cancel (today: wrongly defers)

        _setSpotPxNormalized(PRICE_95); // spot 95; buy @100 now WOULD cross
        CoreSimulatorLib.nextBlock();

        uint64 baseAfter = PrecompileLib.spotBalance(alice, BASE_TOKEN).total;
        assertEq(baseAfter, baseBefore, "IOC must be cancelled, not rested-and-filled on a later block");
    }

    /// @notice Control: a non-crossing GTC buy rests and fills once it crosses.
    /// @dev catches: making the non-crossing drop unconditional (dropping GTC orders too, not just IOC)
    ///      in `_tryApplySpotLimitOrderAction` — a non-crossing GTC would be cancelled and never fill.
    function test_tifAware_gtcNonCrossing_defersThenFills() public {
        _setSpotPxNormalized(PRICE_110); // spot 110; buy @100 does not cross
        uint64 baseBefore = PrecompileLib.spotBalance(alice, BASE_TOKEN).total;

        _placeBuy(HLConstants.LIMIT_ORDER_TIF_GTC, WIRE_LIMIT_100, 1e8, 2);
        CoreSimulatorLib.nextBlock(); // GTC non-crossing → rests
        assertEq(
            PrecompileLib.spotBalance(alice, BASE_TOKEN).total,
            baseBefore,
            "GTC must not fill while non-crossing"
        );

        _setSpotPxNormalized(PRICE_95); // spot 95; buy @100 now crosses
        CoreSimulatorLib.nextBlock();
        assertGt(
            PrecompileLib.spotBalance(alice, BASE_TOKEN).total,
            baseBefore,
            "GTC must fill once it crosses"
        );
    }

    /// @notice The normal path: a crossing IOC fills immediately (the change must not break this).
    /// @dev catches: applying the IOC cancel before the crossing check in
    ///      `_tryApplySpotLimitOrderAction` (i.e. dropping a CROSSING IOC) — the crossing IOC would
    ///      fail to fill immediately.
    function test_tifAware_iocCrossing_fillsImmediately() public {
        _setSpotPxNormalized(PRICE_95); // spot 95; buy @100 crosses
        uint64 baseBefore = PrecompileLib.spotBalance(alice, BASE_TOKEN).total;

        _placeBuy(HLConstants.LIMIT_ORDER_TIF_IOC, WIRE_LIMIT_100, 1e8, 3);
        CoreSimulatorLib.nextBlock();

        assertGt(
            PrecompileLib.spotBalance(alice, BASE_TOKEN).total,
            baseBefore,
            "a crossing IOC must fill immediately"
        );
    }

    /*//////////////////////////////////////////////////////////////
                                HELPERS
    //////////////////////////////////////////////////////////////*/

    function _placeBuy(uint8 tif, uint64 limitPx, uint64 sz, uint128 cloid) internal {
        vm.prank(alice);
        CoreWriterLib.placeLimitOrder(uint32(10000 + SPOT_INDEX), true, limitPx, sz, false, tif, cloid);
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
