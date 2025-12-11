// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

// Uniswap v4 Imports
import {BaseHook} from "v4-periphery/src/utils/BaseHook.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {SwapParams, ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {BalanceDelta, toBalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary, toBeforeSwapDelta} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {SafeCast} from "@uniswap/v4-core/src/libraries/SafeCast.sol";
import {CurrencySettler} from "@uniswap/v4-core/test/utils/CurrencySettler.sol";

// FHE Imports
import {FHE, InEuint128, euint128, ebool} from "@fhenixprotocol/cofhe-contracts/FHE.sol";

// OpenZeppelin
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

// Interface
import {IDutchAuctionHook} from "./interface/IDutchAuctionHook.sol";

/// @title DutchAuctionHook
/// @notice Encrypted Dutch auction hook for Uniswap v4 with atomic settlement
/// @dev Uses FHE to encrypt auction parameters, prices, and bids
/// @dev Implements Strategy B (escrow + async reveal + refund) for token settlement
contract DutchAuctionHook is BaseHook, IDutchAuctionHook, ReentrancyGuard {
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;
    using CurrencySettler for Currency;
    using SafeERC20 for IERC20;
    using SafeCast for int256;
    using SafeCast for uint256;

    // ============ CONSTANTS ============
    
    /// @notice Timeout for stale pending bids (in blocks)
    uint256 public constant PENDING_BID_TIMEOUT = 256;
    
    /// @notice Maximum value for int128 (for safe casting)
    uint128 public constant MAX_INT128 = uint128(type(int128).max);

    // ============ STATE ============

    /// @notice Auction configuration for each pool
    mapping(PoolId => AuctionConfig) public auctionConfigs;

    /// @notice Auction runtime state for each pool
    mapping(PoolId => AuctionState) public auctionStates;
    
    /// @notice Store PoolKey for each poolId (needed for currency lookups)
    mapping(PoolId => PoolKey) private poolKeys;

    /// @notice Pending bid storage - supports multiple concurrent bids
    /// @dev Key is keccak256(poolId, bidder, nonce, blockNumber)
    mapping(PoolId => mapping(bytes32 => PendingBid)) private pendingBids;
    
    /// @notice Bidder nonces for unique swap keys
    mapping(PoolId => mapping(address => uint256)) public bidderNonces;
    
    /// @notice Track active swap keys per pool (for cleanup) - array for iteration
    mapping(PoolId => bytes32[]) private activeBidKeys;
    
    /// @notice Index mapping for O(1) removal from activeBidKeys
    /// @dev Value is index + 1 (0 means not present)
    mapping(PoolId => mapping(bytes32 => uint256)) private activeBidIndex;
    
    /// @notice Latest swap key per bidder for quick lookup
    mapping(PoolId => mapping(address => bytes32)) private latestBidKey;
    
    /// @notice Authorized settlement oracle addresses
    mapping(address => bool) public settlementOracles;

    /// @notice Pending bid structure with escrow info
    struct PendingBid {
        address bidder;
        euint128 maxPrice;
        euint128 amount;
        ebool isValid;
        euint128 settlementAmount;
        euint128 totalPayment;
        uint128 maxPaymentEscrowed;    // Plaintext max payment escrowed
        uint128 amountPlain;           // Plaintext bid amount (for settlement cap)
        uint256 createdAtBlock;
        bool hasPending;
        bool settlementRequested;      // Whether async settlement was requested
        bool settlementProcessed;      // Whether settlement has been finalized (prevent replay)
    }

    // ============ ENCRYPTED CONSTANTS ============

    euint128 private immutable ENCRYPTED_ZERO;
    euint128 private immutable ENCRYPTED_ONE;
    ebool private immutable ENCRYPTED_TRUE;
    ebool private immutable ENCRYPTED_FALSE;

    // ============ CONSTRUCTOR ============

    constructor(IPoolManager _poolManager) BaseHook(_poolManager) {
        // Initialize encrypted constants
        ENCRYPTED_ZERO = FHE.asEuint128(0);
        ENCRYPTED_ONE = FHE.asEuint128(1);
        ENCRYPTED_TRUE = FHE.asEbool(true);
        ENCRYPTED_FALSE = FHE.asEbool(false);

        // Grant this contract access to constants
        FHE.allowThis(ENCRYPTED_ZERO);
        FHE.allowThis(ENCRYPTED_ONE);
        FHE.allowThis(ENCRYPTED_TRUE);
        FHE.allowThis(ENCRYPTED_FALSE);
        
        // Contract deployer is initial oracle
        settlementOracles[msg.sender] = true;
    }

    // ============ MODIFIERS ============
    
    modifier onlyOracle() {
        if (!settlementOracles[msg.sender]) {
            revert NotAuthorizedOracle();
        }
        _;
    }

    // ============ HOOK PERMISSIONS ============

    function getHookPermissions()
        public
        pure
        override
        returns (Hooks.Permissions memory)
    {
        return Hooks.Permissions({
            beforeInitialize: true,
            afterInitialize: true,
            beforeAddLiquidity: false,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: true,   // Hook handles swap via custom deltas
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    // ============ HOOK IMPLEMENTATIONS ============

    function _beforeInitialize(
        address,
        PoolKey calldata,
        uint160
    ) internal pure override returns (bytes4) {
        return BaseHook.beforeInitialize.selector;
    }

    function _afterInitialize(
        address,
        PoolKey calldata key,
        uint160,
        int24
    ) internal override returns (bytes4) {
        // Store the pool key for later currency lookups
        PoolId poolId = key.toId();
        poolKeys[poolId] = key;
        return BaseHook.afterInitialize.selector;
    }

    /// @notice Called before swap - validate bid, escrow payment, record pending bid
    /// @dev hookData format: abi.encode(address bidder, uint128 maxPrice, uint128 amount, uint128 maxPayment)
    ///      NOTE: In production, maxPrice and amount should be encrypted. Current implementation
    ///      uses plaintext due to FHE signature verification constraints.
    ///      The hook performs actual token transfer (escrow) here.
    ///      The bidder address is passed in hookData because in v4, sender is the router, not the user.
    function _beforeSwap(
        address sender,
        PoolKey calldata key,
        SwapParams calldata params,
        bytes calldata hookData
    ) internal override returns (bytes4, BeforeSwapDelta, uint24) {
        PoolId poolId = key.toId();
        AuctionConfig storage config = auctionConfigs[poolId];

        // Check if auction exists
        if (config.creator == address(0)) {
            revert AuctionNotFound();
        }

        // Public time window check
        if (block.number >= config.endBlock) {
            revert AuctionNotActive();
        }

        // Only allow buying auction tokens (zeroForOne = true means paying currency0 to get currency1)
        if (!params.zeroForOne) {
            revert InvalidSwapDirection();
        }

        // If no hookData, treat as regular swap (no auction bid)
        if (hookData.length == 0) {
            return (BaseHook.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
        }

        // Decode hookData: bidder address + plaintext bid params
        // Format: (address bidder, uint128 maxPricePlain, uint128 amountPlain, uint128 maxPaymentPlain)
        (
            address bidder,
            uint128 maxPricePlain,
            uint128 amountPlain,
            uint128 maxPaymentPlain
        ) = abi.decode(hookData, (address, uint128, uint128, uint128));
        
        // Safe cast check for maxPaymentPlain
        if (maxPaymentPlain > MAX_INT128) {
            revert ValueExceedsInt128Max();
        }

        // Encrypt the plaintext values inside the hook
        euint128 bidMaxPrice = FHE.asEuint128(maxPricePlain);
        euint128 bidAmount = FHE.asEuint128(amountPlain);
        FHE.allowThis(bidMaxPrice);
        FHE.allowThis(bidAmount);

        // Generate unique swap key using the actual bidder address
        uint256 nonce = bidderNonces[poolId][bidder]++;
        bytes32 swapKey = keccak256(abi.encodePacked(poolId, bidder, nonce, block.number));

        // Compute current price
        euint128 currentPrice = _computeCurrentPrice(poolId);

        // Validate bid using encrypted comparisons
        AuctionState storage state = auctionStates[poolId];
        
        // Check 1: bid price >= current price
        ebool priceValid = FHE.gte(bidMaxPrice, currentPrice);

        // Check 2: bid amount > 0
        ebool hasAmount = FHE.gt(bidAmount, ENCRYPTED_ZERO);

        // Check 3: remaining supply > 0
        ebool hasRemaining = FHE.gt(state.remainingAmount, ENCRYPTED_ZERO);

        // Combine all checks
        ebool bidIsValid = FHE.and(priceValid, FHE.and(hasAmount, FHE.and(hasRemaining, state.isActive)));
        FHE.allowThis(bidIsValid);

        // Compute settlement amount (capped at remaining)
        ebool exceedsRemaining = FHE.gt(bidAmount, state.remainingAmount);
        euint128 cappedAmount = FHE.select(exceedsRemaining, state.remainingAmount, bidAmount);
        euint128 settlementAmount = FHE.select(bidIsValid, cappedAmount, ENCRYPTED_ZERO);
        FHE.allowThis(settlementAmount);

        // Compute total payment (encrypted)
        euint128 totalPayment = FHE.mul(settlementAmount, currentPrice);
        FHE.allowThis(totalPayment);

        // ESCROW via PoolManager's take mechanism:
        // The router has transferred tokens from bidder to PoolManager.
        // We take those tokens from PoolManager to this hook for escrow.
        // This properly tracks the delta - we're absorbing the swap input.
        poolManager.take(key.currency0, address(this), maxPaymentPlain);

        // Store pending bid with escrow info (use bidder, not sender)
        PendingBid storage pending = pendingBids[poolId][swapKey];
        pending.bidder = bidder;
        pending.maxPrice = bidMaxPrice;
        pending.amount = bidAmount;
        pending.isValid = bidIsValid;
        pending.settlementAmount = settlementAmount;
        pending.totalPayment = totalPayment;
        pending.maxPaymentEscrowed = maxPaymentPlain;
        pending.amountPlain = amountPlain;  // Store plaintext amount for settlement cap
        pending.createdAtBlock = block.number;
        pending.hasPending = true;
        pending.settlementRequested = false;
        pending.settlementProcessed = false;

        // Track swap key with O(1) removal support
        _addBidKey(poolId, swapKey);
        
        // Track latest key for this bidder (using actual bidder address from hookData)
        latestBidKey[poolId][bidder] = swapKey;

        // Increment bid count
        state.bidCount++;
        emit BidReceived(poolId, bidder, state.bidCount, swapKey);

        // Return BeforeSwapDelta that tells PoolManager we handled the swap:
        // - specifiedDelta = maxPaymentPlain (positive): Hook took this much input
        // - unspecifiedDelta = 0: Hook gives no output now (async settlement)
        // The PoolManager's swap() subtracts hookDelta from the AMM's swap result.
        // Since we took maxPaymentPlain, we report that as our specified delta.
        // The AMM will still try to swap amountSpecified, but our delta offsets it.
        
        // For exact-input swap: amountSpecified is negative (e.g., -10e18)
        // We need to return delta that cancels both input and output from AMM
        // specifiedDelta = -amountSpecified (cancels user's input to AMM)
        // unspecifiedDelta = 0 (no output from hook)
        // But we also took maxPaymentPlain from the pool...
        
        // Actually: manager.take() adds to the hook's delta (hook owes pool)
        // For the delta to balance:
        // 1. User sends maxPaymentPlain to pool (via router)
        // 2. Hook takes maxPaymentPlain from pool (via manager.take)
        // 3. BeforeSwapDelta tells pool how to adjust the swap math
        
        // For the hook to absorb all input and give no output:
        int128 specifiedDelta = int128(uint128(maxPaymentPlain));  // We took maxPayment
        BeforeSwapDelta hookDelta = toBeforeSwapDelta(specifiedDelta, 0);  // No output
        
        return (BaseHook.beforeSwap.selector, hookDelta, 0);
    }

    /// @notice Called after swap - emit settlement request for async decryption
    /// @dev Does NOT do synchronous decryption. Emits event for off-chain oracle.
    /// @dev hookData format for afterSwap: abi.encode(bytes32 swapKey) for deterministic pairing
    ///      If hookData contains bid params format (address, uint128, uint128, uint128), falls back to latestBidKey
    function _afterSwap(
        address sender,
        PoolKey calldata key,
        SwapParams calldata,
        BalanceDelta,
        bytes calldata hookData
    ) internal override returns (bytes4, int128) {
        PoolId poolId = key.toId();
        
        if (hookData.length == 0) {
            return (BaseHook.afterSwap.selector, 0);
        }

        // Try to decode swapKey from hookData for deterministic pairing
        // If hookData is 32 bytes, treat it as swapKey directly
        // Otherwise, try to decode bidder from the bid params format and use latestBidKey
        bytes32 swapKey;
        address bidder;
        if (hookData.length == 32) {
            // Direct swapKey provided (recommended for deterministic pairing)
            swapKey = abi.decode(hookData, (bytes32));
            // Look up bidder from pending bid
            PendingBid storage pending = pendingBids[poolId][swapKey];
            bidder = pending.bidder;
        } else if (hookData.length >= 128) {
            // hookData contains bid params (address, uint128, uint128, uint128) - use latestBidKey
            (bidder,,,) = abi.decode(hookData, (address, uint128, uint128, uint128));
            swapKey = latestBidKey[poolId][bidder];
        } else {
            return (BaseHook.afterSwap.selector, 0);
        }
        
        if (swapKey == bytes32(0)) {
            return (BaseHook.afterSwap.selector, 0);
        }

        PendingBid storage pending = pendingBids[poolId][swapKey];
        
        if (!pending.hasPending || pending.settlementRequested) {
            return (BaseHook.afterSwap.selector, 0);
        }

        // Verify bidder matches (using bidder from hookData, not sender)
        require(pending.bidder == bidder, "Bidder mismatch");
        
        // Mark settlement as requested
        pending.settlementRequested = true;

        // Emit event for off-chain oracle to process async decryption
        // Oracle will call finalizeSettlement() with decrypted values
        emit SettlementRequest(
            poolId,
            swapKey,
            bidder,
            pending.totalPayment,
            pending.settlementAmount
        );

        // Return no delta - actual transfers happen in finalizeSettlement
        return (BaseHook.afterSwap.selector, 0);
    }

    // ============ SETTLEMENT FUNCTIONS ============
    
    /// @notice Finalize settlement with decrypted values (called by oracle)
    /// @dev This is the async callback that performs actual token transfers
    /// @dev SECURITY: Oracle must provide correct decrypted values; sanity checks prevent overspend
    /// @param poolId The pool identifier
    /// @param swapKey The swap key for this settlement
    /// @param actualPayment Decrypted actual payment amount
    /// @param actualSettlement Decrypted settlement amount
    function finalizeSettlement(
        PoolId poolId,
        bytes32 swapKey,
        uint128 actualPayment,
        uint128 actualSettlement
    ) external nonReentrant onlyOracle {
        PendingBid storage pending = pendingBids[poolId][swapKey];
        
        // Check 1: Pending bid exists
        require(pending.hasPending, "NoPendingBid");
        
        // Check 2: Settlement was requested via afterSwap
        require(pending.settlementRequested, "SettlementNotRequested");
        
        // Check 3: Prevent double finalization / replay attack
        require(!pending.settlementProcessed, "AlreadyProcessed");
        
        // Check 4: Oracle sanity - payment cannot exceed escrowed amount
        require(actualPayment <= pending.maxPaymentEscrowed, "Payment>Escrow");
        
        // Check 5: Oracle sanity - settlement cannot exceed bid amount
        // Uses amountPlain stored during bid for cap enforcement
        require(actualSettlement <= pending.amountPlain, "Settlement>BidAmount");
        
        // Mark as processed BEFORE transfers (CEI pattern)
        pending.settlementProcessed = true;
        
        address bidder = pending.bidder;
        uint128 escrowed = pending.maxPaymentEscrowed;
        
        // Get pool key for currency addresses
        PoolKey storage key = poolKeys[poolId];
        AuctionConfig storage config = auctionConfigs[poolId];
        
        address token0 = Currency.unwrap(key.currency0); // payment token
        address token1 = Currency.unwrap(key.currency1); // auction token
        
        // Check 6: Verify contract has sufficient auction tokens
        require(
            IERC20(token1).balanceOf(address(this)) >= actualSettlement,
            "Insufficient auction tokens"
        );
        
        // Check 7: Verify contract has sufficient escrowed payment tokens
        require(
            IERC20(token0).balanceOf(address(this)) >= escrowed,
            "Insufficient escrow balance"
        );
        
        // 1. Transfer auction tokens to bidder (if any settled)
        if (actualSettlement > 0) {
            IERC20(token1).safeTransfer(bidder, actualSettlement);
        }
        
        // 2. Transfer actual payment to auction creator
        if (actualPayment > 0) {
            IERC20(token0).safeTransfer(config.creator, actualPayment);
        }
        
        // 3. Refund excess escrow to bidder
        uint128 refundAmount = escrowed > actualPayment ? escrowed - actualPayment : 0;
        if (refundAmount > 0) {
            IERC20(token0).safeTransfer(bidder, refundAmount);
            emit EscrowRefunded(poolId, bidder, refundAmount);
        }
        
        // 4. Update auction state with plaintext settlement
        //    We create an encrypted value from plaintext for state update
        euint128 settledAmountEnc = FHE.asEuint128(actualSettlement);
        FHE.allowThis(settledAmountEnc);
        _updateAuctionState(poolId, settledAmountEnc);
        
        // 5. Clear pending bid flags
        pending.hasPending = false;
        pending.settlementRequested = false;
        _removeBidKey(poolId, swapKey);
        
        // Clear latest key if it matches
        if (latestBidKey[poolId][bidder] == swapKey) {
            delete latestBidKey[poolId][bidder];
        }
        
        emit SettlementProcessed(
            poolId,
            bidder,
            auctionStates[poolId].bidCount,
            actualPayment,
            actualSettlement,
            refundAmount
        );
    }
    
    /// @notice Add or remove settlement oracle authorization
    /// @param oracle The oracle address
    /// @param authorized Whether to authorize or revoke
    function setSettlementOracle(address oracle, bool authorized) external {
        // Only existing oracle can add/remove others
        if (!settlementOracles[msg.sender]) {
            revert NotAuthorizedOracle();
        }
        settlementOracles[oracle] = authorized;
    }

    // ============ INTERNAL HELPERS ============

    /// @notice Add bid key with O(1) removal support
    function _addBidKey(PoolId poolId, bytes32 swapKey) internal {
        activeBidKeys[poolId].push(swapKey);
        activeBidIndex[poolId][swapKey] = activeBidKeys[poolId].length; // index + 1
    }
    
    /// @notice Remove bid key in O(1) using swap-and-pop
    function _removeBidKey(PoolId poolId, bytes32 keyToRemove) internal {
        uint256 indexPlus1 = activeBidIndex[poolId][keyToRemove];
        if (indexPlus1 == 0) {
            return; // Not found
        }
        
        uint256 index = indexPlus1 - 1;
        bytes32[] storage keys = activeBidKeys[poolId];
        uint256 lastIndex = keys.length - 1;
        
        if (index != lastIndex) {
            // Swap with last element
            bytes32 lastKey = keys[lastIndex];
            keys[index] = lastKey;
            activeBidIndex[poolId][lastKey] = indexPlus1; // Update index of moved element
        }
        
        keys.pop();
        delete activeBidIndex[poolId][keyToRemove];
    }

    /// @notice Compute current auction price based on block elapsed
    function _computeCurrentPrice(PoolId poolId) internal returns (euint128) {
        AuctionConfig storage config = auctionConfigs[poolId];
        AuctionState storage state = auctionStates[poolId];

        // Use cached price if computed this block
        if (state.priceComputedAtBlock == block.number) {
            return state.currentPrice;
        }

        // Compute elapsed blocks
        euint128 currentBlockEnc = FHE.asEuint128(block.number);
        euint128 startBlockEnc = FHE.asEuint128(config.startBlock);
        euint128 elapsedBlocks = FHE.sub(currentBlockEnc, startBlockEnc);

        // Compute total decay: decay = decayRate * elapsed
        euint128 totalDecay = FHE.mul(config.decayRatePerBlock, elapsedBlocks);

        // Check if decay exceeds starting price (would underflow)
        ebool wouldUnderflow = FHE.gt(totalDecay, config.startingPrice);

        // Compute raw price with underflow protection
        euint128 rawPrice = FHE.select(
            wouldUnderflow,
            ENCRYPTED_ZERO,
            FHE.sub(config.startingPrice, totalDecay)
        );

        // Floor at reserve price
        ebool belowReserve = FHE.lt(rawPrice, config.reservePrice);
        euint128 currentPrice = FHE.select(belowReserve, config.reservePrice, rawPrice);

        // Cache the result
        state.currentPrice = currentPrice;
        state.priceComputedAtBlock = block.number;
        FHE.allowThis(currentPrice);

        return currentPrice;
    }

    /// @notice Update auction state after settlement
    function _updateAuctionState(PoolId poolId, euint128 settledAmount) internal {
        AuctionState storage state = auctionStates[poolId];
        AuctionConfig storage config = auctionConfigs[poolId];

        // Update sold amount
        state.soldAmount = FHE.add(state.soldAmount, settledAmount);
        FHE.allowThis(state.soldAmount);

        // Update remaining
        state.remainingAmount = FHE.sub(state.remainingAmount, settledAmount);
        FHE.allowThis(state.remainingAmount);

        // Increment successful bid count
        state.successfulBidCount = FHE.add(state.successfulBidCount, ENCRYPTED_ONE);
        FHE.allowThis(state.successfulBidCount);

        // Check if auction is complete (sold out)
        ebool isComplete = FHE.gte(state.soldAmount, config.totalAmount);
        state.isActive = FHE.select(isComplete, ENCRYPTED_FALSE, state.isActive);
        FHE.allowThis(state.isActive);
    }

    /// @notice Grant access to encrypted config values
    function _grantConfigAccess(
        address creator,
        euint128 startingPrice,
        euint128 reservePrice,
        euint128 decayRate,
        euint128 totalAmount
    ) internal {
        // Contract access
        FHE.allowThis(startingPrice);
        FHE.allowThis(reservePrice);
        FHE.allowThis(decayRate);
        FHE.allowThis(totalAmount);

        // Creator access
        FHE.allow(startingPrice, creator);
        FHE.allow(reservePrice, creator);
        FHE.allow(decayRate, creator);
        FHE.allow(totalAmount, creator);
    }

    // ============ EXTERNAL FUNCTIONS ============

    /// @inheritdoc IDutchAuctionHook
    function createAuction(
        PoolKey calldata key,
        InEuint128 calldata startingPrice,
        InEuint128 calldata reservePrice,
        InEuint128 calldata decayRatePerBlock,
        InEuint128 calldata totalAmount,
        uint256 durationBlocks
    ) external override nonReentrant {
        PoolId poolId = key.toId();

        // Check if auction already exists
        if (auctionConfigs[poolId].creator != address(0)) {
            revert AuctionAlreadyExists();
        }

        // Convert encrypted inputs
        euint128 startPrice = FHE.asEuint128(startingPrice);
        euint128 resPrice = FHE.asEuint128(reservePrice);
        euint128 decayRate = FHE.asEuint128(decayRatePerBlock);
        euint128 total = FHE.asEuint128(totalAmount);

        // Store configuration
        AuctionConfig storage config = auctionConfigs[poolId];
        config.startingPrice = startPrice;
        config.reservePrice = resPrice;
        config.decayRatePerBlock = decayRate;
        config.totalAmount = total;
        config.startBlock = block.number;
        config.endBlock = block.number + durationBlocks;
        config.creator = msg.sender;
        config.finalized = false;

        // Initialize state
        AuctionState storage state = auctionStates[poolId];
        state.currentPrice = startPrice;
        state.priceComputedAtBlock = block.number;
        state.soldAmount = ENCRYPTED_ZERO;
        state.remainingAmount = total;
        state.isActive = ENCRYPTED_TRUE;
        state.bidCount = 0;
        state.successfulBidCount = ENCRYPTED_ZERO;

        // Grant access
        _grantConfigAccess(msg.sender, startPrice, resPrice, decayRate, total);
        FHE.allowThis(state.currentPrice);
        FHE.allowThis(state.soldAmount);
        FHE.allowThis(state.remainingAmount);
        FHE.allowThis(state.isActive);
        FHE.allowThis(state.successfulBidCount);

        emit AuctionCreated(poolId, msg.sender, block.number, config.endBlock);
    }
    
    /// @notice Deposit auction tokens into the hook for distribution
    /// @dev Auction creator must call this after createAuction
    /// @param key The pool key
    /// @param amount Amount of auction tokens to deposit
    function depositAuctionTokens(PoolKey calldata key, uint256 amount) external nonReentrant {
        PoolId poolId = key.toId();
        AuctionConfig storage config = auctionConfigs[poolId];
        
        if (config.creator != msg.sender) {
            revert NotAuctionCreator();
        }
        
        address token1 = Currency.unwrap(key.currency1);
        IERC20(token1).safeTransferFrom(msg.sender, address(this), amount);
    }

    /// @inheritdoc IDutchAuctionHook
    function finalizeAuction(PoolKey calldata key) external override {
        PoolId poolId = key.toId();
        AuctionConfig storage config = auctionConfigs[poolId];

        if (config.creator == address(0)) {
            revert AuctionNotFound();
        }

        if (block.number < config.endBlock) {
            revert AuctionNotEnded();
        }

        if (config.finalized) {
            return; // Already finalized, no-op
        }

        config.finalized = true;
        emit AuctionFinalized(poolId);
    }

    /// @inheritdoc IDutchAuctionHook
    function requestReveal(PoolKey calldata key) external override {
        PoolId poolId = key.toId();
        AuctionConfig storage config = auctionConfigs[poolId];

        if (!config.finalized) {
            revert AuctionNotFinalized();
        }

        if (msg.sender != config.creator) {
            revert NotAuctionCreator();
        }

        AuctionState storage state = auctionStates[poolId];

        // Request decryption
        FHE.decrypt(state.soldAmount);
        FHE.decrypt(state.currentPrice);
    }

    /// @inheritdoc IDutchAuctionHook
    function getRevealedResults(PoolKey calldata key) external view override returns (
        uint128 totalSold,
        uint128 finalPrice,
        bool ready
    ) {
        PoolId poolId = key.toId();
        AuctionState storage state = auctionStates[poolId];

        bool soldReady;
        bool priceReady;
        (totalSold, soldReady) = FHE.getDecryptResultSafe(state.soldAmount);
        (finalPrice, priceReady) = FHE.getDecryptResultSafe(state.currentPrice);

        ready = soldReady && priceReady;
    }

    // ============ CLEANUP FUNCTIONS ============

    /// @notice Cancel a pending bid after timeout and refund escrow
    /// @param key The pool key
    /// @param swapKey The swap key of the pending bid
    function cancelPendingBid(PoolKey calldata key, bytes32 swapKey) external nonReentrant {
        PoolId poolId = key.toId();
        PendingBid storage pending = pendingBids[poolId][swapKey];

        // Only bidder or after timeout
        bool isOwner = pending.bidder == msg.sender;
        bool isTimedOut = block.number > pending.createdAtBlock + PENDING_BID_TIMEOUT;

        if (!isOwner && !isTimedOut) {
            revert NotAuthorized();
        }

        if (!pending.hasPending) {
            revert NoPendingBid();
        }

        address bidder = pending.bidder;
        uint128 escrowedAmount = pending.maxPaymentEscrowed;

        // Clear pending
        pending.hasPending = false;
        _removeBidKey(poolId, swapKey);
        
        // Clear latest key if it matches
        if (latestBidKey[poolId][bidder] == swapKey) {
            delete latestBidKey[poolId][bidder];
        }

        // ACTUAL REFUND: Transfer escrowed amount back to bidder
        address token0 = Currency.unwrap(key.currency0);
        IERC20(token0).safeTransfer(bidder, escrowedAmount);
        
        emit BidCancelled(poolId, bidder, swapKey, escrowedAmount);
    }

    /// @notice Sweep all stale pending bids for a pool (admin/creator only)
    /// @param key The pool key
    function sweepStaleBids(PoolKey calldata key) external nonReentrant {
        PoolId poolId = key.toId();
        AuctionConfig storage config = auctionConfigs[poolId];

        // Only creator can sweep
        if (msg.sender != config.creator) {
            revert NotAuctionCreator();
        }
        
        address token0 = Currency.unwrap(key.currency0);

        bytes32[] storage keys = activeBidKeys[poolId];
        uint256 i = 0;
        
        while (i < keys.length) {
            bytes32 swapKey = keys[i];
            PendingBid storage pending = pendingBids[poolId][swapKey];
            
            if (pending.hasPending && block.number > pending.createdAtBlock + PENDING_BID_TIMEOUT) {
                address bidder = pending.bidder;
                uint128 escrowedAmount = pending.maxPaymentEscrowed;
                
                pending.hasPending = false;
                
                // Clear latest key if it matches
                if (latestBidKey[poolId][bidder] == swapKey) {
                    delete latestBidKey[poolId][bidder];
                }
                
                // Update index before removal
                uint256 lastIndex = keys.length - 1;
                if (i != lastIndex) {
                    bytes32 lastKey = keys[lastIndex];
                    keys[i] = lastKey;
                    activeBidIndex[poolId][lastKey] = i + 1;
                }
                keys.pop();
                delete activeBidIndex[poolId][swapKey];
                
                // Refund escrow
                IERC20(token0).safeTransfer(bidder, escrowedAmount);
                
                emit BidCancelled(poolId, bidder, swapKey, escrowedAmount);
                // Don't increment i, check the swapped element
            } else {
                i++;
            }
        }
    }

    // ============ VIEW FUNCTIONS ============

    /// @inheritdoc IDutchAuctionHook
    function getAuctionInfo(PoolKey calldata key) external view override returns (
        address creator,
        uint256 startBlock,
        uint256 endBlock,
        bool finalized,
        uint256 bidCount
    ) {
        PoolId poolId = key.toId();
        AuctionConfig storage config = auctionConfigs[poolId];
        AuctionState storage state = auctionStates[poolId];

        return (
            config.creator,
            config.startBlock,
            config.endBlock,
            config.finalized,
            state.bidCount
        );
    }

    /// @inheritdoc IDutchAuctionHook
    function getEncryptedState(PoolKey calldata key) external view override returns (
        euint128 currentPrice,
        euint128 soldAmount,
        euint128 remainingAmount,
        ebool isActive
    ) {
        PoolId poolId = key.toId();
        AuctionState storage state = auctionStates[poolId];

        return (
            state.currentPrice,
            state.soldAmount,
            state.remainingAmount,
            state.isActive
        );
    }

    /// @inheritdoc IDutchAuctionHook
    function isAuctionInTimeWindow(PoolKey calldata key) external view override returns (bool) {
        PoolId poolId = key.toId();
        AuctionConfig storage config = auctionConfigs[poolId];

        return block.number >= config.startBlock && block.number < config.endBlock;
    }

    /// @notice Get pending bid info
    function getPendingBid(PoolKey calldata key, bytes32 swapKey) external view returns (
        address bidder,
        uint128 maxPaymentEscrowed,
        uint256 createdAtBlock,
        bool hasPending
    ) {
        PoolId poolId = key.toId();
        PendingBid storage pending = pendingBids[poolId][swapKey];
        return (
            pending.bidder,
            pending.maxPaymentEscrowed,
            pending.createdAtBlock,
            pending.hasPending
        );
    }

    /// @notice Get bidder nonce
    function getBidderNonce(PoolKey calldata key, address bidder) external view returns (uint256) {
        PoolId poolId = key.toId();
        return bidderNonces[poolId][bidder];
    }

    /// @notice Get count of active bid keys
    function getActiveBidCount(PoolKey calldata key) external view returns (uint256) {
        PoolId poolId = key.toId();
        return activeBidKeys[poolId].length;
    }
    
    /// @notice Get latest bid key for a bidder
    function getLatestBidKey(PoolKey calldata key, address bidder) external view returns (bytes32) {
        PoolId poolId = key.toId();
        return latestBidKey[poolId][bidder];
    }
    
    /// @notice Check if an address is an authorized settlement oracle
    function isSettlementOracle(address addr) external view returns (bool) {
        return settlementOracles[addr];
    }
}
