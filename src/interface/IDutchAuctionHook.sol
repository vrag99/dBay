// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {InEuint128, euint128, ebool} from "@fhenixprotocol/cofhe-contracts/FHE.sol";

/// @title IDutchAuctionHook
/// @notice Interface for the encrypted Dutch auction hook with atomic settlement
/// @dev All sensitive auction parameters are encrypted using FHE
interface IDutchAuctionHook {
    // ============ ERRORS ============

    /// @notice Thrown when auction has ended or not started
    error AuctionNotActive();

    /// @notice Thrown when trying to finalize before end
    error AuctionNotEnded();

    /// @notice Thrown when auction is not finalized
    error AuctionNotFinalized();

    /// @notice Thrown when caller is not auction creator
    error NotAuctionCreator();

    /// @notice Thrown when auction already exists for pool
    error AuctionAlreadyExists();

    /// @notice Thrown when swap direction is wrong (must buy auction tokens)
    error InvalidSwapDirection();

    /// @notice Thrown when no auction exists for pool
    error AuctionNotFound();

    /// @notice Thrown when decryption is not ready yet
    error DecryptionNotReady();

    /// @notice Thrown when caller is not authorized
    error NotAuthorized();

    /// @notice Thrown when no pending bid exists
    error NoPendingBid();

    /// @notice Thrown when bid swap key is already used
    error SwapKeyAlreadyUsed();
    
    /// @notice Thrown when value exceeds int128 max
    error ValueExceedsInt128Max();
    
    /// @notice Thrown when caller is not authorized oracle
    error NotAuthorizedOracle();
    
    /// @notice Thrown when settlement already processed
    error SettlementAlreadyProcessed();

    // ============ EVENTS ============

    /// @notice Emitted when a new auction is created
    /// @param poolId The pool identifier
    /// @param creator The auction creator address
    /// @param startBlock Block when auction starts
    /// @param endBlock Block when auction ends
    event AuctionCreated(
        PoolId indexed poolId,
        address indexed creator,
        uint256 startBlock,
        uint256 endBlock
    );

    /// @notice Emitted when a bid is received
    /// @param poolId The pool identifier
    /// @param bidder The bidder address
    /// @param bidId The bid identifier (count)
    /// @param swapKey The unique swap key for this bid
    event BidReceived(
        PoolId indexed poolId,
        address indexed bidder,
        uint256 bidId,
        bytes32 swapKey
    );

    /// @notice Emitted when a settlement is processed
    /// @param poolId The pool identifier
    /// @param bidder The bidder address
    /// @param bidId The bid identifier
    /// @param actualPayment The actual payment amount
    /// @param settlementAmount The amount of tokens settled
    /// @param refundAmount The amount refunded to bidder
    event SettlementProcessed(
        PoolId indexed poolId,
        address indexed bidder,
        uint256 bidId,
        uint128 actualPayment,
        uint128 settlementAmount,
        uint128 refundAmount
    );

    /// @notice Emitted when settlement is pending decryption
    /// @param poolId The pool identifier
    /// @param bidder The bidder address
    /// @param swapKey The swap key for the pending settlement
    event SettlementPending(
        PoolId indexed poolId,
        address indexed bidder,
        bytes32 swapKey
    );

    /// @notice Emitted when a bid is cancelled
    /// @param poolId The pool identifier
    /// @param bidder The bidder address
    /// @param swapKey The swap key of the cancelled bid
    /// @param refundAmount Amount refunded
    event BidCancelled(
        PoolId indexed poolId,
        address indexed bidder,
        bytes32 swapKey,
        uint128 refundAmount
    );

    /// @notice Emitted when auction is finalized
    /// @param poolId The pool identifier
    event AuctionFinalized(PoolId indexed poolId);

    /// @notice Emitted when auction results are revealed
    /// @param poolId The pool identifier
    /// @param totalSold Total tokens sold (decrypted)
    /// @param finalPrice Final price (decrypted)
    event AuctionRevealed(
        PoolId indexed poolId,
        uint128 totalSold,
        uint128 finalPrice
    );
    
    /// @notice Emitted when settlement is requested (for async decryption)
    /// @param poolId The pool identifier
    /// @param swapKey The swap key for this settlement
    /// @param bidder The bidder address
    /// @param totalPaymentHandle Handle for encrypted total payment
    /// @param settlementAmountHandle Handle for encrypted settlement amount
    event SettlementRequest(
        PoolId indexed poolId,
        bytes32 indexed swapKey,
        address indexed bidder,
        euint128 totalPaymentHandle,
        euint128 settlementAmountHandle
    );
    
    /// @notice Emitted when escrow is refunded
    /// @param poolId The pool identifier
    /// @param bidder The bidder address
    /// @param amount The refund amount
    event EscrowRefunded(
        PoolId indexed poolId,
        address indexed bidder,
        uint128 amount
    );

    // ============ STRUCTS ============

    /// @notice Auction configuration (set at creation)
    struct AuctionConfig {
        euint128 startingPrice;      // Initial price (encrypted)
        euint128 reservePrice;       // Minimum price floor (encrypted)
        euint128 decayRatePerBlock;  // Price decay per block (encrypted)
        euint128 totalAmount;        // Total tokens for sale (encrypted)
        uint256 startBlock;          // Auction start block
        uint256 endBlock;            // Auction end block
        address creator;             // Auction creator
        bool finalized;              // Whether auction is finalized
    }

    /// @notice Auction runtime state
    struct AuctionState {
        euint128 currentPrice;       // Current computed price (cached)
        uint256 priceComputedAtBlock;// Block when price was last computed
        euint128 soldAmount;         // Total sold so far (encrypted)
        euint128 remainingAmount;    // Remaining supply (encrypted)
        ebool isActive;              // Whether auction is active (encrypted)
        uint256 bidCount;            // Number of bids received
        euint128 successfulBidCount; // Successful bids (encrypted)
    }

    // ============ EXTERNAL FUNCTIONS ============

    /// @notice Create a new auction for a pool
    /// @param key The pool key
    /// @param startingPrice Encrypted starting price
    /// @param reservePrice Encrypted reserve price
    /// @param decayRatePerBlock Encrypted decay rate
    /// @param totalAmount Encrypted total amount
    /// @param durationBlocks Auction duration in blocks
    function createAuction(
        PoolKey calldata key,
        InEuint128 calldata startingPrice,
        InEuint128 calldata reservePrice,
        InEuint128 calldata decayRatePerBlock,
        InEuint128 calldata totalAmount,
        uint256 durationBlocks
    ) external;

    /// @notice Finalize an auction after it ends
    /// @param key The pool key
    function finalizeAuction(PoolKey calldata key) external;

    /// @notice Request decryption of auction results
    /// @param key The pool key
    function requestReveal(PoolKey calldata key) external;

    /// @notice Get revealed auction results after decryption
    /// @param key The pool key
    /// @return totalSold Total tokens sold
    /// @return finalPrice Final auction price
    /// @return ready Whether decryption is complete
    function getRevealedResults(PoolKey calldata key) external view returns (
        uint128 totalSold,
        uint128 finalPrice,
        bool ready
    );

    // ============ CLEANUP FUNCTIONS ============

    /// @notice Cancel a pending bid after timeout
    /// @param key The pool key
    /// @param swapKey The swap key of the pending bid
    function cancelPendingBid(PoolKey calldata key, bytes32 swapKey) external;

    /// @notice Sweep all stale pending bids for a pool
    /// @param key The pool key
    function sweepStaleBids(PoolKey calldata key) external;

    // ============ VIEW FUNCTIONS ============

    /// @notice Get public auction information
    /// @param key The pool key
    /// @return creator Auction creator
    /// @return startBlock Start block
    /// @return endBlock End block
    /// @return finalized Whether finalized
    /// @return bidCount Number of bids
    function getAuctionInfo(PoolKey calldata key) external view returns (
        address creator,
        uint256 startBlock,
        uint256 endBlock,
        bool finalized,
        uint256 bidCount
    );

    /// @notice Get encrypted auction state (for authorized parties)
    /// @param key The pool key
    /// @return currentPrice Current price (encrypted)
    /// @return soldAmount Sold amount (encrypted)
    /// @return remainingAmount Remaining amount (encrypted)
    /// @return isActive Whether active (encrypted)
    function getEncryptedState(PoolKey calldata key) external view returns (
        euint128 currentPrice,
        euint128 soldAmount,
        euint128 remainingAmount,
        ebool isActive
    );

    /// @notice Check if auction is active (public time check only)
    /// @param key The pool key
    /// @return Whether within auction time window
    function isAuctionInTimeWindow(PoolKey calldata key) external view returns (bool);

    /// @notice Get pending bid info
    /// @param key The pool key
    /// @param swapKey The swap key
    /// @return bidder The bidder address
    /// @return maxPaymentEscrowed Max payment escrowed
    /// @return createdAtBlock Block when created
    /// @return hasPending Whether pending
    function getPendingBid(PoolKey calldata key, bytes32 swapKey) external view returns (
        address bidder,
        uint128 maxPaymentEscrowed,
        uint256 createdAtBlock,
        bool hasPending
    );

    /// @notice Get bidder nonce
    /// @param key The pool key
    /// @param bidder The bidder address
    /// @return The current nonce
    function getBidderNonce(PoolKey calldata key, address bidder) external view returns (uint256);

    /// @notice Get count of active bid keys
    /// @param key The pool key
    /// @return The count
    function getActiveBidCount(PoolKey calldata key) external view returns (uint256);
    
    /// @notice Deposit auction tokens into the hook for distribution
    /// @param key The pool key
    /// @param amount Amount of auction tokens to deposit
    function depositAuctionTokens(PoolKey calldata key, uint256 amount) external;
    
    /// @notice Finalize settlement with decrypted values (called by oracle)
    /// @param poolId The pool identifier
    /// @param swapKey The swap key for this settlement
    /// @param actualPayment Decrypted actual payment amount
    /// @param actualSettlement Decrypted settlement amount
    function finalizeSettlement(
        PoolId poolId,
        bytes32 swapKey,
        uint128 actualPayment,
        uint128 actualSettlement
    ) external;
    
    /// @notice Add or remove settlement oracle authorization
    /// @param oracle The oracle address
    /// @param authorized Whether to authorize or revoke
    function setSettlementOracle(address oracle, bool authorized) external;
    
    /// @notice Get latest bid key for a bidder
    /// @param key The pool key
    /// @param bidder The bidder address
    /// @return The latest swap key
    function getLatestBidKey(PoolKey calldata key, address bidder) external view returns (bytes32);
    
    /// @notice Check if an address is an authorized settlement oracle
    /// @param addr The address to check
    /// @return Whether the address is authorized
    function isSettlementOracle(address addr) external view returns (bool);
}
