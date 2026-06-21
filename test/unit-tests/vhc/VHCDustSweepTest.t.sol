// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {PrecompileLib} from "../../../src/PrecompileLib.sol";
import {BaseSimulatorTest} from "../../BaseSimulatorTest.sol";
import {CoreSimulatorLib} from "../../simulation/CoreSimulatorLib.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

/**
 * @title VHCDustSweepTest
 * @notice The offline dust-sweep mechanism (`sweepDust`) reproduces HyperCore's per-account
 *         dust handling so a scenario can test Endix's reaction to a sweep of its OWN balances.
 *
 * Real HyperCore (daily 00:00 UTC): a balance below 1 lot (`10^(weiDec-szDec)`) AND worth <= $1 is
 * swept — market-sold, the holder credited USDC, the sub-lot remainder burned. The cross-user
 * aggregation / weighted redistribution / exact schedule / one-sided-book skip are live-chain
 * (testnet) residuals; the per-account balance effect (token -> USDC + burn) is offline-reproducible.
 *
 * Intent (not impl-derived): dust below BOTH thresholds is converted to its market value in USDC
 * (minus the spot fee) and the token zeroed; a non-dust balance is untouched.
 */
contract VHCDustSweepTest is BaseSimulatorTest {
    using SafeCast for uint256;

    uint32 internal constant DUST_SPOT = 2;
    uint64 internal constant DUST_TOKEN = 2; // szDecimals 2, weiDecimals 8 -> lot = 10^6 wei
    uint64 internal constant QUOTE_TOKEN = 0;

    uint64 internal constant LOT = 1e6; // 10^(8-2)
    uint64 internal constant PRICE_1 = 1e8; // normalized price = 1.0

    address internal alice = makeAddr("alice");

    function setUp() public override {
        super.setUp();
        _registerDustMarket();
        CoreSimulatorLib.forceAccountActivation(alice);
        CoreSimulatorLib.setSpotMakerFee(0); // deterministic proceeds; fee path covered elsewhere
        _setDustPxNormalized(PRICE_1);
    }

    /// @notice A sub-lot balance worth <= $1 is swept: token zeroed (burned), market value credited as USDC.
    /// @dev catches: removing the `spot[baseToken] = 0` burn (or the `spot[quoteToken] += proceeds`
    ///      credit) at the end of `sweepDust` — the dust token would not zero / no USDC would be credited.
    function test_dustSweep_subLotUnderOneDollar_sweptToUsdcAndBurned() public {
        uint64 dustBal = 5e5; // < LOT (1e6) AND notional 5e5 (= $0.005) <= $1
        CoreSimulatorLib.forceSpotBalance(alice, DUST_TOKEN, dustBal);
        CoreSimulatorLib.forceSpotBalance(alice, QUOTE_TOKEN, 0);

        uint64 expectedProceeds = _marketValue(dustBal); // fee = 0 (set in setUp)

        CoreSimulatorLib.sweepDust(alice, DUST_SPOT);

        assertEq(PrecompileLib.spotBalance(alice, DUST_TOKEN).total, 0, "sub-lot dust must be burned to zero");
        assertEq(
            PrecompileLib.spotBalance(alice, QUOTE_TOKEN).total,
            expectedProceeds,
            "dust market value must be credited as USDC"
        );
    }

    /// @notice A balance at/above 1 lot is NOT dust — sweepDust must be a no-op.
    /// @dev catches: removing the `bal >= lot` qty-threshold term in the `if (bal >= lot || notional >
    ///      1e8) return;` dust guard — an at/above-1-lot balance worth <= $1 would be wrongly swept.
    function test_dustSweep_atOrAboveLot_isNoOp() public {
        uint64 bal = 2e6; // >= LOT (1e6) -> not sub-lot
        CoreSimulatorLib.forceSpotBalance(alice, DUST_TOKEN, bal);
        CoreSimulatorLib.forceSpotBalance(alice, QUOTE_TOKEN, 0);

        CoreSimulatorLib.sweepDust(alice, DUST_SPOT);

        assertEq(PrecompileLib.spotBalance(alice, DUST_TOKEN).total, bal, "non-dust balance must be untouched");
        assertEq(PrecompileLib.spotBalance(alice, QUOTE_TOKEN).total, 0, "no USDC credited for a non-dust balance");
    }

    /// @notice A sub-lot balance worth MORE than $1 is NOT dust (only the qty threshold met) — no-op.
    /// @dev catches: removing the `notional > 1e8` value-threshold term in the dust guard — a sub-lot
    ///      balance worth more than $1 would be wrongly swept.
    function test_dustSweep_subLotButOverOneDollar_isNoOp() public {
        // bal 9e5 < LOT, but at a high price its value exceeds $1.
        uint64 bal = 9e5;
        _setDustPxNormalized(1000e8); // price 1000 -> notional = 9e5 * 1000 = 9e8 = $9 > $1
        CoreSimulatorLib.forceSpotBalance(alice, DUST_TOKEN, bal);
        CoreSimulatorLib.forceSpotBalance(alice, QUOTE_TOKEN, 0);

        CoreSimulatorLib.sweepDust(alice, DUST_SPOT);

        assertEq(PrecompileLib.spotBalance(alice, DUST_TOKEN).total, bal, "over-$1 sub-lot is not dust");
        assertEq(PrecompileLib.spotBalance(alice, QUOTE_TOKEN).total, 0, "no sweep when notional exceeds $1");
    }

    /// @notice The swept proceeds are credited net of the spot fee (exercises the fee branch).
    /// @dev catches: dropping the `proceeds = notional - fee` subtraction in `sweepDust` — the holder
    ///      would be credited the gross notional instead of the fee-net proceeds.
    function test_dustSweep_creditsProceedsNetOfSpotFee() public {
        CoreSimulatorLib.setSpotMakerFee(400); // 0.04%
        uint64 dustBal = 5e5;
        CoreSimulatorLib.forceSpotBalance(alice, DUST_TOKEN, dustBal);
        CoreSimulatorLib.forceSpotBalance(alice, QUOTE_TOKEN, 0);

        uint64 notional = _marketValue(dustBal);
        uint64 fee = ((uint256(notional) * 400) / 1e6).toUint64();
        assertGt(fee, 0, "fee must be non-zero so this case exercises the fee branch");

        CoreSimulatorLib.sweepDust(alice, DUST_SPOT);

        assertEq(PrecompileLib.spotBalance(alice, DUST_TOKEN).total, 0, "dust burned");
        assertEq(
            PrecompileLib.spotBalance(alice, QUOTE_TOKEN).total,
            notional - fee,
            "proceeds must be credited net of the spot fee"
        );
    }

    /*//////////////////////////////////////////////////////////////
                                HELPERS
    //////////////////////////////////////////////////////////////*/

    /// @dev Intent formula: dust value = qty * marketPrice / 1e8 (weiDecimals == 8 so size == balance).
    function _marketValue(uint64 dustBal) internal returns (uint64) {
        uint8 szDec = PrecompileLib.tokenInfo(DUST_TOKEN).szDecimals;
        uint64 normalizedPx = hyperCore.readSpotPx(DUST_SPOT) * uint64(10) ** szDec;
        return ((uint256(dustBal) * normalizedPx) / 1e8).toUint64();
    }

    function _setDustPxNormalized(uint64 normalizedSpotPx) internal {
        uint8 szDec = PrecompileLib.tokenInfo(DUST_TOKEN).szDecimals;
        uint64 rawSpotPx = (uint256(normalizedSpotPx) / (10 ** szDec)).toUint64();
        CoreSimulatorLib.setSpotPx(DUST_SPOT, rawSpotPx);
    }

    function _registerDustMarket() internal {
        uint64[] memory quoteSpots = new uint64[](1);
        quoteSpots[0] = DUST_SPOT;
        uint64[] memory baseSpots = new uint64[](1);
        baseSpots[0] = DUST_SPOT;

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
            DUST_TOKEN,
            PrecompileLib.TokenInfo({
                name: "DUST",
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
            DUST_SPOT, PrecompileLib.SpotInfo({name: "DUST/USDC", tokens: [DUST_TOKEN, QUOTE_TOKEN]})
        );
    }
}
