// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

interface IWrapped {
    function totalSupply() external view returns (uint256);
}

/// @notice The tokens DeployChain accepts on each extra chain: these addresses only, and only when the code behind them
/// answers as the real contract does. Look-alike wrapped-native and "USDC" tokens exist on these networks, so nothing is
/// taken from env. Every pair was read on chain 2026-11-29 (docs/DECISIONS.md "Elysium tokens", "Candidate chains",
/// "More EVM chains"); check them again on the day.
///   Elysium 99901 / 99801: Kinetiq's docs and explorer ("Deployed by Kinetiq"); USDC is bridged (StandardArbERC20).
///   Every other chain: the chain's canonical wrapper (WETH9-style, fully backed) and Circle's native USDC (FiatToken v2);
///   mainnet USDC addresses match Circle's list, testnet ones were read on chain. BNB Chain: WBNB and Binance-Peg USDT
///   (18 decimals; the common BSC addresses, read on chain, not issued by Tether itself).
library ChainGuard {
    struct Tokens {
        address wrapped;
        string wrappedSymbol;
        /// The chain's dollar token, counted as $1 by the site: Circle USDC (6 decimals) on most chains, Binance-Peg USDT
        /// (18 decimals) on BNB Chain.
        address dollar;
        string dollarSymbol;
        uint8 dollarDecimals;
    }

    error NotSupported(uint256 chainId);
    error NoCode(string what, address at);
    error WrongMetadata(string what);
    /// The wrapper must hold (nearly) as much native coin as it has issued: a wrapper that does not is not the real one.
    error NotBacked(uint256 balance, uint256 supply);

    address internal constant OP_WETH = 0x4200000000000000000000000000000000000006; // OP Stack predeploy (Base, OP)
    address internal constant WHYPE_HL = 0x5555555555555555555555555555555555555555; // HyperEVM system wrapper

    /// Chains where tokens are real money (web/lib/chains.ts `mainnet: true`).
    function isMainnet(uint256 id) internal pure returns (bool) {
        return id == 99901 || id == 42161 || id == 8453 || id == 999 || id == 10 || id == 137 || id == 43114 || id == 1 || id == 56;
    }

    function isSupported(uint256 id) internal pure returns (bool) {
        return isMainnet(id) || id == 99801 || id == 421614 || id == 84532 || id == 998 || id == 11155420 || id == 80002
            || id == 43113 || id == 11155111 || id == 97;
    }

    function tokens(uint256 id) internal pure returns (Tokens memory) {
        // Kinetiq's Elysium (gas HYPE)
        if (id == 99901) return Tokens(0xbA876237B0F021A6c6D852d6c26E107997cC5E81, "WHYPE", 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65, "USDC", 6);
        if (id == 99801) return Tokens(0xCD57F65c2B0e5881CFC2E609F7CD53b746E1F234, "WHYPE", 0x7D29d8047B905000459c0E80c34a26CeedcB47b2, "USDC", 6);
        // Arbitrum One / Sepolia
        if (id == 42161) return Tokens(0x82aF49447D8a07e3bd95BD0d56f35241523fBab1, "WETH", 0xaf88d065e77c8cC2239327C5EDb3A432268e5831, "USDC", 6);
        if (id == 421614) return Tokens(0x980B62Da83eFf3D4576C647993b0c1D7faf17c73, "WETH", 0x75faf114eafb1BDbe2F0316DF893fd58CE46AA4d, "USDC", 6);
        // Base / Base Sepolia
        if (id == 8453) return Tokens(OP_WETH, "WETH", 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913, "USDC", 6);
        if (id == 84532) return Tokens(OP_WETH, "WETH", 0x036CbD53842c5426634e7929541eC2318f3dCF7e, "USDC", 6);
        // HyperEVM / testnet (gas HYPE)
        if (id == 999) return Tokens(WHYPE_HL, "WHYPE", 0xb88339CB7199b77E23DB6E890353E22632Ba630f, "USDC", 6);
        if (id == 998) return Tokens(WHYPE_HL, "WHYPE", 0x2B3370eE501B4a559b57D449569354196457D8Ab, "USDC", 6);
        // OP Mainnet / OP Sepolia
        if (id == 10) return Tokens(OP_WETH, "WETH", 0x0b2C639c533813f4Aa9D7837CAf62653d097Ff85, "USDC", 6);
        if (id == 11155420) return Tokens(OP_WETH, "WETH", 0x5fd84259d66Cd46123540766Be93DFE6D43130D7, "USDC", 6);
        // Polygon PoS / Amoy (gas POL)
        if (id == 137) return Tokens(0x0d500B1d8E8eF31E21C99d1Db9A6444d3ADf1270, "WPOL", 0x3c499c542cEF5E3811e1192ce70d8cC03d5c3359, "USDC", 6);
        if (id == 80002) return Tokens(0x360ad4f9a9A8EFe9A8DCB5f461c4Cc1047E1Dcf9, "WPOL", 0x41E94Eb019C0762f9Bfcf9Fb1E58725BfB0e7582, "USDC", 6);
        // Avalanche C-Chain / Fuji (gas AVAX)
        if (id == 43114) return Tokens(0xB31f66AA3C1e785363F0875A1B74E27b85FD66c7, "WAVAX", 0xB97EF9Ef8734C71904D8002F8b6Bc66Dd9c48a6E, "USDC", 6);
        if (id == 43113) return Tokens(0xd00ae08403B9bbb9124bB305C09058E32C39A48c, "WAVAX", 0x5425890298aed601595a70AB815c96711a31Bc65, "USDC", 6);
        // Ethereum / Sepolia
        if (id == 1) return Tokens(0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2, "WETH", 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48, "USDC", 6);
        if (id == 11155111) return Tokens(0xfFf9976782d46CC05630D1f6eBAb18b2324d6B14, "WETH", 0x1c7D4B196Cb0C7B01d743Fbc6116a902379C7238, "USDC", 6);
        // BNB Chain / testnet (gas BNB): Binance-Peg USDT, 18 decimals
        if (id == 56) return Tokens(0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c, "WBNB", 0x55d398326f99059fF775485246999027B3197955, "USDT", 18);
        if (id == 97) return Tokens(0xae13d989daC2f0dEbFf460aC112a837C89BAa7cd, "WBNB", 0x337610d27c682E347C9cD60BD4b3b107C9d34dDd, "USDT", 18);
        revert NotSupported(id);
    }

    /// Reverts unless both pinned tokens on this chain have code, the expected symbol and decimals, and the wrapper is
    /// backed by the native coin.
    function check(uint256 id) internal view returns (Tokens memory t) {
        t = tokens(id);
        _token(t.wrappedSymbol, t.wrapped, 18);
        _token(t.dollarSymbol, t.dollar, t.dollarDecimals);
        // Up to 0.1% short is accepted: Base Sepolia's predeploy WETH held 0.013% less than its supply on 2026-11-29. The
        // pinned address is what rules out look-alikes; this only catches a wrapper that is not backed at all.
        uint256 supply = IWrapped(t.wrapped).totalSupply();
        if (t.wrapped.balance < supply - supply / 1_000) revert NotBacked(t.wrapped.balance, supply);
    }

    function _token(string memory symbol, address at, uint8 decimals) private view {
        if (at.code.length == 0) revert NoCode(symbol, at);
        if (keccak256(bytes(IERC20Metadata(at).symbol())) != keccak256(bytes(symbol)) || IERC20Metadata(at).decimals() != decimals) {
            revert WrongMetadata(symbol);
        }
    }
}
