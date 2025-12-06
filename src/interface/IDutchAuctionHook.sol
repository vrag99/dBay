// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {InEuint128, euint128, ebool} from "@fhenixprotocol/cofhe-contracts/FHE.sol";

/// @title IDutchAuctionHook
/// @notice Interface for the encrypted Dutch auction hook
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
    /// @param bidId The bid identifier
    event BidReceived(
        PoolId indexed poolId,
        address indexed bidder,
        uint256 bidId
    );

    /// @notice Emitted when a settlement is processed
    /// @param poolId The pool identifier
    /// @param bidder The bidder address
    /// @param settlementId The settlement identifier
    event SettlementProcessed(
        PoolId indexed poolId,
        address indexed bidder,
        uint256 settlementId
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
}
