// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {PrecompileLib} from "../../../src/PrecompileLib.sol";
import {CoreWriterLib} from "../../../src/CoreWriterLib.sol";
import {HLConstants} from "../../../src/common/HLConstants.sol";
import {BaseSimulatorTest} from "../../BaseSimulatorTest.sol";
import {CoreSimulatorLib} from "../../simulation/CoreSimulatorLib.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

/**
 * @title VHCWireCrossingTest
 * @notice Tier-1 crossing must compare wire limitPx vs wire readSpotPx (not scaled quotePx).
 *
 * F1 catalogue IPE uses production-scale wire limits (e.g. HYPE szDec=2, mid $10, +5% slippage
 * → wire limit 10_500_000). Comparing wire limit to scaled spot (1_000_000_000) never crosses.
 */
contract VHCWireCrossingTest is BaseSimulatorTest {
    using SafeCast for uint256;

    uint32 internal constant SPOT_INDEX = 107;
    uint64 internal constant BASE_TOKEN = 150;
    uint64 internal constant QUOTE_TOKEN = 0;

    /// @dev Catalogue HYPE: norm mid $10 = 1e9; raw wire mid = 10_000_000 (szDec=2).
    uint64 internal constant WIRE_MID = 10_000_000;
    /// @dev +5% slippage wire limit (F1 IPE default).
    uint64 internal constant WIRE_LIMIT_PLUS_5PCT = 10_500_000;
    uint64 internal constant WIRE_LIMIT_BELOW_MID = 9_500_000;

    address internal alice = makeAddr("alice");

    function setUp() public override {
        super.setUp();
        _registerHypeLikeSpotMarket();

        CoreSimulatorLib.forceAccountActivation(alice);
        CoreSimulatorLib.forceSpotBalance(alice, QUOTE_TOKEN, 1_000_000e8);
        CoreSimulatorLib.forceSpotBalance(alice, BASE_TOKEN, 0);

        CoreSimulatorLib.setSpotPx(SPOT_INDEX, WIRE_MID);
    }

    /// @notice Production-scale wire limit crosses wire mid and fills on nextBlock.
    function test_wireCrossing_hypeLikeIocBuy_fillsAtCatalogueLimit() public {
        uint64 baseBefore = PrecompileLib.spotBalance(alice, BASE_TOKEN).total;
        uint64 qty = 47_000_000;

        vm.prank(alice);
        CoreWriterLib.placeLimitOrder(
            uint32(10000 + SPOT_INDEX),
            true,
            WIRE_LIMIT_PLUS_5PCT,
            qty,
            false,
            HLConstants.LIMIT_ORDER_TIF_IOC,
            1
        );
        CoreSimulatorLib.nextBlock();

        assertGt(
            PrecompileLib.spotBalance(alice, BASE_TOKEN).total,
            baseBefore,
            "wire limit must cross wire mid and fill"
        );
    }

    /// @notice Wire limit below wire mid must not fill (IOC cancel / no defer fill).
    function test_wireCrossing_limitBelowWireMid_noFill() public {
        uint64 baseBefore = PrecompileLib.spotBalance(alice, BASE_TOKEN).total;

        vm.prank(alice);
        CoreWriterLib.placeLimitOrder(
            uint32(10000 + SPOT_INDEX),
            true,
            WIRE_LIMIT_BELOW_MID,
            47_000_000,
            false,
            HLConstants.LIMIT_ORDER_TIF_IOC,
            2
        );
        CoreSimulatorLib.nextBlock();

        assertEq(
            PrecompileLib.spotBalance(alice, BASE_TOKEN).total,
            baseBefore,
            "non-crossing IOC must not fill"
        );
    }

    function _registerHypeLikeSpotMarket() internal {
        uint64[] memory empty = new uint64[](0);

        hyperCore.registerToken(
            QUOTE_TOKEN,
            PrecompileLib.TokenInfo({
                name: "USDC",
                spots: empty,
                deployerTradingFeeShare: 0,
                deployer: address(0),
                evmContract: address(0),
                szDecimals: 0,
                weiDecimals: 8,
                evmExtraWeiDecimals: 0
            })
        );
        hyperCore.registerToken(
            BASE_TOKEN,
            PrecompileLib.TokenInfo({
                name: "HYPE",
                spots: empty,
                deployerTradingFeeShare: 0,
                deployer: address(0),
                evmContract: address(0),
                szDecimals: 2,
                weiDecimals: 8,
                evmExtraWeiDecimals: 0
            })
        );
        hyperCore.registerSpotMarket(
            SPOT_INDEX,
            PrecompileLib.SpotInfo({name: "@107", tokens: [BASE_TOKEN, QUOTE_TOKEN]})
        );
    }
}
