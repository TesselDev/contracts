# Tessel contracts

Liquidity pools and LP tools on Robinhood Chain (chain 4663). Built on Robinhood Chain; an independent project.

Two pool types share one hub and one router. Bin pools keep liquidity in discrete price bins; range pools keep one fixed
range and issue an ERC-20 share.

## Layout

| File | Purpose |
| --- | --- |
| `src/TesselHub.sol` | Creates and registers pools, holds the fee presets and the protocol fee recipient |
| `src/TesselBinPool.sol` | Bin pool: add and remove by bin, swaps, volatility fee, protocol fees |
| `src/TesselRangePool.sol` | Range pool: one range, ERC-20 shares, launch fee that falls to the base fee, fee accounting per share |
| `src/TesselRouter.sol` | Exact-input swaps over registered pools, with the minimum checked after the last hop |
| `src/TesselEthRouter.sol` | Swaps that start or end in native ETH in one transaction: wraps or unwraps inside the swap, holds nothing, no owner |
| `src/TesselBuyback.sol` | Protocol fees buy the TESSEL token through Tessel pools and burn it; a capped share goes to a fixed treasury |
| `src/PoolDeployers.sol` | Deploy the two pool types for the hub |
| `src/TesselPositions.sol` | A position as an NFT with its own vault, with an unlock date or linear vesting |
| `src/TesselCharters.sol` | Limits under which an agent key may manage a position |
| `src/TesselCredit.sol` | Fixed-term USDG loans against positions |
| `src/libraries/` | Bin and range math, the bin tree, the volatility fee |

## Build and test

```bash
git clone --recurse-submodules https://github.com/TesselDev/contracts
cd contracts
forge build
forge test
```

## Deployed on Robinhood Chain (4663)

| Contract | Address |
| --- | --- |
| TesselHub | `0x75F5CcF1891167a96f338A850E3D92DeB766f38c` |
| TesselRouter | `0x546848869D85b6da9F2a062303d98552cd41b58a` |
| TesselEthRouter | `0x07E606d0135D458a97fe5b16C9295c790de495f9` |
| TesselPositions | `0xde4C15E7513bb06e50c508e1DcFa111590893ECe` |
| TesselCharters | `0x80b023da132cefB5C035674C6AF478F7c841200D` |
| TesselCredit | `0x62Eb12a0cA2a8fdF9A4d07EEB292e591468df60e` |
| TesselBinPool, WETH/USDG | `0xAC3D55a56A9cE35CF245bdba05524e26A5330f43` |
| TesselRangePool, WETH/USDG | `0x72e9086865Db9d6DE10b91BE466b05575D57FD82` |

To compare the code at these addresses with this source, use [TesselDev/verify](https://github.com/TesselDev/verify).

Positions, charters and credit are deployed; the app shows them as coming soon until each is switched on.

## Buyback and burn

`TesselBuyback` is set as the hub's fee recipient. It collects the protocol share of pool fees, sends a share (at most 50%)
to a fixed treasury, and swaps the rest to TESSEL through registered Tessel pools and burns it. Tokens can leave it only to
the treasury, into a router swap back to itself, or to the burn; the owner has no withdraw. Buys are limited to keepers, with
a per-token cap and a cooldown between buys.

It runs on the Robinhood Chain test network (46630) at `0x91042702e75604Be85eaC5018818085994925D1b`. It is not on 4663 yet:
it waits for the TESSEL token.

## License

[MIT](LICENSE)
