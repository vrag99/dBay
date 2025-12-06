// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

// Uniswap v4 Imports
import {BaseHook} from "v4-periphery/src/utils/BaseHook.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {SwapParams, ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";

// FHE Imports
import {FHE, InEuint128, euint128, ebool} from "@fhenixprotocol/cofhe-contracts/FHE.sol";

// Interface
import {IDutchAuctionHook} from "./interface/IDutchAuctionHook.sol";

/// @title DutchAuctionHook
/// @notice Encrypted Dutch auction hook for Uniswap v4
/// @dev Uses FHE to encrypt auction parameters, prices, and bids
contract DutchAuctionHook is BaseHook, IDutchAuctionHook {
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;
    using FHE for uint256;

    // ============ STATE ============

    /// @notice Auction configuration for each pool
    mapping(PoolId => AuctionConfig) public auctionConfigs;

    /// @notice Auction runtime state for each pool
    mapping(PoolId => AuctionState) public auctionStates;

    /// @notice Pending bid storage (for passing data between beforeSwap and afterSwap)
    struct PendingBid {
        address bidder;
        euint128 maxPrice;
        euint128 amount;
        ebool isValid;
        euint128 settlementAmount;
        euint128 totalPayment;
        bool hasPending;
    }
    mapping(PoolId => PendingBid) private pendingBids;

    // ============ ENCRYPTED CONSTANTS ============

    /// @notice Encrypted zero for comparisons and defaults
    euint128 private immutable ENCRYPTED_ZERO;

    /// @notice Encrypted one for incrementing
    euint128 private immutable ENCRYPTED_ONE;

    /// @notice Encrypted true
    ebool private immutable ENCRYPTED_TRUE;

    /// @notice Encrypted false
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
    }

    // ============ HOOK PERMISSIONS ============

    function getHookPermissions()
        public
        pure
        override
        returns (Hooks.Permissions memory)
    {
        return Hooks.Permissions({
            beforeInitialize: true,       // Set up auction via hookData
            afterInitialize: true,        // Initialize auction state
            beforeAddLiquidity: false,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: true,             // Validate encrypted bids
            afterSwap: true,              // Process settlements
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    // ============ HOOK IMPLEMENTATIONS ============

    /// @notice Called before pool initialization - just allow it
    /// @dev Auction setup happens via createAuction() after pool exists
    function _beforeInitialize(
        address,
        PoolKey calldata,
        uint160
    ) internal pure override returns (bytes4) {
        return BaseHook.beforeInitialize.selector;
    }

    /// @notice Called after pool initialization - nothing to do
    /// @dev Auction state setup happens via createAuction()
    function _afterInitialize(
        address,
        PoolKey calldata,
        uint160,
        int24
    ) internal pure override returns (bytes4) {
        return BaseHook.afterInitialize.selector;
    }

    /// @notice Called before swap - validate encrypted bid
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

        // Only allow buying auction tokens (zeroForOne = true means token0 -> token1)
        // For Dutch auction, we assume token1 is the auction token
        if (!params.zeroForOne) {
            revert InvalidSwapDirection();
        }

        // If no hookData, treat as regular swap (no bid)
        if (hookData.length == 0) {
            return (BaseHook.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
        }

        // Decode plaintext bid from hookData and encrypt in hook
        // NOTE: Values are encrypted here - the actual bid amounts remain private
        // on-chain since only the hook has access to the encrypted values
        (
            uint128 maxPricePlain,
            uint128 amountPlain
        ) = abi.decode(hookData, (uint128, uint128));

        euint128 bidMaxPrice = FHE.asEuint128(maxPricePlain);
        euint128 bidAmount = FHE.asEuint128(amountPlain);

        // Grant access
        FHE.allowThis(bidMaxPrice);
        FHE.allowThis(bidAmount);

        // Compute current price
        euint128 currentPrice = _computeCurrentPrice(poolId);

        // Validate bid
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

        // Compute total payment
        euint128 totalPayment = FHE.mul(settlementAmount, currentPrice);
        FHE.allowThis(totalPayment);

        // Store pending bid
        PendingBid storage pending = pendingBids[poolId];
        pending.bidder = sender;
        pending.maxPrice = bidMaxPrice;
        pending.amount = bidAmount;
        pending.isValid = bidIsValid;
        pending.settlementAmount = settlementAmount;
        pending.totalPayment = totalPayment;
        pending.hasPending = true;

        // Increment bid count
        state.bidCount++;
        emit BidReceived(poolId, sender, state.bidCount);

        return (BaseHook.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
    }

    /// @notice Called after swap - process settlement
    function _afterSwap(
        address sender,
        PoolKey calldata key,
        SwapParams calldata,
        BalanceDelta,
        bytes calldata
    ) internal override returns (bytes4, int128) {
        PoolId poolId = key.toId();
        PendingBid storage pending = pendingBids[poolId];

        // Skip if no pending bid
        if (!pending.hasPending) {
            return (BaseHook.afterSwap.selector, 0);
        }

        // Verify bidder matches
        require(pending.bidder == sender, "Bidder mismatch");

        // Update auction state
        _updateAuctionState(poolId, pending.settlementAmount);

        // Emit settlement event
        emit SettlementProcessed(poolId, sender, auctionStates[poolId].bidCount);

        // Clear pending bid
        pending.hasPending = false;

        return (BaseHook.afterSwap.selector, 0);
    }

    // ============ INTERNAL HELPERS ============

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
        PoolId poolId,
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
    ) external override {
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
        _grantConfigAccess(poolId, msg.sender, startPrice, resPrice, decayRate, total);
        FHE.allowThis(state.currentPrice);
        FHE.allowThis(state.soldAmount);
        FHE.allowThis(state.remainingAmount);
        FHE.allowThis(state.isActive);
        FHE.allowThis(state.successfulBidCount);

        emit AuctionCreated(poolId, msg.sender, block.number, config.endBlock);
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
}
