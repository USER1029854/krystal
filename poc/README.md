# F-1 proof of concept

A runnable Foundry PoC for **F-1** (and **F-1b**) from [`../AUDIT.md`](../AUDIT.md): a party holding
`execute()` on a `SharedVault` can park the vault's assets in an owned-but-**untracked** LP position,
collapse `getTotalBalances()` to dust, mint ~all the shares for ~$1, un-park, and redeem ~100% of every
other depositor's funds.

The PoC compiles the **real** contracts — `SharedVault`, `SharedV3Strategy`, `SharedConfigManager`,
`SharedVaultPreviewLib` — directly out of [`../sources`](../sources). The only mock is the Uniswap V3
`NonfungiblePositionManager`, modelled as a faithful token escrow (see `test/mocks/MockNFPM.sol`). No
mainnet fork is needed because the flaw is a pure accounting bug in `SharedVault` + `SharedV3Strategy`,
independent of Uniswap's internal pool math.

## Run

```bash
cd poc
./setup.sh            # reconstructs ./src from ../sources and fetches forge-std (needs forge + git)
forge test -vv
```

`setup.sh` merges the three per-contract compiler-input folders (`02`, `03`, `06`) into one `src/` tree;
the shared interfaces are byte-identical across them, so the merge is conflict-free (the script asserts it).
`src/`, `lib/`, `out/` and `cache/` are reconstructed artifacts and are git-ignored.

Requires Foundry (`forge`). If you don't have it: `curl -L https://foundry.paradigm.xyz | bash && foundryup`.

## What the two tests show

### `test_F1_parkAssets_dilutesDepositors` — the full theft

1. **Victim** deposits 2,000 USDC + 0.006 cbBTC (Base vault #40's live composition) → 10e18 shares.
2. **Attacker** (the vault owner) plants an *empty* position NFT into the vault via `safeTransferFrom`
   (permissionless — `SharedVault` is an `ERC721Holder`). It is owned by the vault and **not tracked**.
3. Attacker calls `execute(SWAP_AND_INCREASE)` to push all-but-1-wei of each token into that position.
   `getTotalBalances()` collapses from `[2000000000, 600000]` to `[1, 1]`, while the assets sit in the
   vault-owned NFT (`NFPM` holds `[1999999999, 599999]`). Nothing is tracked.
4. Attacker deposits **1000 + 1000 token-units (~$1.05)** and is priced against the dust denominator →
   mints `1e22` shares = **99.90%** of supply.
5. Attacker `execute(WITHDRAW_AND_COLLECT_AND_SWAP)` returns the funds to idle, then `withdraw()`s.

Observed result (deterministic):

```
Attacker withdrawal:
  USDC out             1998002997   (1,998.00 USDC)
  cbBTC out            600399       (0.00600399 cbBTC)
  USDC cost (deposit)  1000         (0.001 USDC)
  net USDC profit      1998001997   (~1,998 USDC)
Victim residual value (previewWithdraw):
  USDC   1998003       (1.998 USDC — <0.1% of their 2,000)
  cbBTC  601
```

The cost is fixed by the residual dust the attacker leaves, **not** by their stake or the vault's size —
the same ~$1 takes 99.9% of a $2.7k vault or a $27M one.

### `test_F1b_v3_missingVaultTokenCheck_allowsForeignPool` — the V3-only missing guard

`SharedV3Strategy._swapAndIncreaseLiquidity` reads the pool tokens from `positions()` and funds the
position with **no `_validateVaultToken` check** — its V4/Pancake twins call `_validatePoolVaultTokens`
(`SharedV4StrategyLib.sol:260`, `SharedPancakeV4StrategyLib.sol:264`). The test plants a position in a
`(USDC, ATK)` pool where `ATK` is a non-vault token, and shows `execute()` pulls the vault's USDC into it
without reverting. In a real attacker-created pool initialised at a chosen price this is a one-way drain:
the vault's USDC becomes single-sided liquidity the attacker buys out with a token they minted for free.

## Faithfulness notes / assumptions

- **Real** `SharedVault` / `SharedV3Strategy` / `SharedConfigManager` / `SharedVaultPreviewLib`, compiled
  with the deployed settings (`solc 0.8.28`, `via_ir`, optimizer). The bug lines are exercised as-is.
- The vault is initialised directly rather than via `SharedVaultFactory` — the factory is not where the bug
  lives (it only clones + initialises), and using it would change none of the exercised logic. The
  whitelisted delegatecall target is the strategy impl rather than its beacon proxy, which is equivalent for
  this bug (`execute` delegatecalls `action.target` either way).
- `MockNFPM` models the NFPM operations the strategy actually calls (`increaseLiquidity` /
  `decreaseLiquidity` / `collect` / `positions` / `ownerOf`) as an escrow. This is faithful at the value
  level: the exploit position is never *valued* by the vault while it holds liquidity (it is untracked —
  that is the whole point), so no pool/tick/fee-growth math is on the exploit path. A single in-range
  position absorbs both tokens here; on real Uniswap the same 100%-of-each-side park uses two out-of-range
  single-sided positions — identical accounting, it only changes the on-chain footprint.
- Fees don't affect the result: `platformFeeBasisPoint` is set to the live 500 bps, but performance fees
  apply only to *collected LP fees*, never to principal, and the escrow position earns none.
