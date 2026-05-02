// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

import {InternalSwapPool} from "../src/InternalSwapPool.sol";

contract InternalSwapPoolTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;
    using StateLibrary for IPoolManager;

    InternalSwapPool hook;
    MockERC20 token;

    function setUp() public {
        // Deploy fresh PoolManager and routers (from Deployers helper)
        deployFreshManagerAndRouters();

        // Deploy TOKEN (must sort after ETH/address(0) to be currency1)
        token = new MockERC20("Test Token", "TKN", 18);

        // Compute hook address with correct permission flags
        uint160 flags = uint160(
            Hooks.BEFORE_SWAP_FLAG |
            Hooks.AFTER_SWAP_FLAG |
            Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG |
            Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
        );
        address payable hookAddress = payable(address(flags));

        // Deploy hook at the flags-encoded address
        deployCodeTo(
            "InternalSwapPool.sol:InternalSwapPool",
            abi.encode(manager),
            hookAddress
        );
        hook = InternalSwapPool(hookAddress);

        // ─── Fund hook with ETH for beforeSwap settlement & afterSwap fee distribution ───
        vm.deal(address(hook), 100 ether);

        // Mint TOKEN to hook so it can settle TOKEN in beforeSwap
        token.mint(address(hook), 100 ether);

        // Approve hook's TOKEN to PoolManager (needed for settle)
        vm.prank(address(hook));
        token.approve(address(manager), type(uint256).max);

        // Approve tokens for test contract's routers
        token.approve(address(swapRouter), type(uint256).max);
        token.approve(address(modifyLiquidityRouter), type(uint256).max);

        // Initialize pool: ETH (c0) / TOKEN (c1), dynamic fee (0x800000), tickSpacing=60
        (key,) = initPool(
            CurrencyLibrary.ADDRESS_ZERO,    // ETH = currency0
            Currency.wrap(address(token)),    // TOKEN = currency1
            hook,                             // our hook
            3000,                             // fee
            SQRT_PRICE_1_1                    // 1:1 starting price
        );

        // Add liquidity to the pool
        token.mint(address(this), 1000 ether);

        modifyLiquidityRouter.modifyLiquidity{value: 1000 ether}(
            key,
            ModifyLiquidityParams({
                tickLower: -60,
                tickUpper: 60,
                liquidityDelta: 100 ether,
                salt: bytes32(0)
            }),
            ""
        );
    }

    // ═══════════════════════════════════════════════════════════
    //  Test 1: Hook Permissions
    // ═══════════════════════════════════════════════════════════

    function test_hookPermissions() public view {
        Hooks.Permissions memory perms = hook.getHookPermissions();
        assertTrue(perms.beforeSwap, "beforeSwap should be enabled");
        assertTrue(perms.afterSwap, "afterSwap should be enabled");
        assertTrue(perms.beforeSwapReturnDelta, "beforeSwapReturnDelta should be enabled");
        assertTrue(perms.afterSwapReturnDelta, "afterSwapReturnDelta should be enabled");
        assertFalse(perms.beforeInitialize, "beforeInitialize should be disabled");
    }

    // ═══════════════════════════════════════════════════════════
    //  Test 2: Internal Swap uses pool fees (TOKEN inventory)
    // ═══════════════════════════════════════════════════════════

    /// @notice When hook has TOKEN fees, a zeroForOne=true swap (ETH→TOKEN)
    ///         should be filled from the hook's internal inventory.
    function test_internalSwapUsesPoolFees() public {
        // Seed hook with TOKEN fees via depositFees
        // This simulates fees accumulated from prior afterSwap calls
        hook.depositFees(key, 0, 1 ether); // 1 TOKEN in amount1

        // Record ETH balance before swap
        uint256 ethBefore = address(this).balance;

        // Do ETH→TOKEN swap (zeroForOne=true, exact input)
        // This should be intercepted by beforeSwap since hook has TOKEN fees
        swapRouter.swap{value: 0.1 ether}(
            key,
            SwapParams({
                zeroForOne: true,                  // ETH → TOKEN
                amountSpecified: -0.01 ether,      // exact input 0.01 ETH
                sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            PoolSwapTest.TestSettings({
                takeClaims: false,
                settleUsingBurn: false
            }),
            ""
        );

        // After swap, hook's TOKEN fees should have decreased
        InternalSwapPool.ClaimableFees memory fees = hook.poolFees(key);
        assertLt(fees.amount1, 1 ether, "Hook TOKEN fees should decrease after internal fill");

        // Hook should have gained ETH fees (amount0)
        assertGt(fees.amount0, 0, "Hook should gain ETH from internal swap");
    }

    // ═══════════════════════════════════════════════════════════
    //  Test 3: Fees captured via afterSwap
    // ═══════════════════════════════════════════════════════════

    /// @notice afterSwap should capture 1% fee from the swap output.
    function test_feesCapturedAndDistributed() public {
        // Do ETH→TOKEN swap (zeroForOne=true)
        // afterSwap captures 1% of TOKEN output as fee
        token.mint(address(this), 10 ether);

        swapRouter.swap{value: 1 ether}(
            key,
            SwapParams({
                zeroForOne: true,
                amountSpecified: -0.1 ether,       // exact input 0.1 ETH
                sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            PoolSwapTest.TestSettings({
                takeClaims: false,
                settleUsingBurn: false
            }),
            ""
        );

        // Hook should have captured TOKEN fee (amount1 > 0)
        InternalSwapPool.ClaimableFees memory fees = hook.poolFees(key);
        assertGt(fees.amount1, 0, "Hook should capture TOKEN fee from ETH->TOKEN swap");
    }

    // ═══════════════════════════════════════════════════════════
    //  Test 4: ETH→TOKEN swap is NOT intercepted when no TOKEN fees
    // ═══════════════════════════════════════════════════════════

    /// @notice Without TOKEN fees in the hook, beforeSwap should not intercept.
    ///         The swap goes through the normal AMM path.
    function test_ethToTokenSwapNotIntercepted() public {
        // Ensure hook has NO TOKEN fees
        InternalSwapPool.ClaimableFees memory feesBefore = hook.poolFees(key);
        assertEq(feesBefore.amount1, 0, "Hook should start with no TOKEN fees");

        token.mint(address(this), 10 ether);

        uint256 tokenBefore = token.balanceOf(address(this));

        // ETH→TOKEN swap — should go through AMM since hook has no TOKEN inventory
        swapRouter.swap{value: 1 ether}(
            key,
            SwapParams({
                zeroForOne: true,                  // ETH → TOKEN
                amountSpecified: -0.01 ether,      // exact input 0.01 ETH
                sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            PoolSwapTest.TestSettings({
                takeClaims: false,
                settleUsingBurn: false
            }),
            ""
        );

        uint256 tokenAfter = token.balanceOf(address(this));
        assertGt(tokenAfter, tokenBefore, "User should receive TOKEN from AMM path");
    }

    // ═══════════════════════════════════════════════════════════
    //  Receive ETH
    // ═══════════════════════════════════════════════════════════

}