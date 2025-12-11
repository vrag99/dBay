// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

/// @title MockPoolManager
/// @notice Minimal mock of IPoolManager for testing hooks in isolation
/// @dev Only implements what's needed for hook constructor and basic operations
contract MockPoolManager {
    // Minimal implementation - hooks only need the address for constructor
    
    /// @notice Get the reserves of a currency
    function reservesOf(Currency) external pure returns (uint256) {
        return 0;
    }

    /// @notice Get protocol fees
    function protocolFeesAccrued(Currency) external pure returns (uint256) {
        return 0;
    }
}
