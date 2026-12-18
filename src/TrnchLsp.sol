// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";
import {TrnchLspToken} from "./TrnchLspToken.sol";

/// @notice The subset of the Chainlink AggregatorV3 proxy interface this contract reads.
interface IAggregatorV3 {
    function getRoundData(uint80 roundId)
        external
        view
        returns (uint80 roundId_, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);

    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);
}

/**
 * @title TrnchLsp
 * @notice Long Short Pair on stock prices, collateralised in USDG, on Robinhood Chain. For each scheduled slot of a
 * market (for example NVDA from Monday open to Friday close), anyone can open a series. Depositing 1 USDG mints
 * 1 Long + 1 Short. At expiry, 1 Long + 1 Short always share exactly 1 USDG:
 *   longPayout  = clamp((P - pMin) / (pMax - pMin), 0, 1)       shortPayout = 1 - longPayout
 * where P is the time-weighted average price (TWAP) of the Chainlink feed over the last hour before expiry, and
 * [pMin, pMax] = P0 x (1 -/+ band), P0 being the TWAP of the first 30 minutes of the slot. A Long gains when the price
 * rises, a Short when it falls, and the loss of either side is capped at what was paid for it. No leverage beyond the
 * band, no liquidation, no oracle call at mint.
 *
 * Lifecycle of a series:
 *   1. The owner schedules slots (start, expiry) per market in advance. Exchange calendars (holidays, half days,
 *      daylight saving) are computed off chain; this contract computes no calendar.
 *   2. `createSeries`: anyone, from start + 30 min to expiry - 27 h. Sets P0, pMin, pMax and the fees (a fee
 *      proposal that has become executable is applied first, whoever calls).
 *   3. `mint`: anyone, until `mintClose = expiry - 2 h`, except while a cancellation of the series is pending or
 *      executed. Pays amount + mint fee, receives amount Long + amount Short. Capped per market (`depositCap`, open
 *      collateral) and per address and series (`perAddressCap`, on `msg.sender` only, not lowered by
 *      `recombine`).
 *   4. `recombine`: anyone holding both sides, any time before settlement, free, never paused.
 *   5. `settle`: anyone, after expiry. `settleFallback`: anyone, after expiry + 72 h, when `settle` is impossible
 *      (market closed for days, phase change in the window...): settles on the last positive round published at or
 *      before expiry, however old. `settleNeutral`: anyone, after expiry + 14 days, if the series is still not settled:
 *      0.5 / 0.5 (terminal path, dead feed).
 *   6. `redeem`: anyone holding either side, after settlement, minus the settlement fee.
 *
 * Price at an instant t: the round in force at t is the last round of the aggregator phase (roundId = phaseId << 64 |
 * aggregatorRoundId) published at or before t. `settle` and `createSeries` take only the id of the round in force at
 * the window start; any other id reverts. The contract then walks the price changes itself until the window end. The
 * result is the same whoever calls. A window with no new round uses the price in force at its start for the whole
 * window (quiet market). One aggregator phase per window: if the proxy has a newer phase whose round 1 was published at
 * or before the window end, `settle` and `createSeries` revert (`PhaseChange`) and `settleFallback` applies after its
 * delay, with a round of the newest phase. A read that fails because the caller sent too little gas reverts, so a
 * missing round cannot be faked by starving the call.
 *
 * Privileged roles. The owner (two-step ownership, renounce disabled) and the operator (a server key set by the owner,
 * 0 = none). The operator runs the schedule: it adds markets on feeds the owner approved (at deployment or with
 * `setFeedApproved`), schedules slots (expiry at most `MAX_SCHEDULE_HORIZON` ahead), changes bands and caps, and pauses
 * or resumes, except a pause set by the owner. Its actions take effect at once; the owner cuts it off with
 * `setOperator(address(0))`. The owner can do all of that on any feed, and:
 *   - add markets, schedule slots, change a market band (series created afterwards only) and its deposit caps
 *     (`depositCap` per market, `perAddressCap` per address and series, 0 = none; caps never limit recombine, settle
 *     or redeem);
 *   - propose new fees or fee recipient, applied by anyone (or by the next `createSeries`) from 24 h to 8 days after
 *     the proposal, for series created afterwards; an unapplied proposal then lapses; fees are capped at
 *     `MAX_FEE_BPS` (1 %), a constant;
 *   - pause `createSeries` and `mint` only; recombine, settle, settleFallback, redeem and transfers are never blocked;
 *   - cancel a series (corporate action, e.g. a stock split that the feed does not adjust): `proposeCancel` (once per
 *     series, ever), then `executeCancel` (callable by anyone) from 24 h after the proposal until `mintClose` (1 h
 *     before the settlement window opens); `revokeCancel` withdraws a proposal for good, only during the first 5 minutes
 *     after it. A cancelled series is settled by `settle` (anyone) at the TWAP of the hour that starts at the
 *     proposal, clamped to the band, with no settlement fee (on 0.5 % deviation feeds that hour often holds no new
 *     round, so the price can already be on chain when the owner commits); if the window cannot be walked, `settleFallback` uses the round in force at the
 *     window end 72 h later, and `settleNeutral` (0.5 / 0.5) is the last resort after 14 days. Every created series
 *     can be cancelled: a proposal made right after creation is executable for at least 1 h. This power can move
 *     value between Long and Short holders of that series; its 24 h delay lets holders exit by recombining, and
 *     minting of the series is suspended while a proposal is pending or executed.
 * Neither role can move collateral, change a created series, or touch a settlement. Fees accrue in the contract and
 * `sweepFees` (anyone) sends them to the fee recipient.
 *
 * Collateral: USDG (6 decimals, centrally issued). Inflows are measured by balance difference. Outflows use
 * SafeERC20. Invariant: for each series, the total paid at redemption never exceeds its collateral.
 *
 * About trnch: non-custodial trading terminal on Robinhood Chain.
 *   Site:            https://trnch.fun
 *   Docs:            https://docs.trnch.fun
 *
 * @dev No upgrade, no delegatecall, no payable function. Feed and USDG addresses are constructor and owner inputs.
 */
contract TrnchLsp is Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ----------------------------------------------------------------------------------------------------------------
    // Constants
    // ----------------------------------------------------------------------------------------------------------------

    /// @notice Payout scale: 1e6 = the whole unit of collateral.
    uint256 public constant ONE = 1e6;
    /// @notice Basis points denominator.
    uint256 public constant BPS = 10_000;
    /// @notice Hard cap of each fee (1 %).
    uint16 public constant MAX_FEE_BPS = 100;
    /// @notice Default mint and settlement fees (0.25 %).
    uint16 public constant DEFAULT_FEE_BPS = 25;
    /// @notice Band bounds (half width): 10 % to 90 %. The stock feeds move in 0.5 % deviation steps, so a move smaller
    /// than one step never reaches the settlement; the payout error is step / (2 x band), at most 2.5 % of a pair here.
    uint16 public constant MIN_BAND_BPS = 1000;
    uint16 public constant MAX_BAND_BPS = 9000;
    /// @notice Longest accepted heartbeat for a market.
    uint32 public constant MAX_HEARTBEAT = 7 days;
    /// @notice Smallest mint: 1 USDG.
    uint256 public constant MIN_MINT = 1e6;
    /// @notice Length of the P0 window, from the slot start.
    uint64 public constant OPEN_WINDOW = 30 minutes;
    /// @notice Length of the settlement window, ending at expiry.
    uint64 public constant SETTLE_WINDOW = 1 hours;
    /// @notice The owner may revoke a cancel proposal only this soon after it, before the price hour it settles at is known.
    uint64 public constant CANCEL_REVOKE_WINDOW = 5 minutes;
    /// @notice Minting closes this long before expiry.
    uint64 public constant MINT_CLOSE_BEFORE = 2 hours;
    /// @notice Delay of fee changes and cancellations.
    uint64 public constant TIMELOCK = 24 hours;
    /// @notice A series must be created at least this long before expiry (27 h): a cancellation proposed right after
    /// creation stays executable for at least 1 h before `mintClose`.
    uint64 public constant CREATE_CLOSE_BEFORE = TIMELOCK + MINT_CLOSE_BEFORE + 1 hours;
    /// @notice Shortest slot (28 h 30 min): leaves at least 1 h to call `createSeries` (start + 30 min to expiry - 27 h).
    uint64 public constant MIN_SLOT_LENGTH = OPEN_WINDOW + CREATE_CLOSE_BEFORE + 1 hours;
    /// @notice Delay before `settleFallback` opens.
    uint64 public constant FALLBACK_DELAY = 72 hours;
    /// @notice Delay before `settleNeutral` opens (terminal path).
    uint64 public constant NEUTRAL_DELAY = 14 days;
    /// @notice A fee proposal can be applied during this long after its delay, then it lapses.
    uint64 public constant FEE_PROPOSAL_WINDOW = 7 days;
    /// @notice Most rounds walked inside one window.
    uint256 public constant MAX_ROUNDS = 200;
    /// @notice Most slots scheduled in one call.
    uint256 public constant MAX_SLOTS_PER_CALL = 400;
    /// @notice A slot can expire at most this far ahead of its scheduling: a far-future slot cannot block a market.
    uint64 public constant MAX_SCHEDULE_HORIZON = 400 days;
    /// @notice Maximum holders per `redeemForMany`.
    uint256 public constant MAX_REDEEM_BATCH = 200;

    // ----------------------------------------------------------------------------------------------------------------
    // Types
    // ----------------------------------------------------------------------------------------------------------------

    struct Market {
        string symbol;
        address feed;
        uint32 heartbeatMax;
        uint16 bandBps;
        uint256 depositCap;
        uint256 perAddressCap;
        /// Collateral of the unsettled series of this market (counted against `depositCap`).
        uint256 openCollateral;
    }

    struct Slot {
        uint64 start;
        uint64 expiry;
    }

    struct Series {
        uint32 marketId;
        uint32 slotIndex;
        uint64 startTime;
        uint64 expiry;
        uint64 mintClose;
        uint32 heartbeatMax;
        uint16 bandBps;
        uint16 mintFeeBps;
        uint16 settleFeeBps;
        bool settled;
        bool fallbackUsed;
        bool cancelled;
        bool cancelRevoked;
        uint64 cancelProposedAt;
        address longToken;
        address shortToken;
        address feed;
        uint256 p0;
        uint256 pMin;
        uint256 pMax;
        /// TWAP (or fallback price) at settlement; 0 when the payout was set to 0.5 without a price.
        uint256 settlePrice;
        /// Payout of one Long, scale `ONE`; a Short pays `ONE - longPayout`.
        uint256 longPayout;
        /// Collateral still held for this series.
        uint256 collateral;
    }

    struct Round {
        uint80 id;
        int256 answer;
        uint256 at;
    }

    struct PendingFees {
        uint16 mintFeeBps;
        uint16 settleFeeBps;
        address recipient;
        uint64 executableAt;
    }

    // ----------------------------------------------------------------------------------------------------------------
    // Storage
    // ----------------------------------------------------------------------------------------------------------------

    /// @notice The collateral token (USDG).
    IERC20 public immutable usdg;

    /// @notice Number of markets; ids run from 1 to `marketCount`.
    uint256 public marketCount;
    /// @notice Number of series; ids run from 1 to `seriesCount`.
    uint256 public seriesCount;
    /// @notice Mint fee applied to series created from now on.
    uint16 public mintFeeBps;
    /// @notice Settlement fee applied to series created from now on.
    uint16 public settleFeeBps;
    /// @notice Receiver of swept fees.
    address public feeRecipient;
    /// @notice Fees accrued and not swept yet.
    uint256 public accruedFees;
    /// @notice True while `createSeries` and `mint` are paused.
    bool public isPaused;
    /// @notice Runs the market schedule (markets, slots, caps, band, pause) so the owner never has to sign routine work.
    /// The owner keeps fees, cancellations and the operator itself, and can do everything the operator does. 0 = none.
    address public operator;
    /// @notice Feeds the operator may list a market on. Set at deployment and by the owner; the owner lists any feed.
    mapping(address => bool) public approvedFeed;
    /// @notice True while a pause set by the owner holds: the operator can then neither resume nor pause again.
    bool public ownerPaused;
    /// @notice Pending fee change, if any (`executableAt` = 0 when none).
    PendingFees public pendingFees;

    mapping(uint256 marketId => Market) private _markets;
    mapping(uint256 marketId => Slot[]) private _slots;
    mapping(uint256 seriesId => Series) private _series;
    /// @notice Series id of a slot, 0 when not created.
    mapping(uint256 marketId => mapping(uint256 slotIndex => uint256 seriesId)) public seriesBySlot;
    /// @notice Total minted in a series by an address as `msg.sender`. Recombining does not lower it.
    mapping(uint256 seriesId => mapping(address account => uint256)) public mintedBy;

    // ----------------------------------------------------------------------------------------------------------------
    // Events
    // ----------------------------------------------------------------------------------------------------------------

    event MarketAdded(
        uint256 indexed marketId,
        string symbol,
        address feed,
        uint32 heartbeatMax,
        uint16 bandBps,
        uint256 depositCap,
        uint256 perAddressCap
    );
    event BandUpdated(uint256 indexed marketId, uint16 bandBps);
    event CapsUpdated(uint256 indexed marketId, uint256 depositCap, uint256 perAddressCap);
    event SlotsScheduled(uint256 indexed marketId, uint256 firstIndex, uint256 count);
    event SeriesCreated(
        uint256 indexed seriesId,
        uint256 indexed marketId,
        uint256 slotIndex,
        address longToken,
        address shortToken,
        uint256 p0,
        uint256 pMin,
        uint256 pMax,
        uint64 expiry,
        uint64 mintClose,
        uint16 mintFeeBps,
        uint16 settleFeeBps
    );
    event Minted(
        uint256 indexed seriesId, address indexed payer, address indexed receiver, uint256 amount, uint256 fee
    );
    event Recombined(uint256 indexed seriesId, address indexed holder, address indexed receiver, uint256 amount);
    event Settled(uint256 indexed seriesId, uint256 price, uint256 longPayout, bool fallbackUsed);
    event Redeemed(
        uint256 indexed seriesId,
        address indexed holder,
        address indexed receiver,
        uint256 longAmount,
        uint256 shortAmount,
        uint256 gross,
        uint256 fee
    );
    event CancelProposed(uint256 indexed seriesId, uint64 executableAt, uint64 deadline);
    event CancelRevoked(uint256 indexed seriesId);
    event CancelExecuted(uint256 indexed seriesId);
    event FeesProposed(uint16 mintFeeBps, uint16 settleFeeBps, address recipient, uint64 executableAt);
    event FeesRevoked();
    event FeesApplied(uint16 mintFeeBps, uint16 settleFeeBps, address recipient);
    event FeesSwept(address indexed recipient, uint256 amount);
    event Paused(bool paused);
    event OperatorSet(address indexed previousOperator, address indexed newOperator);
    event FeedApproved(address indexed feed, bool approved);

    // ----------------------------------------------------------------------------------------------------------------
    // Errors
    // ----------------------------------------------------------------------------------------------------------------

    error ZeroAddress();
    error NotOwnerOrOperator();
    error FeedNotApproved();
    error OwnerPaused();
    error RenounceDisabled();
    error BadDecimals();
    error BadSymbol();
    error BadHeartbeat();
    error BadBand();
    error UnknownMarket();
    error UnknownSlot();
    error UnknownSeries();
    error EmptyBatch();
    error BatchTooLarge();
    error LengthMismatch();
    error BadSlot(uint256 index);
    error TooEarly();
    error TooLate();
    error SeriesExists(uint256 seriesId);
    error IsPaused();
    error MintClosed();
    error BelowMinimum();
    error PerAddressCapExceeded();
    error DepositCapExceeded();
    error TransferShortfall();
    error ZeroAmount();
    error AlreadySettled();
    error NotSettled();
    error FeeTooHigh();
    error NoPendingFees();
    error FeesExpired();
    error NoPendingCancel();
    error CancelPending();
    error CancelAlreadyProposed();
    error PhaseChange();
    error HintTooEarly();
    error HintTooLate();
    error RoundMissing();
    error InvalidPrice();
    error FeedStale();
    error NonMonotonic();
    error TooManyRounds();
    error InsufficientGas();
    error BadPriceRange();
    error CollateralExceeded();
    error HolderHasCode();

    // ----------------------------------------------------------------------------------------------------------------
    // Construction and admin
    // ----------------------------------------------------------------------------------------------------------------

    /// @dev The owner, or the operator when one is set.
    modifier onlyOwnerOrOperator() {
        if (msg.sender != owner() && msg.sender != operator) revert NotOwnerOrOperator();
        _;
    }

    /// @param operator_ The operator from the start (0 = none): the owner never signs at deployment.
    /// @param feeds_ The feeds the operator may list markets on from the start (Chainlink proxies).
    constructor(address initialOwner, address operator_, address usdg_, address feeRecipient_, address[] memory feeds_)
        Ownable(initialOwner)
    {
        if (usdg_ == address(0) || feeRecipient_ == address(0)) revert ZeroAddress();
        if (operator_ != address(0)) {
            operator = operator_;
            emit OperatorSet(address(0), operator_);
        }
        for (uint256 i; i < feeds_.length; ++i) {
            if (feeds_[i] == address(0)) revert ZeroAddress();
            approvedFeed[feeds_[i]] = true;
            emit FeedApproved(feeds_[i], true);
        }
        if (IERC20Metadata(usdg_).decimals() != 6) revert BadDecimals();
        usdg = IERC20(usdg_);
        feeRecipient = feeRecipient_;
        mintFeeBps = DEFAULT_FEE_BPS;
        settleFeeBps = DEFAULT_FEE_BPS;
        emit FeesApplied(DEFAULT_FEE_BPS, DEFAULT_FEE_BPS, feeRecipient_);
    }

    /// @notice Adds a market. `bandBps` is the half width of the band (3000 = +/-30 %).
    function addMarket(
        string calldata symbol,
        address feed,
        uint32 heartbeatMax,
        uint16 bandBps,
        uint256 depositCap,
        uint256 perAddressCap
    ) external onlyOwnerOrOperator returns (uint256 marketId) {
        uint256 len = bytes(symbol).length;
        if (len == 0 || len > 16) revert BadSymbol();
        if (feed == address(0) || feed.code.length == 0) revert ZeroAddress();
        if (msg.sender != owner() && !approvedFeed[feed]) revert FeedNotApproved();
        if (heartbeatMax == 0 || heartbeatMax > MAX_HEARTBEAT) revert BadHeartbeat();
        if (bandBps < MIN_BAND_BPS || bandBps > MAX_BAND_BPS) revert BadBand();
        marketId = ++marketCount;
        Market storage m = _markets[marketId];
        m.symbol = symbol;
        m.feed = feed;
        m.heartbeatMax = heartbeatMax;
        m.bandBps = bandBps;
        m.depositCap = depositCap;
        m.perAddressCap = perAddressCap;
        emit MarketAdded(marketId, symbol, feed, heartbeatMax, bandBps, depositCap, perAddressCap);
    }

    /// @notice Changes the band of a market, for series created afterwards. Existing series keep their range.
    function setBand(uint256 marketId, uint16 bandBps) external onlyOwnerOrOperator {
        Market storage m = _market(marketId);
        if (bandBps < MIN_BAND_BPS || bandBps > MAX_BAND_BPS) revert BadBand();
        m.bandBps = bandBps;
        emit BandUpdated(marketId, bandBps);
    }

    /// @notice Raises or lowers the deposit caps of a market, at any time. Caps only limit `mint`. `perAddressCap` is
    /// per series and address, 0 = no cap.
    function setCaps(uint256 marketId, uint256 depositCap, uint256 perAddressCap) external onlyOwnerOrOperator {
        Market storage m = _market(marketId);
        m.depositCap = depositCap;
        m.perAddressCap = perAddressCap;
        emit CapsUpdated(marketId, depositCap, perAddressCap);
    }

    /**
     * @notice Appends slots to a market. Each slot must start in the future, last at least `MIN_SLOT_LENGTH`, and the list
     * (existing slots included) must be strictly increasing in (start, expiry): no duplicate.
     */
    function scheduleSlots(uint256 marketId, uint64[] calldata starts, uint64[] calldata expiries)
        external
        onlyOwnerOrOperator
    {
        _market(marketId);
        uint256 n = starts.length;
        if (n == 0) revert EmptyBatch();
        if (n > MAX_SLOTS_PER_CALL) revert BatchTooLarge();
        if (expiries.length != n) revert LengthMismatch();
        Slot[] storage slots = _slots[marketId];
        uint256 first = slots.length;
        Slot memory prev = first == 0 ? Slot(0, 0) : slots[first - 1];
        for (uint256 i; i < n; ++i) {
            uint64 s = starts[i];
            uint64 e = expiries[i];
            if (s <= block.timestamp || e < s + MIN_SLOT_LENGTH || e > block.timestamp + MAX_SCHEDULE_HORIZON) {
                revert BadSlot(i);
            }
            if (s < prev.start || (s == prev.start && e <= prev.expiry)) revert BadSlot(i);
            prev = Slot(s, e);
            slots.push(prev);
        }
        emit SlotsScheduled(marketId, first, n);
    }

    /// @notice Sets or removes (0) the operator. Owner only: the way to cut off a lost or compromised operator key.
    /// Ownership transfers leave the operator in place: the new owner rotates it if needed.
    function setOperator(address newOperator) external onlyOwner {
        emit OperatorSet(operator, newOperator);
        operator = newOperator;
    }

    /// @notice Lets the operator list markets on `feed`, or stops it (existing markets keep their feed). Owner only.
    function setFeedApproved(address feed, bool approved) external onlyOwner {
        if (feed == address(0)) revert ZeroAddress();
        approvedFeed[feed] = approved;
        emit FeedApproved(feed, approved);
    }

    /// @notice Pauses or resumes `createSeries` and `mint`. Nothing else can be paused.
    /// A pause set by the owner holds until the owner resumes: the operator cannot lift it.
    function setPaused(bool paused_) external onlyOwnerOrOperator {
        if (msg.sender == owner()) ownerPaused = paused_;
        else if (ownerPaused) revert OwnerPaused();
        isPaused = paused_;
        emit Paused(paused_);
    }

    /**
     * @notice Proposes new fees and recipient. Anyone can apply them from `TIMELOCK` to `TIMELOCK` +
     * `FEE_PROPOSAL_WINDOW` after; `createSeries` applies them first when they are executable. A new proposal replaces
     * the pending one.
     */
    function proposeFees(uint16 mintFeeBps_, uint16 settleFeeBps_, address recipient) external onlyOwner {
        if (mintFeeBps_ > MAX_FEE_BPS || settleFeeBps_ > MAX_FEE_BPS) revert FeeTooHigh();
        if (recipient == address(0)) revert ZeroAddress();
        uint64 eta = uint64(block.timestamp) + TIMELOCK;
        pendingFees = PendingFees(mintFeeBps_, settleFeeBps_, recipient, eta);
        emit FeesProposed(mintFeeBps_, settleFeeBps_, recipient, eta);
    }

    /// @notice Applies the pending fees once the delay has passed, before they lapse. Series already created keep their
    /// fees.
    function applyFees() external {
        PendingFees memory p = pendingFees;
        if (p.executableAt == 0) revert NoPendingFees();
        if (block.timestamp < p.executableAt) revert TooEarly();
        if (block.timestamp > uint256(p.executableAt) + FEE_PROPOSAL_WINDOW) revert FeesExpired();
        _applyFees(p);
    }

    function _applyFees(PendingFees memory p) private {
        mintFeeBps = p.mintFeeBps;
        settleFeeBps = p.settleFeeBps;
        feeRecipient = p.recipient;
        delete pendingFees;
        emit FeesApplied(p.mintFeeBps, p.settleFeeBps, p.recipient);
    }

    /// @notice Withdraws the pending fee proposal.
    function revokeFees() external onlyOwner {
        if (pendingFees.executableAt == 0) revert NoPendingFees();
        delete pendingFees;
        emit FeesRevoked();
    }

    /// @notice Sends all accrued fees to the fee recipient. Anyone can call.
    function sweepFees() external nonReentrant {
        uint256 amount = accruedFees;
        if (amount == 0) revert ZeroAmount();
        accruedFees = 0;
        address to = feeRecipient;
        usdg.safeTransfer(to, amount);
        emit FeesSwept(to, amount);
    }

    /**
     * @notice Starts the cancellation of a series (corporate action). Privileged: see the contract notice. Executable
     * by anyone from 24 h after the proposal until `mintClose`; refused when that window would last less than 1 h. Minting of the
     * series is suspended while the proposal is pending, and the execution window lasts at least one hour. One proposal
     * per series, ever. The cancellation price is the TWAP of the hour that starts at the proposal; on 0.5 % deviation
     * feeds that hour often holds no new round, so the price can already be on chain when the owner commits.
     */
    function proposeCancel(uint256 seriesId) external onlyOwner {
        Series storage s = _seriesOf(seriesId);
        if (s.settled) revert AlreadySettled();
        if (s.cancelProposedAt != 0) revert CancelAlreadyProposed();
        uint64 eta = uint64(block.timestamp) + TIMELOCK;
        // The execution window [eta, mintClose] must last at least one hour, never a single second.
        if (uint256(eta) + 1 hours > s.mintClose) revert TooLate();
        s.cancelProposedAt = uint64(block.timestamp);
        emit CancelProposed(seriesId, eta, s.mintClose);
    }

    /// @notice Withdraws a cancellation proposal, only during the first 5 minutes after it (before the price hour is known);
    /// minting resumes. The series cannot be proposed for cancellation again.
    function revokeCancel(uint256 seriesId) external onlyOwner {
        Series storage s = _seriesOf(seriesId);
        if (s.settled) revert AlreadySettled();
        if (s.cancelled || !_cancelPending(s)) revert NoPendingCancel();
        if (block.timestamp >= uint256(s.cancelProposedAt) + CANCEL_REVOKE_WINDOW) revert TooLate();
        s.cancelRevoked = true;
        emit CancelRevoked(seriesId);
    }

    /**
     * @notice Cancels a series. Anyone, from 24 h after the proposal until `mintClose` (a proposal not revoked in its
     * first 5 minutes is bound to be executed: nobody can let it lapse by waiting). Minting stops at once. The series then
     * settles through `settle` (anyone) at the TWAP of the hour that starts at the proposal, clamped to the band,
     * with no settlement fee; through `settleFallback` on the round in force at the window end when `settle` cannot
     * run; at 0.5 / 0.5 through `settleNeutral` as the last resort.
     */
    function executeCancel(uint256 seriesId) external {
        Series storage s = _seriesOf(seriesId);
        if (s.settled) revert AlreadySettled();
        if (s.cancelProposedAt == 0 || s.cancelRevoked || s.cancelled) revert NoPendingCancel();
        if (block.timestamp < s.cancelProposedAt + TIMELOCK) revert TooEarly();
        if (block.timestamp > s.mintClose) revert TooLate();
        s.cancelled = true;
        emit CancelExecuted(seriesId);
    }

    function renounceOwnership() public pure override {
        revert RenounceDisabled();
    }

    // ----------------------------------------------------------------------------------------------------------------
    // Series lifecycle
    // ----------------------------------------------------------------------------------------------------------------

    /**
     * @notice Opens the series of a slot. Anyone, from start + 30 min to expiry - 27 h, once per slot. A fee proposal
     * that is executable and not lapsed is applied first, so the fees of the series do not depend on the caller.
     * @param startHint Id of the feed round in force at the slot start under the canonical rule (contract notice).
     */
    function createSeries(uint256 marketId, uint256 slotIndex, uint80 startHint)
        external
        nonReentrant
        returns (uint256 seriesId)
    {
        if (isPaused) revert IsPaused();
        Market storage m = _market(marketId);
        if (slotIndex >= _slots[marketId].length) revert UnknownSlot();
        Slot memory slot = _slots[marketId][slotIndex];
        uint256 existing = seriesBySlot[marketId][slotIndex];
        if (existing != 0) revert SeriesExists(existing);
        if (block.timestamp <= slot.start + OPEN_WINDOW) revert TooEarly();
        if (block.timestamp >= slot.expiry - CREATE_CLOSE_BEFORE) revert TooLate();

        uint256 p0 = _twap(m.feed, m.heartbeatMax, slot.start, slot.start + OPEN_WINDOW, startHint);
        uint256 pMin = p0 * (BPS - m.bandBps) / BPS;
        uint256 pMax = p0 * (BPS + m.bandBps) / BPS;
        if (pMin == 0 || pMax <= pMin) revert BadPriceRange();

        PendingFees memory pf = pendingFees;
        if (
            pf.executableAt != 0 && block.timestamp >= pf.executableAt
                && block.timestamp <= uint256(pf.executableAt) + FEE_PROPOSAL_WINDOW
        ) _applyFees(pf);

        seriesId = ++seriesCount;
        seriesBySlot[marketId][slotIndex] = seriesId;
        Series storage s = _series[seriesId];
        s.marketId = uint32(marketId);
        s.slotIndex = uint32(slotIndex);
        s.startTime = slot.start;
        s.expiry = slot.expiry;
        s.mintClose = slot.expiry - MINT_CLOSE_BEFORE;
        s.heartbeatMax = m.heartbeatMax;
        s.bandBps = m.bandBps;
        s.mintFeeBps = mintFeeBps;
        s.settleFeeBps = settleFeeBps;
        s.feed = m.feed;
        s.p0 = p0;
        s.pMin = pMin;
        s.pMax = pMax;
        (s.longToken, s.shortToken) = _deployTokens(m.symbol, slot.expiry, seriesId);
        _emitCreated(seriesId, s);
    }

    /**
     * @notice Deposits `amount` + mint fee in USDG and mints `amount` Long and `amount` Short to `receiver`.
     * Anyone, before `mintClose`, when not paused. The caller must approve `previewMint` total first.
     */
    function mint(uint256 seriesId, uint256 amount, address receiver) external nonReentrant {
        if (isPaused) revert IsPaused();
        if (receiver == address(0)) revert ZeroAddress();
        Series storage s = _seriesOf(seriesId);
        if (s.settled) revert AlreadySettled();
        if (block.timestamp >= s.mintClose) revert MintClosed();
        if (s.cancelled || _cancelPending(s)) revert CancelPending();
        if (amount < MIN_MINT) revert BelowMinimum();
        Market storage m = _markets[s.marketId];
        if (m.openCollateral + amount > m.depositCap) revert DepositCapExceeded();
        uint256 cap = m.perAddressCap;
        uint256 got = mintedBy[seriesId][msg.sender] + amount;
        if (cap != 0 && got > cap) revert PerAddressCapExceeded();
        mintedBy[seriesId][msg.sender] = got;

        uint256 fee = _ceilBps(amount, s.mintFeeBps);
        uint256 total = amount + fee;
        uint256 before = usdg.balanceOf(address(this));
        usdg.safeTransferFrom(msg.sender, address(this), total);
        if (usdg.balanceOf(address(this)) - before < total) revert TransferShortfall();

        s.collateral += amount;
        m.openCollateral += amount;
        accruedFees += fee;
        TrnchLspToken(s.longToken).mint(receiver, amount);
        TrnchLspToken(s.shortToken).mint(receiver, amount);
        emit Minted(seriesId, msg.sender, receiver, amount, fee);
    }

    /// @notice Burns `amount` Long and `amount` Short of the caller and returns `amount` USDG. Free, never paused.
    function recombine(uint256 seriesId, uint256 amount, address receiver) external nonReentrant {
        if (receiver == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        Series storage s = _seriesOf(seriesId);
        if (s.settled) revert AlreadySettled();
        TrnchLspToken(s.longToken).burn(msg.sender, amount);
        TrnchLspToken(s.shortToken).burn(msg.sender, amount);
        s.collateral -= amount;
        _markets[s.marketId].openCollateral -= amount;
        usdg.safeTransfer(receiver, amount);
        emit Recombined(seriesId, msg.sender, receiver, amount);
    }

    /**
     * @notice Settles a series on the TWAP of the last hour before expiry. Anyone, after expiry. A cancelled series
     * settles at once on the TWAP of the hour that starts at the cancellation proposal, clamped to the band.
     * @param startRoundId Id of the round in force at the window start (`expiry - 1 h`, or the proposal time when
     * cancelled) under the canonical rule (contract notice).
     */
    function settle(uint256 seriesId, uint80 startRoundId) external nonReentrant {
        Series storage s = _seriesOf(seriesId);
        if (s.settled) revert AlreadySettled();
        (uint256 start, uint256 end) = _window(s);
        if (!s.cancelled && block.timestamp <= end) revert TooEarly();
        uint256 price = _twap(s.feed, s.heartbeatMax, start, end, startRoundId);
        _settleWith(s, price, payoutAt(price, s.pMin, s.pMax));
        emit Settled(seriesId, price, s.longPayout, false);
    }

    /**
     * @notice Settlement when `settle` is impossible (market closed several days, sequencer down, phase change inside
     * the window, window not walkable). Anyone, 72 h after the window end (expiry, or the end of the cancellation hour
     * when the series is cancelled), as long as the series is not settled.
     * @param roundId The last round published at or before the window end (the round in force there under the
     * canonical rule); any other id reverts. Its price is used if positive, however old; otherwise this reverts and
     * `settleNeutral` remains. A feed that no longer answers reverts too: `settleNeutral` after 14 days.
     */
    function settleFallback(uint256 seriesId, uint80 roundId) external nonReentrant {
        Series storage s = _seriesOf(seriesId);
        if (s.settled) revert AlreadySettled();
        (, uint256 end) = _window(s);
        if (block.timestamp <= end + FALLBACK_DELAY) revert TooEarly();
        Round memory r = _inForce(s.feed, roundId, end, end);
        if (r.answer <= 0) revert InvalidPrice();
        uint256 price = uint256(r.answer);
        _settleFallbackWith(seriesId, s, price, payoutAt(price, s.pMin, s.pMax));
    }

    /**
     * @notice Terminal path: a series still not settled 14 days after expiry (dead feed, window not walkable, feed that
     * burns all gas, more than `MAX_ROUNDS` rounds...) settles at 0.5 / 0.5, a cancelled one included. Anyone.
     * @dev It does not check that `settle` or `settleFallback` would have worked: a series that nobody settled in 14
     * days (while both paths were open) is settled neutral by the first caller. See SECURITY.md.
     */
    function settleNeutral(uint256 seriesId) external nonReentrant {
        Series storage s = _seriesOf(seriesId);
        if (s.settled) revert AlreadySettled();
        if (block.timestamp <= uint256(s.expiry) + NEUTRAL_DELAY) revert TooEarly();
        _settleFallbackWith(seriesId, s, 0, ONE / 2);
    }

    /**
     * @notice Burns Long and Short of the caller after settlement and pays
     * floor(long x longPayout) + floor(short x shortPayout), minus the settlement fee (rounded up).
     */
    function redeem(uint256 seriesId, uint256 longAmount, uint256 shortAmount, address receiver) external nonReentrant {
        if (receiver == address(0)) revert ZeroAddress();
        if (longAmount == 0 && shortAmount == 0) revert ZeroAmount();
        Series storage s = _seriesOf(seriesId);
        if (!s.settled) revert NotSettled();
        (uint256 gross, uint256 fee) = _redeemFrom(s, msg.sender, receiver, longAmount, shortAmount);
        emit Redeemed(seriesId, msg.sender, receiver, longAmount, shortAmount, gross, fee);
    }

    /**
     * @notice Keeper path of `redeem`: after settlement, anyone burns ALL the Long and Short of `holder` and the USDG
     * goes to `holder`, never to the caller (the core is the only burner, no allowance is needed). Same checks,
     * rounding, fee and collateral bound as `redeem`; emits `Redeemed(seriesId, holder, holder, ...)`. Only for
     * holders without code (plain accounts): a contract (pool, vault, escrow, smart or EIP-7702 wallet) could be
     * harmed by a forced conversion and redeems itself with `redeem`; reverts with `HolderHasCode` otherwise.
     * Reverts with `ZeroAmount` if `holder` holds neither side.
     * Not pausable. Reverts if USDG refuses the transfer to `holder` (for instance a freeze): use `redeemFor` alone
     * for the other holders, `redeemForMany` reverts as a whole.
     */
    function redeemFor(uint256 seriesId, address holder) external nonReentrant {
        Series storage s = _seriesOf(seriesId);
        if (!s.settled) revert NotSettled();
        if (holder.code.length != 0) revert HolderHasCode();
        if (!_redeemAllFor(seriesId, s, holder)) revert ZeroAmount();
    }

    /**
     * @notice `redeemFor` for up to `MAX_REDEEM_BATCH` holders of one series. Holders with no Long and no Short, and
     * holders with code, are skipped without revert. An empty list reverts; a USDG transfer that fails reverts the
     * whole batch.
     */
    function redeemForMany(uint256 seriesId, address[] calldata holders) external nonReentrant {
        uint256 n = holders.length;
        if (n == 0) revert EmptyBatch();
        if (n > MAX_REDEEM_BATCH) revert BatchTooLarge();
        Series storage s = _seriesOf(seriesId);
        if (!s.settled) revert NotSettled();
        for (uint256 i; i < n; ++i) {
            _redeemAllFor(seriesId, s, holders[i]);
        }
    }

    /// @dev Burns every side token of `holder`, pays `holder`, emits `Redeemed`. False if `holder` has code or
    /// nothing to burn.
    function _redeemAllFor(uint256 seriesId, Series storage s, address holder) private returns (bool) {
        if (holder.code.length != 0) return false;
        uint256 longAmount = TrnchLspToken(s.longToken).balanceOf(holder);
        uint256 shortAmount = TrnchLspToken(s.shortToken).balanceOf(holder);
        if (longAmount == 0 && shortAmount == 0) return false;
        (uint256 gross, uint256 fee) = _redeemFrom(s, holder, holder, longAmount, shortAmount);
        emit Redeemed(seriesId, holder, holder, longAmount, shortAmount, gross, fee);
        return true;
    }

    /// @dev Shared body of `redeem` and `redeemFor`: burn from `from`, floor payouts, bound by collateral, pay `to`.
    function _redeemFrom(Series storage s, address from, address to, uint256 longAmount, uint256 shortAmount)
        private
        returns (uint256 gross, uint256 fee)
    {
        if (longAmount != 0) TrnchLspToken(s.longToken).burn(from, longAmount);
        if (shortAmount != 0) TrnchLspToken(s.shortToken).burn(from, shortAmount);
        uint256 net;
        (gross, fee, net) = _redeemAmounts(s, longAmount, shortAmount);
        if (gross > s.collateral) revert CollateralExceeded();
        s.collateral -= gross;
        accruedFees += fee;
        if (net != 0) usdg.safeTransfer(to, net);
    }

    // ----------------------------------------------------------------------------------------------------------------
    // Views
    // ----------------------------------------------------------------------------------------------------------------

    /// @notice Everything about a series.
    function series(uint256 seriesId) external view returns (Series memory) {
        return _series[seriesId];
    }

    /// @notice Everything about a market.
    function marketOf(uint256 marketId) external view returns (Market memory) {
        return _markets[marketId];
    }

    /// @notice Number of slots of a market.
    function slotCount(uint256 marketId) external view returns (uint256) {
        return _slots[marketId].length;
    }

    /// @notice One slot of a market.
    function slotOf(uint256 marketId, uint256 slotIndex) external view returns (Slot memory) {
        return _slots[marketId][slotIndex];
    }

    /// @notice Cancellation state: pending (minting suspended), executable from `executableAt` to `deadline`.
    function cancelState(uint256 seriesId) external view returns (bool pending, uint64 executableAt, uint64 deadline) {
        Series storage s = _seriesOf(seriesId);
        if (s.cancelProposedAt == 0 || s.cancelRevoked || s.settled) return (false, 0, 0);
        return (_cancelPending(s), s.cancelProposedAt + TIMELOCK, s.mintClose);
    }

    /// @notice USDG to approve and pay for `amount` pairs, and the fee inside it.
    function previewMint(uint256 seriesId, uint256 amount) external view returns (uint256 total, uint256 fee) {
        fee = _ceilBps(amount, _seriesOf(seriesId).mintFeeBps);
        total = amount + fee;
    }

    /// @notice What `redeem` would pay now; zeros before settlement.
    function previewRedeem(uint256 seriesId, uint256 longAmount, uint256 shortAmount)
        external
        view
        returns (uint256 gross, uint256 fee, uint256 net)
    {
        Series storage s = _seriesOf(seriesId);
        if (!s.settled) return (0, 0, 0);
        return _redeemAmounts(s, longAmount, shortAmount);
    }

    /// @notice Long payout (scale `ONE`) for a price and a range: clamp((price - pMin) / (pMax - pMin), 0, 1).
    function payoutAt(uint256 price, uint256 pMin, uint256 pMax) public pure returns (uint256) {
        if (price <= pMin) return 0;
        if (price >= pMax) return ONE;
        return (price - pMin) * ONE / (pMax - pMin);
    }

    // ----------------------------------------------------------------------------------------------------------------
    // Internals
    // ----------------------------------------------------------------------------------------------------------------

    function _market(uint256 marketId) private view returns (Market storage m) {
        m = _markets[marketId];
        if (m.feed == address(0)) revert UnknownMarket();
    }

    function _seriesOf(uint256 seriesId) private view returns (Series storage s) {
        s = _series[seriesId];
        if (s.longToken == address(0)) revert UnknownSeries();
    }

    function _ceilBps(uint256 amount, uint256 bps) private pure returns (uint256) {
        return (amount * bps + BPS - 1) / BPS;
    }

    function _redeemAmounts(Series storage s, uint256 longAmount, uint256 shortAmount)
        private
        view
        returns (uint256 gross, uint256 fee, uint256 net)
    {
        uint256 lp = s.longPayout;
        gross = longAmount * lp / ONE + shortAmount * (ONE - lp) / ONE;
        fee = s.cancelled ? 0 : _ceilBps(gross, s.settleFeeBps);
        net = gross - fee;
    }

    function _settleFallbackWith(uint256 seriesId, Series storage s, uint256 price, uint256 lp) private {
        s.fallbackUsed = true;
        _settleWith(s, price, lp);
        emit Settled(seriesId, price, lp, true);
    }

    /// @dev A cancellation proposal is pending until it is revoked or past its deadline (it stays so once executed).
    function _cancelPending(Series storage s) private view returns (bool) {
        return s.cancelProposedAt != 0 && !s.cancelRevoked && block.timestamp <= s.mintClose;
    }

    /// @dev Price window: the last hour before expiry, or the hour that starts at the cancellation proposal.
    function _window(Series storage s) private view returns (uint256 start, uint256 end) {
        if (s.cancelled) return (s.cancelProposedAt, uint256(s.cancelProposedAt) + SETTLE_WINDOW);
        return (uint256(s.expiry) - SETTLE_WINDOW, s.expiry);
    }

    function _settleWith(Series storage s, uint256 price, uint256 lp) private {
        s.settled = true;
        s.settlePrice = price;
        s.longPayout = lp;
        _markets[s.marketId].openCollateral -= s.collateral;
    }

    function _deployTokens(string memory symbol, uint64 expiry, uint256 seriesId)
        private
        returns (address longToken, address shortToken)
    {
        (uint256 y, uint256 mo, uint256 d) = _date(expiry);
        string memory iso = string.concat(Strings.toString(y), "-", _two(mo), "-", _two(d));
        string memory short6 = string.concat(_two(y % 100), _two(mo), _two(d));
        longToken = address(
            new TrnchLspToken(string.concat(symbol, " Long ", iso), string.concat(symbol, "L-", short6), seriesId, true)
        );
        shortToken = address(
            new TrnchLspToken(
                string.concat(symbol, " Short ", iso), string.concat(symbol, "S-", short6), seriesId, false
            )
        );
    }

    function _emitCreated(uint256 seriesId, Series storage s) private {
        emit SeriesCreated(
            seriesId,
            s.marketId,
            s.slotIndex,
            s.longToken,
            s.shortToken,
            s.p0,
            s.pMin,
            s.pMax,
            s.expiry,
            s.mintClose,
            s.mintFeeBps,
            s.settleFeeBps
        );
    }

    /**
     * @dev Time-weighted average of the feed over [windowStart, windowEnd]. `hint` must be the round in force at
     * `windowStart` under the canonical rule, not older than `heartbeatMax`. The price changes inside the window are
     * then walked in order; each price counts until the next one, the last one until `windowEnd`. One aggregator
     * phase only: reverts `PhaseChange` if the proxy moved to a new phase at or before `windowEnd`.
     */
    function _twap(address feed, uint256 heartbeatMax, uint256 windowStart, uint256 windowEnd, uint80 hint)
        private
        view
        returns (uint256)
    {
        Round memory cur = _inForce(feed, hint, windowStart, windowEnd);
        if (cur.at + heartbeatMax < windowStart) revert FeedStale();
        if (cur.answer <= 0) revert InvalidPrice();

        uint256 t = windowStart;
        uint256 sum;
        for (uint256 i;; ++i) {
            Round memory nxt = _next(feed, cur);
            if (nxt.at == 0 || nxt.at > windowEnd) break;
            if (i == MAX_ROUNDS) revert TooManyRounds();
            if (nxt.answer <= 0) revert InvalidPrice();
            sum += uint256(cur.answer) * (nxt.at - t);
            t = nxt.at;
            cur = nxt;
        }
        sum += uint256(cur.answer) * (windowEnd - t);
        return sum / (windowEnd - windowStart);
    }

    /**
     * @dev Checks that `id` is the round in force at `t` and returns it: published at or before `t` (`HintTooLate`),
     * with no later round of its phase published at or before `t` (`HintTooEarly`). Reverts `PhaseChange` if the
     * proxy has a newer phase whose round 1 was published at or before `end`.
     */
    function _inForce(address feed, uint80 id, uint256 t, uint256 end) private view returns (Round memory r) {
        r = _read(feed, id);
        if (r.at == 0) revert RoundMissing();
        if (r.at > t) revert HintTooLate();
        (bool ok, uint256 last,) = _latest(feed);
        if (!ok) revert RoundMissing();
        uint256 base = uint256(id) >> 64;
        for (uint256 k = base + 1; k <= last; ++k) {
            uint256 at = _read(feed, uint80((k << 64) | 1)).at;
            if (at != 0 && at <= end) revert PhaseChange();
        }
        uint256 nextAt = _next(feed, r).at;
        if (nextAt != 0 && nextAt <= t) revert HintTooEarly();
    }

    /// @dev The successor of `cur` in its phase; `at == 0` when none.
    function _next(address feed, Round memory cur) private view returns (Round memory r) {
        if (uint64(cur.id) != type(uint64).max) r = _read(feed, cur.id + 1);
        if (r.at != 0 && r.at < cur.at) revert NonMonotonic();
    }

    /**
     * @dev Reads a round; `at == 0` means "no such round" (a revert, a short answer or `updatedAt == 0`). A failed call
     * that left less than 1/64 of the gas reverts instead, so a caller cannot make a round look missing by sending too
     * little gas.
     */
    function _read(address feed, uint80 id) private view returns (Round memory r) {
        (bool ok, bytes memory data) = _call(feed, abi.encodeCall(IAggregatorV3.getRoundData, (id)));
        if (!ok) return r;
        r.id = id;
        (, r.answer,, r.at,) = abi.decode(data, (uint256, int256, uint256, uint256, uint256));
    }

    /// @dev `latestRoundData`: `ok` false when the feed no longer answers; `phase` is the proxy's current phase.
    function _latest(address feed) private view returns (bool ok, uint256 phase, uint256 at) {
        bytes memory data;
        (ok, data) = _call(feed, abi.encodeCall(IAggregatorV3.latestRoundData, ()));
        if (!ok) return (ok, 0, 0);
        uint256 id;
        (id,,, at,) = abi.decode(data, (uint256, int256, uint256, uint256, uint256));
        phase = uint16(id >> 64);
    }

    /// @dev Static call with the 1/64 gas guard; `ok` false on a revert or an answer shorter than 5 words.
    function _call(address feed, bytes memory payload) private view returns (bool ok, bytes memory data) {
        uint256 gasBefore = gasleft();
        (ok, data) = feed.staticcall(payload);
        if (!ok || data.length < 160) {
            if (gasleft() <= gasBefore / 64) revert InsufficientGas();
            ok = false;
        }
    }

    /// @dev Civil date (UTC) of a unix time.
    function _date(uint256 ts) private pure returns (uint256 y, uint256 m, uint256 d) {
        uint256 z = ts / 86400 + 719468;
        uint256 era = z / 146097;
        uint256 doe = z - era * 146097;
        uint256 yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
        uint256 doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
        uint256 mp = (5 * doy + 2) / 153;
        d = doy - (153 * mp + 2) / 5 + 1;
        m = mp < 10 ? mp + 3 : mp - 9;
        y = yoe + era * 400 + (m <= 2 ? 1 : 0);
    }

    function _two(uint256 v) private pure returns (string memory) {
        return string(abi.encodePacked(bytes1(uint8(48 + v / 10)), bytes1(uint8(48 + v % 10))));
    }
}
