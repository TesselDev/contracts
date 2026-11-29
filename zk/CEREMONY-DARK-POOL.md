# Dark Pool Groth16 ceremony (phase 2)

The Dark Pool circuit (`zk/transact.circom`) uses Groth16, which needs a circuit-specific setup. Whoever knew all of
its random inputs could forge proofs and take every deposit. The key is sound as long as **one** contributor threw their
random input away. This file is the public record; anyone can check it with `finish` (below).

Owner decision 2026-11-28: a small ceremony now (the owner, the developer, then a beacon from a future Robinhood Chain
block), before the 4663 deploy. Outside contributors can be added in a later ceremony; a new key needs a new verifier and a
new contract.

## Inputs
- Phase 1: PSE Perpetual Powers of Tau, contribution 80, 2^16: `pot28_0080/ppot_0080_16.ptau`, 75,590,802 bytes,
  sha256 `ed3622a7c79b0b49aadd134ebbc5b77df8c8c59bccebdfd0d9bf2c1a51561cf9`.
- Circuit: `zk/transact.circom`, compiled with circom 2 `--O2` (circomlib for the includes).
- Tool: snarkjs 0.7.6.

## How to check
```
circom zk/transact.circom --r1cs --O2 -l node_modules -o build      # needs circomlib in node_modules
npx snarkjs@0.7.6 zkey verify build/transact.r1cs /path/to/ppot_0080_16.ptau transact.zkey
npx snarkjs@0.7.6 zkey export verificationkey transact.zkey vkey.json  # compare with zk/transact.vkey.json
```
The final key is served by the site at https://tessel.family/zk/transact.zkey (sha256 below).
`snarkjs zkey verify` must print `ZKey Ok!` and list the contributions below with the same hashes.

## Transcript
| # | Who | Contribution hash |
|---|---|---|
| 1 | Tessel owner | `0b04c805 7b6f1ad1 4f786c00 f7009f65 519c5171 84054620 3faf84fa a5b0378f a62252d3 2130313d c91b9d5e 0e03d19c c7b67613 3fd16b03 2907e12e c3d8089a` |
| 2 | Tessel developer | `f844d8d3 6ec6c498 f8e2acac e8c1ad9e 464fe7c9 34f1c09a 93822e65 38cdb609 68a05069 17bcfef4 f20b6331 4c6af741 c06ca62a f13a58dd f5618aae 851e206d` |
| Beacon | Hash of Robinhood Chain (4663) block **125031000**, announced in this file at block 125028687 before it was mined; 2^10 iterations. Block hash `0xc33aa1f701173df368aa8b3750123eb763dd829b4b2e8d24d1a528400f445f5b` | `58041610 1f84edd3 0b67cff5 8f43376c 1faefeb7 18f3adcc 640866b0 463322ee d5f527b7 de7a9321 8f746734 000be25b 29329b2d d827db87 e3d6c326 070b229b` |

Circuit hash `9c453ad2 ea4e53d5 0d132581 2a390aee bfc75ebe b44ba6d9 269eeed5 28062ab5 ef66c654 9b09a49f cefe2284 2ea8407d 09794ab9 63f45efb 1f903131 fe52c9f6`. `zkey verify`: ZKey Ok! (2026-11-28).
Final key (`/zk/transact.zkey` on the site) sha256 `a4499c385c719ffdf1c6a2abc82c93efe5ddec3abc265a4bb72eb0ceed03480e`. Verifier: `src/privacy/TransactVerifier.sol`.
