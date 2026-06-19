// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {PrecompileLib} from "../../../src/PrecompileLib.sol";
import {CoreWriterLib} from "../../../src/CoreWriterLib.sol";
import {HLConstants} from "../../../src/common/HLConstants.sol";
import {BaseSimulatorTest} from "../../BaseSimulatorTest.sol";
import {CoreSimulatorLib} from "../../simulation/CoreSimulatorLib.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

/**
 * @title VHCLotRejectTest
 * @notice Opt-in lot-rejection: real HyperCore REJECTS an order whose size is not lot-aligned
 *         (`10^(8-szDec)` in 8-dec size units) or whose notional is below the $10 minimum — it never
 *         auto-rounds. Default-off so the 42 consumers are unaffected; a scenario opts in to prove
 *         Endix submits aligned, above-minimum orders.
 *
 * Intent: with the gate on, an unaligned or sub-$10 order settles as a zero-delta REJECT; an aligned,
 * above-minimum order fills as normal. With the gate off (default), behaviour is unchanged.
 */
contract VHCLotRejectTest is BaseSimulatorTest {
    using SafeCast for uint256;

    uint32 internal constant SPOT_INDEX = 1;
    uint64 internal constant BASE_TOKEN = 1; // szDecimals 2 -> lot (8-dec) = 10^6
    uint64 internal constant QUOTE_TOKEN = 0;

    uint64 internal constant PRICE_100 = 100e8; // normalized; buy @100 vs spot 100 crosses
    uint8 internal constant REJECTED = 5; // HyperCore.BridgeActionStatus.REJECTED
    uint8 internal constant FILLED = 1;

    address internal alice = makeAddr("alice");

    function setUp() public override {
        super.setUp();
        _registerSpotMarket();
        CoreSimulatorLib.forceAccountActivation(alice);
        CoreSimulatorLib.forceSpotBalance(alice, QUOTE_TOKEN, 1_000_000e8);
        CoreSimulatorLib.forceSpotBalance(alice, BASE_TOKEN, 0);
        CoreSimulatorLib.setSpotPx(SPOT_INDEX, PRICE_100 / uint64(10) ** 2); // raw px (szDec=2)
    }

    /// @notice An unaligned size (above the $10 minimum) is rejected as a zero-delta REJECT.
    function test_lotReject_unalignedSize_rejected() public {
        CoreSimulatorLib.setLotRejectEnabled(true);
        uint64 baseBefore = PrecompileLib.spotBalance(alice, BASE_TOKEN).total;

        // 1.55e7 is NOT a multiple of the lot 1e6; notional = 1.55e7 * 100 / 1 = $15.5 (> $10).
        _placeIocBuy(PRICE_100, 15_500_000, 1);
        CoreSimulatorLib.nextBlock();

        assertEq(PrecompileLib.spotBalance(alice, BASE_TOKEN).total, baseBefore, "unaligned order must not fill");
        (uint8 status,,,,) = hyperCore.getOrderOutcome(1);
        assertEq(status, REJECTED, "unaligned order must settle REJECTED");
    }

    /// @notice An aligned, above-minimum order fills normally even with the gate on.
    function test_lotReject_alignedAboveMin_fills() public {
        CoreSimulatorLib.setLotRejectEnabled(true);
        uint64 baseBefore = PrecompileLib.spotBalance(alice, BASE_TOKEN).total;

        _placeIocBuy(PRICE_100, 20_000_000, 2); // 2e7 = 20 lots; notional $20
        CoreSimulatorLib.nextBlock();

        assertGt(PrecompileLib.spotBalance(alice, BASE_TOKEN).total, baseBefore, "aligned order must fill");
        (uint8 status,,,,) = hyperCore.getOrderOutcome(2);
        assertEq(status, FILLED, "aligned order must settle FILLED");
    }

    /// @notice An aligned order below the $10 minimum notional is rejected.
    function test_lotReject_belowMinNotional_rejected() public {
        CoreSimulatorLib.setLotRejectEnabled(true);
        uint64 baseBefore = PrecompileLib.spotBalance(alice, BASE_TOKEN).total;

        _placeIocBuy(PRICE_100, 1_000_000, 3); // 1 lot; notional = 1e6 * 100 / 1e8... = $1 (< $10)
        CoreSimulatorLib.nextBlock();

        assertEq(PrecompileLib.spotBalance(alice, BASE_TOKEN).total, baseBefore, "sub-$10 order must not fill");
        (uint8 status,,,,) = hyperCore.getOrderOutcome(3);
        assertEq(status, REJECTED, "sub-$10 order must settle REJECTED");
    }

    /// @notice Default-off control: an unaligned order fills when the gate is disabled (preserves the 42 consumers).
    function test_lotReject_disabledByDefault_unalignedFills() public {
        // setLotRejectEnabled NOT called → default false
        uint64 baseBefore = PrecompileLib.spotBalance(alice, BASE_TOKEN).total;

        _placeIocBuy(PRICE_100, 15_500_000, 4);
        CoreSimulatorLib.nextBlock();

        assertGt(
            PrecompileLib.spotBalance(alice, BASE_TOKEN).total,
            baseBefore,
            "with the gate off, an unaligned order fills as before"
        );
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
