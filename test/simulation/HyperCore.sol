// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {CoreExecution} from "./hyper-core/CoreExecution.sol";
import {DoubleEndedQueue} from "@openzeppelin/contracts/utils/structs/DoubleEndedQueue.sol";
import {HLConstants} from "../../src/PrecompileLib.sol";
import {PrecompileLib} from "../../src/PrecompileLib.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {RealL1Read} from "../utils/RealL1Read.sol";

contract HyperCore is CoreExecution {
    using DoubleEndedQueue for DoubleEndedQueue.Bytes32Deque;
    using SafeCast for uint256;

    enum BridgeActionStatus {
        NONE,
        FILLED,
        PARTIAL_FILLED,
        OPEN,
        CANCELED,
        REJECTED,
        UNSUPPORTED,
        ERROR
    }

    enum BridgeReasonCode {
        NONE,
        UNSUPPORTED_KIND,
        DECODE_FAILED,
        SYMBOL_NOT_MAPPED,
        UNSUPPORTED_TIF,
        INSUFFICIENT_BALANCE,
        ORDER_NOT_FOUND,
        ENGINE_ERROR,
        INVALID_ACTION
    }

    struct OrderOutcome {
        uint8 status;
        uint8 reason;
        uint64 l1Block;
        uint64 filledAmount;
        uint64 executionPrice;
    }

    error ActionAlreadyProcessed(uint64 actionId);
    error InsufficientBalance();
    error InvalidBridgeActionStatus(uint8 status);
    error InvalidBridgeReasonCode(uint8 reason);
    error InvalidBridgeOutcomeSemantics(uint8 status, uint8 reason, uint64 filledAmount);
    error OrderNotPlaceable(uint32 spotMarketId, uint64 limitPx, uint64 sz);

    mapping(uint64 actionId => bool isProcessed) public processedActions;
    mapping(uint128 cloid => OrderOutcome outcome) public orderOutcomes;

    uint64 public simulatedL1BlockNumber;

    /// @notice Opt-in fidelity flag. When true, the spot order path rejects an order whose size is
    ///         not lot-aligned (`10^(8-szDec)`) or whose notional is below the $10 minimum — real
    ///         HyperCore never auto-rounds. Default false ⇒ existing consumers see unchanged behaviour.
    bool public lotRejectEnabled;

    /// @notice Opt-in fidelity flag. When true, an order is rejected at placement if the available
    ///         balance can't cover its lock — `qty*limitPx` (+ taker-fee headroom) for a BUY, the base
    ///         size for a SELL — mirroring HyperCore's placement-time reservation. Default false.
    bool public placementLockEnabled;

    event BridgeActionApplied(
        uint64 indexed actionId,
        address indexed sender,
        uint32 indexed spotIndex,
        bool isBuy,
        uint64 filledAmount,
        uint64 executionPrice,
        uint128 cloid,
        uint8 status,
        uint8 reason,
        uint64 l1Block
    );

    event PerpBridgeActionApplied(
        uint64 indexed actionId,
        address indexed sender,
        uint32 indexed perpAsset,
        bool isBuy,
        uint64 filledSz,
        uint64 executionPrice,
        uint128 cloid,
        uint8 status,
        uint8 reason,
        uint64 l1Block
    );

    event SpotSendApplied(
        uint64 indexed actionId,
        address indexed sender,
        address indexed recipient,
        uint64 token,
        uint64 amount,
        uint64 l1Block
    );

    function executeRawAction(address sender, uint24 kind, bytes calldata data) public payable {
        if (kind == HLConstants.LIMIT_ORDER_ACTION) {
            LimitOrderAction memory action = abi.decode(data, (LimitOrderAction));

            // for perps (check that the ID is not a spot asset ID)
            if (action.asset < 1e4 || action.asset >= 1e5) {
                executePerpLimitOrder(sender, action);
            } else {
                executeSpotLimitOrder(sender, action);
            }
            return;
        }

        if (kind == HLConstants.VAULT_TRANSFER_ACTION) {
            executeVaultTransfer(sender, abi.decode(data, (VaultTransferAction)));
            return;
        }

        if (kind == HLConstants.TOKEN_DELEGATE_ACTION) {
            executeTokenDelegate(sender, abi.decode(data, (TokenDelegateAction)));
            return;
        }

        if (kind == HLConstants.STAKING_DEPOSIT_ACTION) {
            executeStakingDeposit(sender, abi.decode(data, (StakingDepositAction)));
            return;
        }

        if (kind == HLConstants.STAKING_WITHDRAW_ACTION) {
            executeStakingWithdraw(sender, abi.decode(data, (StakingWithdrawAction)));
            return;
        }

        if (kind == HLConstants.SPOT_SEND_ACTION) {
            executeSpotSend(sender, abi.decode(data, (SpotSendAction)));
            return;
        }

        if (kind == HLConstants.USD_CLASS_TRANSFER_ACTION) {
            executeUsdClassTransfer(sender, abi.decode(data, (UsdClassTransferAction)));
            return;
        }
    }

    /// @dev unstaking takes 7 days and after which it will automatically appear in the users
    /// spot balance so we need to check this at the end of each operation to simulate that.
    function processStakingWithdrawals() public {
        while (_withdrawQueue.length() > 0) {
            WithdrawRequest memory request = deserializeWithdrawRequest(_withdrawQueue.front());

            if (request.lockedUntilTimestamp > block.timestamp) {
                break;
            }

            _withdrawQueue.popFront();

            _accounts[request.account].spot[HLConstants.hypeTokenIndex()] += request.amount;
        }
    }

    function applyBridgeActionResult(
        uint64 actionId,
        address sender,
        uint32 spotIndex,
        bool isBuy,
        uint64 baseToken,
        uint64 quoteToken,
        uint64 filledAmount,
        uint64 executionPrice,
        uint128 cloid,
        uint8 status,
        uint8 reason,
        uint64 l1Block
    ) external {
        BridgeActionStatus bridgeStatus = _validateBridgeOutcome(status, reason, filledAmount);

        _ensureAccountWithToken(sender, baseToken);
        _ensureAccountWithToken(sender, quoteToken);

        _ensureNotProcessed(actionId);
        _markProcessed(actionId, l1Block);

        if (_isStatusWithBalanceUpdate(bridgeStatus)) {
            if (filledAmount > 0) {
                // Release the placement-lock reservation (if any) BEFORE the fill debit, so `hold` drops
                // as the lock converts to a real spend. No reservation ⇒ no-op ⇒ byte-identical. OPEN
                // (filledAmount==0, a resting GTC) is intentionally skipped — it keeps its hold and releases
                // on the eventual deferred fill. Full release on a PARTIAL is IOC-correct (R-3).
                _releaseReservation(actionId);

                uint64 quoteAmount = ((uint256(filledAmount) * executionPrice) / 1e8).toUint64();
                uint64 feeAmount = (spotMakerFee > 0)
                    ? SafeCast.toUint64((uint256(quoteAmount) * uint256(spotMakerFee)) / FEE_DENOMINATOR)
                    : 0;

                _applyBridgeSpotBalanceUpdate(sender, isBuy, baseToken, quoteToken, filledAmount, quoteAmount, feeAmount);
            }

            if (executionPrice > 0) {
                _spotPrice[spotIndex] = executionPrice;
            }
        }

        if (cloid != 0) {
            orderOutcomes[cloid] = OrderOutcome({
                status: status,
                reason: reason,
                l1Block: l1Block,
                filledAmount: filledAmount,
                executionPrice: executionPrice
            });
        }

        emit BridgeActionApplied(
            actionId, sender, spotIndex, isBuy, filledAmount, executionPrice, cloid, status, reason, l1Block
        );
    }

    /// @notice Applies a perp bridge settlement result, mirroring applyBridgeActionResult for spot.
    /// @dev Validates outcome, ensures the sender's perp account is initialized, marks the action
    ///      as processed, applies perp balance updates (fees + position + PnL) via the shared
    ///      _applyBridgePerpBalanceUpdate, records the order outcome, and emits PerpBridgeActionApplied.
    function applyPerpBridgeActionResult(
        uint64 actionId,
        address sender,
        uint32 perpAsset,
        bool isBuy,
        uint64 filledSz,
        uint64 executionPrice,
        uint128 cloid,
        uint8 status,
        uint8 reason,
        uint64 l1Block
    ) external {
        BridgeActionStatus bridgeStatus = _validateBridgeOutcome(status, reason, filledSz);

        _ensurePerpAccount(sender, uint16(perpAsset));

        _ensureNotProcessed(actionId);
        _markProcessed(actionId, l1Block);

        if (_isStatusWithBalanceUpdate(bridgeStatus)) {
            if (filledSz > 0 && executionPrice > 0) {
                _applyBridgePerpBalanceUpdate(sender, uint16(perpAsset), isBuy, filledSz, executionPrice);
            }

            if (executionPrice > 0) {
                _perpMarkPrice[perpAsset] = executionPrice;
            }
        }

        if (cloid != 0) {
            orderOutcomes[cloid] = OrderOutcome({
                status: status,
                reason: reason,
                l1Block: l1Block,
                filledAmount: filledSz,
                executionPrice: executionPrice
            });
        }

        emit PerpBridgeActionApplied(
            actionId, sender, perpAsset, isBuy, filledSz, executionPrice, cloid, status, reason, l1Block
        );
    }

    /// @dev Ensures the sender account and perp position are initialized for bridge settlement.
    function _ensurePerpAccount(address account, uint16 perpIndex) internal {
        if (!_initializedAccounts[account]) {
            forceAccountActivation(account);
        }

        if (_perpAssetInfo[perpIndex].maxLeverage == 0) {
            registerPerpAssetInfo(perpIndex, RealL1Read.perpAssetInfo(perpIndex));
        }

        if (!_initializedPerpPosition[account][perpIndex]) {
            _initializeAccountWithPerp(account, perpIndex);
        }
    }

    function _applyBridgeSpotBalanceUpdate(
        address sender,
        bool isBuy,
        uint64 baseToken,
        uint64 quoteToken,
        uint64 filledAmount,
        uint64 quoteAmount,
        uint64 feeAmount
    ) internal {
        if (isBuy) {
            uint64 totalDebit = quoteAmount + feeAmount;
            if (_accounts[sender].spot[quoteToken] < totalDebit) {
                revert InsufficientBalance();
            }
            _accounts[sender].spot[quoteToken] -= totalDebit;
            _accounts[sender].spot[baseToken] += filledAmount;
            return;
        }

        if (_accounts[sender].spot[baseToken] < filledAmount) {
            revert InsufficientBalance();
        }
        if (quoteAmount <= feeAmount) {
            revert InsufficientBalance(); // Fee exceeds proceeds
        }

        _accounts[sender].spot[baseToken] -= filledAmount;
        _accounts[sender].spot[quoteToken] += (quoteAmount - feeAmount);
    }

    function applySpotSendAction(
        uint64 actionId,
        address sender,
        address recipient,
        uint64 token,
        uint64 amount,
        uint64 l1Block
    ) external {
        _ensureAccountWithToken(sender, token);
        _ensureAccountWithToken(recipient, token);

        _ensureNotProcessed(actionId);

        if (_accounts[sender].spot[token] < amount) {
            revert InsufficientBalance();
        }

        _accounts[sender].spot[token] -= amount;
        _accounts[recipient].spot[token] += amount;

        _markProcessed(actionId, l1Block);

        emit SpotSendApplied(actionId, sender, recipient, token, amount, l1Block);
    }

    function markBridgeActionProcessed(uint64 actionId, uint8 status, uint8 reason, uint64 l1Block, uint128 cloid)
        external
    {
        BridgeActionStatus bridgeStatus = _validateBridgeOutcome(status, reason, 0);
        if (_isStatusWithBalanceUpdate(bridgeStatus)) {
            revert InvalidBridgeActionStatus(status);
        }

        _ensureNotProcessed(actionId);
        _markProcessed(actionId, l1Block);

        if (cloid != 0) {
            orderOutcomes[cloid] =
                OrderOutcome({status: status, reason: reason, l1Block: l1Block, filledAmount: 0, executionPrice: 0});
        }
    }

    function getOrderOutcome(uint128 cloid)
        external
        view
        returns (uint8 status, uint8 reason, uint64 l1Block, uint64 filledAmount, uint64 executionPrice)
    {
        OrderOutcome memory outcome = orderOutcomes[cloid];
        return (outcome.status, outcome.reason, outcome.l1Block, outcome.filledAmount, outcome.executionPrice);
    }

    function setSimulatedL1BlockNumber(uint64 l1Block) external {
        if (l1Block > simulatedL1BlockNumber) {
            simulatedL1BlockNumber = l1Block;
        }

        if (simulatedL1BlockNumber > _l1BlockNumber) {
            _l1BlockNumber = simulatedL1BlockNumber;
        }
    }

    function registerToken(uint64 index, PrecompileLib.TokenInfo calldata info) external {
        registerTokenInfo(index, info);
    }

    function registerSpotMarket(uint32 index, PrecompileLib.SpotInfo calldata info) external {
        registerSpotInfo(index, info);
    }

    function setSpotBalance(address user, uint64 token, uint64 total, uint64) external {
        forceSpotBalance(user, token, total);
    }

    function setSpotPrice(uint32 spotIndex, uint64 price) external {
        setSpotPx(spotIndex, price);
    }

    /// @notice Offline model of HyperCore's per-account dust sweep.
    /// @dev Driver-invoked (like `nextBlock`). If `account`'s balance of the market's base token is
    ///      below one lot (`10^(weiDec-szDec)`) AND worth <= $1 at the current spot price, it is
    ///      market-sold: the holder is credited the USDC value (minus the spot fee) and the sub-lot
    ///      remainder is burned (zeroed). A no-op when the balance is not dust.
    ///
    ///      Reproduces only the per-account balance effect. The cross-user aggregation, weighted USDC
    ///      redistribution, the exact 00:00-UTC schedule, and the one-sided-book skip are live-chain
    ///      (testnet) residuals, intentionally not modelled (purrkit sim-fidelity #431, dust scope).
    /// @param account       The account whose dust is being swept.
    /// @param spotMarketId  The base/USDC spot market identifying the dust token + its price.
    function sweepDust(address account, uint32 spotMarketId) external {
        PrecompileLib.SpotInfo memory info = readSpotInfo(spotMarketId);
        uint64 baseToken = info.tokens[0];
        uint64 quoteToken = info.tokens[1];

        // Initialize both balances so the read and the USDC credit are not masked by a fork-mode
        // fall-through to RealL1Read (mirrors forceSpotBalance / applyBridgeActionResult).
        _ensureAccountWithToken(account, baseToken);
        _ensureAccountWithToken(account, quoteToken);

        PrecompileLib.TokenInfo memory baseInfo = _tokens[baseToken];
        uint64 bal = _accounts[account].spot[baseToken];
        if (bal == 0) return;

        // One lot, in 8-dec base size units (L-1 unify). The bridge fill credits the base balance unscaled
        // in 8-dec (`filledAmount == sz`), so dust left by a fill is 8-dec — `lot` and `size` are 8-dec to
        // match. All current tokens have weiDecimals==8, so this is byte-identical today; it becomes
        // *correct* (not incidentally green) when a weiDecimals != 8 token enters. @dev weiDec==8 assumption:
        // the legacy `_executeSpotSell`/`_executeSpotBuy` direct-execution path still treats the base balance
        // as weiDec — an out-of-scope residual (L-1 / Q2), named so it is not mistaken for covered.
        uint64 lot = uint64(10) ** uint8(8 - baseInfo.szDecimals);

        // Market value of the balance, in quote (USDC) wei — the 8-dec balance IS the size (no scaling).
        uint64 size = bal;
        uint64 normalizedPx = readSpotPx(spotMarketId) * SafeCast.toUint64(10 ** baseInfo.szDecimals);
        uint64 notional = SafeCast.toUint64((uint256(size) * uint256(normalizedPx)) / 1e8);

        // Dust = below one lot AND worth <= $1 (1e8 quote wei). Otherwise leave it untouched.
        if (bal >= lot || notional > 1e8) return;

        uint64 proceeds = notional;
        if (spotMakerFee > 0) {
            uint64 fee = SafeCast.toUint64((uint256(notional) * uint256(spotMakerFee)) / FEE_DENOMINATOR);
            proceeds = notional > fee ? notional - fee : 0;
        }

        _accounts[account].spot[baseToken] = 0; // burn the sub-lot remainder
        _accounts[account].spot[quoteToken] += proceeds; // credit the swept value as USDC
    }

    /// @notice Enable/disable opt-in lot + min-notional rejection on the spot order path. Default off.
    function setLotRejectEnabled(bool enabled) external {
        lotRejectEnabled = enabled;
    }

    /// @notice Enable/disable opt-in placement-lock rejection on the spot order path. Default off.
    function setPlacementLockEnabled(bool enabled) external {
        placementLockEnabled = enabled;
    }

    /// @notice Placement-lock FUND check + hold reservation — the t1 consume-step gate, fund side only.
    /// @dev Fund check ONLY: it performs no lot-validity check (that is `requirePlaceable` / `isMalformed`)
    ///      and NO stamping (the caller stamps REJECTED, so a Tier-2 author keeps control of the outcome).
    ///      The lock the order would hold is the BUY quote cost `sz*limitPx/1e8` plus taker-fee headroom,
    ///      or the SELL base size `sz`; it is checked against `available = total - hold`. On sufficiency the
    ///      aggregate `holdBalance` is raised and a per-order `Reservation` (keyed by `actionId`) recorded;
    ///      on insufficiency nothing is written. 8-dec throughout — matches the unscaled bridge fill debit
    ///      (weiDec==8 assumption; see the L-1 note at `sweepDust`). Reads `_spotInfo` / `_accounts` directly
    ///      (no precompile staticcall), mirroring `sweepDust`.
    /// @param sender The order's submitter (whose balance funds the lock).
    /// @param actionId The queue's unique action id — the reservation key.
    /// @param spotMarketId The base/USDC spot market the order trades.
    /// @param isBuy True for a BUY (locks quote), false for a SELL (locks base).
    /// @param limitPx The order's limit price (8-dec) — the price the lock reserves at.
    /// @param sz The order size (8-dec).
    /// @return placed True when reserved (the caller settles it); false when underfunded (the caller stamps
    ///         REJECTED / INSUFFICIENT_BALANCE).
    function reserveOnProcess(
        address sender,
        uint64 actionId,
        uint32 spotMarketId,
        bool isBuy,
        uint64 limitPx,
        uint64 sz
    ) external returns (bool placed) {
        // BUY locks quote (`tokens[1]`); SELL locks base (`tokens[0]`).
        uint64 token = isBuy ? _spotInfo[spotMarketId].tokens[1] : _spotInfo[spotMarketId].tokens[0];

        uint64 lock;
        if (isBuy) {
            lock = ((uint256(sz) * uint256(limitPx)) / 1e8).toUint64();
            if (spotMakerFee > 0) {
                lock += ((uint256(lock) * uint256(spotMakerFee)) / FEE_DENOMINATOR).toUint64();
            }
        } else {
            lock = sz;
        }

        _ensureAccountWithToken(sender, token);

        // available = total - hold (0 if hold exceeds total). Block-scoped to free stack slots.
        {
            uint64 total = _accounts[sender].spot[token];
            uint64 held = _accounts[sender].holdBalance[token];
            if (total <= held || total - held < lock) {
                return false;
            }
        }

        _accounts[sender].holdBalance[token] += lock;
        _reservations[actionId] = Reservation({account: sender, token: token, amount: lock, active: true});
        return true;
    }

    /// @notice Release a per-order reservation's hold (fill / cancel / IOC-drop / author reject). No-op
    ///         when no active reservation exists for `actionId`, so default-off and unreserved paths stay
    ///         byte-identical.
    /// @dev Full release — the whole reserved `amount` returns even on a PARTIAL fill. Correct for an IOC
    ///      remainder (cancelled); a GTC-partial-rest would under-hold the resting remainder, a non-Endix
    ///      residual (R-3, documented, not handled — Endix submits IOC only).
    function releaseReservation(uint64 actionId) external {
        _releaseReservation(actionId);
    }

    /// @dev Internal release used by `applyBridgeActionResult` (release-then-debit at fill). Subtracts the
    ///      reserved slice from the owner's `holdBalance` and deactivates it. Returns `(token, amount)`
    ///      released, or `(0, 0)` when nothing was reserved for `actionId`.
    function _releaseReservation(uint64 actionId) internal returns (uint64 token, uint64 amount) {
        Reservation storage r = _reservations[actionId];
        if (!r.active) {
            return (0, 0);
        }
        token = r.token;
        amount = r.amount;
        _accounts[r.account].holdBalance[token] -= amount;
        r.active = false;
    }

    /// @dev The lot-validity rule, shared by the Tier-1 consume gate (`isMalformed`, async bool) and the
    ///      Tier-2 fill-door guard (`requirePlaceable`, reverting). Malformed = size not lot-aligned (a
    ///      multiple of `10^(8-szDec)`) OR notional `sz*limitPx/1e8` below the $10 minimum (`1e9`, USDC
    ///      8-dec) — real HyperCore never auto-rounds. Returns false on an unregistered market (never
    ///      synthesises a rejection from a missing lookup, mirroring the old lib `_isLotRejected`). 8-dec
    ///      on `sz` / notional (weiDec==8 assumption; see the L-1 note at `sweepDust`).
    function _isMalformed(uint32 spotMarketId, uint64 limitPx, uint64 sz) internal view returns (bool) {
        uint64 baseToken = _spotInfo[spotMarketId].tokens[0];
        if (bytes(_tokens[baseToken].name).length == 0) {
            return false; // market / token not registered → no synthetic rejection
        }
        uint64 lotSz = uint64(10) ** uint8(8 - _tokens[baseToken].szDecimals);
        if (sz % lotSz != 0) {
            return true;
        }
        uint64 notional = ((uint256(sz) * uint256(limitPx)) / 1e8).toUint64();
        return notional < 1e9; // $10 minimum (USDC, 8 decimals)
    }

    /// @notice Pure lot-validity query for the Tier-1 consume gate (Pass A): true when the order is
    ///         malformed. The lib caller gates on `lotRejectEnabled()` and stamps REJECTED / INVALID_ACTION
    ///         at consume (async — no revert).
    function isMalformed(uint32 spotMarketId, uint64 limitPx, uint64 sz) external view returns (bool) {
        return _isMalformed(spotMarketId, limitPx, sz);
    }

    /// @notice Tier-2 fill-door guard: revert `OrderNotPlaceable` when `lotRejectEnabled` and the order is
    ///         malformed, so a Tier-2 author cannot FILL an order real HyperCore would reject.
    /// @param spotMarketId The base/USDC spot market the order trades.
    /// @param limitPx The order's limit price (8-dec).
    /// @param sz The order size (8-dec).
    function requirePlaceable(uint32 spotMarketId, uint64 limitPx, uint64 sz) external view {
        if (lotRejectEnabled && _isMalformed(spotMarketId, limitPx, sz)) {
            revert OrderNotPlaceable(spotMarketId, limitPx, sz);
        }
    }

    /// @notice Brain-side Tier-1 fill preview for a decoded spot LIMIT_ORDER. The queue-bridge runner
    ///         calls this over RPC so the crossing + execution price come from the brain itself — NOT a
    ///         re-derivation in TypeScript. Mirrors the offline matcher exactly
    ///         (`CoreSimulatorLib._tryGetSpotPxForBridge` + crossing + `_tryPrepareBridgeAmounts`): the
    ///         execution price is the normalized 8-dec spot price (`readSpotPx × 10^baseSzDecimals`), the
    ///         order crosses when `isBuy ? limitPx >= px : limitPx <= px`, and a crossing order fills its
    ///         full size. The caller applies the returned outcome via `applyBridgeActionResult`. This is
    ///         the single source of truth for the bridge fill price — no convention lives off-contract.
    /// @param spotMarketId The base/USDC spot market the order trades.
    /// @param isBuy True for a buy (base in), false for a sell (base out).
    /// @param limitPx The order's limit price (8-dec).
    /// @param sz The order size (8-dec base units; == filled size on a cross).
    /// @return executable True when the order crosses at a usable (non-zero) price.
    /// @return filledAmount The base size filled on a cross (== `sz`; 8-dec). Zero when not executable.
    /// @return executionPrice The normalized 8-dec execution price (`readSpotPx × 10^baseSzDecimals`).
    function previewSpotFill(uint32 spotMarketId, bool isBuy, uint64 limitPx, uint64 sz)
        external
        returns (bool executable, uint64 filledAmount, uint64 executionPrice)
    {
        uint64 baseToken = readSpotInfo(spotMarketId).tokens[0];
        uint8 baseSzDecimals = _tokens[baseToken].szDecimals;
        executionPrice = readSpotPx(spotMarketId) * SafeCast.toUint64(10 ** baseSzDecimals);
        if (executionPrice == 0 || sz == 0) {
            return (false, 0, 0);
        }
        executable = isBuy ? limitPx >= executionPrice : limitPx <= executionPrice;
        filledAmount = sz;
        return (executable, filledAmount, executionPrice);
    }

    function getSpotInfo(uint32 index) external returns (PrecompileLib.SpotInfo memory) {
        return readSpotInfo(index);
    }

    function spotBalances(address user, uint64 token) external returns (uint64) {
        return readSpotBalance(user, token).total;
    }

    function accounts(address user) external view returns (bool activated, uint64 perpBalance, uint64 stakingBalance) {
        return (_accounts[user].activated, _accounts[user].perpBalance, _accounts[user].staking);
    }

    function _ensureNotProcessed(uint64 actionId) internal view {
        if (processedActions[actionId]) {
            revert ActionAlreadyProcessed(actionId);
        }
    }

    function _validateBridgeOutcome(uint8 status, uint8 reason, uint64 filledAmount)
        internal
        pure
        returns (BridgeActionStatus bridgeStatus)
    {
        if (status > uint8(BridgeActionStatus.ERROR) || status == uint8(BridgeActionStatus.NONE)) {
            revert InvalidBridgeActionStatus(status);
        }

        if (reason > uint8(BridgeReasonCode.INVALID_ACTION)) {
            revert InvalidBridgeReasonCode(reason);
        }

        bridgeStatus = BridgeActionStatus(status);
        if (_isStatusWithBalanceUpdate(bridgeStatus)) {
            if (reason != uint8(BridgeReasonCode.NONE)) {
                revert InvalidBridgeOutcomeSemantics(status, reason, filledAmount);
            }
            return bridgeStatus;
        }

        if (reason == uint8(BridgeReasonCode.NONE) || filledAmount > 0) {
            revert InvalidBridgeOutcomeSemantics(status, reason, filledAmount);
        }
    }

    function _isStatusWithBalanceUpdate(BridgeActionStatus status) internal pure returns (bool) {
        return status == BridgeActionStatus.FILLED || status == BridgeActionStatus.PARTIAL_FILLED
            || status == BridgeActionStatus.OPEN;
    }

    function _markProcessed(uint64 actionId, uint64 l1Block) internal {
        processedActions[actionId] = true;

        if (l1Block > simulatedL1BlockNumber) {
            simulatedL1BlockNumber = l1Block;
        }

        if (simulatedL1BlockNumber > _l1BlockNumber) {
            _l1BlockNumber = simulatedL1BlockNumber;
        }
    }

    function _ensureAccountWithToken(address account, uint64 token) internal {
        if (!_initializedSpotBalance[account][token]) {
            registerTokenInfo(token);
            _initializeAccountWithToken(account, token);
        }
    }
}
