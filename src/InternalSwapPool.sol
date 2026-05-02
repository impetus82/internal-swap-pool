// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Hooks, IHooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {BeforeSwapDelta, toBeforeSwapDelta, BeforeSwapDeltaLibrary} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {CurrencySettler} from "@uniswap/v4-core/test/utils/CurrencySettler.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {SwapMath} from "@uniswap/v4-core/src/libraries/SwapMath.sol";
import {BaseHook} from "v4-hooks-public/base/BaseHook.sol";

contract InternalSwapPool is BaseHook {
    using CurrencyLibrary for Currency;
    using CurrencySettler for Currency;
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    struct ClaimableFees {
        uint256 amount0;
        uint256 amount1;
    }

    mapping(PoolId => ClaimableFees) internal _poolFees;

    event InternalSwapExecuted(uint256 ethIn, uint256 tokenOut);
    event FeeCaptured(Currency indexed currency, uint256 amount);

    constructor(IPoolManager _poolManager) BaseHook(_poolManager) {}

    function poolFees(PoolKey calldata key) public view returns (ClaimableFees memory) {
        return _poolFees[key.toId()];
    }

    function depositFees(PoolKey calldata key, uint256 amount0, uint256 amount1) public {
        _poolFees[key.toId()].amount0 += amount0;
        _poolFees[key.toId()].amount1 += amount1;
    }

    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: false,
            beforeAddLiquidity: false,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: true,
            afterSwapReturnDelta: true,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    function _beforeSwap(
        address,
        PoolKey calldata key,
        SwapParams calldata params,
        bytes calldata
    ) internal override returns (bytes4 selector_, BeforeSwapDelta beforeSwapDelta_, uint24 swapFee_) {
        selector_ = IHooks.beforeSwap.selector;
        PoolId poolId = key.toId();

        if (!params.zeroForOne || _poolFees[poolId].amount1 == 0) {
            return (selector_, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
        }

        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(poolId);
        uint256 ethOut;   // ETH юзер платит → хук получает
        uint256 tokenIn;  // TOKEN хук отдаёт юзеру

        if (params.amountSpecified >= 0) {
            // Exact Output: specifiedCurrency = token1, unspecifiedCurrency = ETH
            uint256 amountSpecified = (uint256(params.amountSpecified) > _poolFees[poolId].amount1)
                ? _poolFees[poolId].amount1
                : uint256(params.amountSpecified);

            (, ethOut, tokenIn,) = SwapMath.computeSwapStep({
                sqrtPriceCurrentX96: sqrtPriceX96,
                sqrtPriceTargetX96: params.sqrtPriceLimitX96,
                liquidity: poolManager.getLiquidity(poolId),
                amountRemaining: int256(amountSpecified),
                feePips: 0
            });

            // specifiedDelta=-tokenIn (NoOp on TOKEN), unspecifiedDelta=+ethOut (user pays ETH)
            beforeSwapDelta_ = toBeforeSwapDelta(-int128(int256(tokenIn)), int128(int256(ethOut)));
        } else {
            // Exact Input: specifiedCurrency = ETH, unspecifiedCurrency = token1
            (, ethOut, tokenIn,) = SwapMath.computeSwapStep({
                sqrtPriceCurrentX96: sqrtPriceX96,
                sqrtPriceTargetX96: params.sqrtPriceLimitX96,
                liquidity: poolManager.getLiquidity(poolId),
                amountRemaining: int256(_poolFees[poolId].amount1),
                feePips: 0
            });

            if (ethOut > uint256(-params.amountSpecified)) {
                uint256 percentage = (uint256(-params.amountSpecified) * 1e18) / ethOut;
                tokenIn = (tokenIn * percentage) / 1e18;
                ethOut = uint256(-params.amountSpecified);
            }

            // specifiedDelta=+ethOut → amountToSwap = -ethIn + ethOut = 0 → NoOp!
            // unspecifiedDelta=-tokenIn → user receives tokenIn TOKEN from hook
            beforeSwapDelta_ = toBeforeSwapDelta(int128(int256(ethOut)), -int128(int256(tokenIn)));
        }

        _poolFees[poolId].amount0 += ethOut;
        _poolFees[poolId].amount1 -= tokenIn;

        // ETH: хук получает из PM
        poolManager.take(key.currency0, address(this), ethOut);
        // TOKEN: хук отдаёт в PM для юзера
        key.currency1.settle(poolManager, address(this), tokenIn, false);

        emit InternalSwapExecuted(ethOut, tokenIn);
    }

    function _afterSwap(
        address,
        PoolKey calldata key,
        SwapParams calldata params,
        BalanceDelta delta,
        bytes calldata
    ) internal override returns (bytes4 selector_, int128 hookDeltaUnspecified_) {
        selector_ = IHooks.afterSwap.selector;

        int128 rawOutput = params.zeroForOne ? delta.amount1() : delta.amount0();

        if (rawOutput <= 0) {
            return (selector_, 0);
        }

        uint256 feeAmount = uint256(uint128(rawOutput)) / 100;
        if (feeAmount == 0) {
            return (selector_, 0);
        }

        Currency feeCurrency = params.zeroForOne ? key.currency1 : key.currency0;
        feeCurrency.take(poolManager, address(this), feeAmount, false);
        Currency feeCurrencyLocal = feeCurrency;
        if (feeCurrencyLocal == key.currency1) {
            _poolFees[key.toId()].amount1 += feeAmount;
        } else {
            _poolFees[key.toId()].amount0 += feeAmount;
        }
        hookDeltaUnspecified_ = int128(int256(feeAmount));
    }

    receive() external payable {}
}
