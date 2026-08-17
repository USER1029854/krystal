# Krystal Community Vault — exploitability audit

**Scope:** every Krystal/Kyber-authored contract under [`sources/`](./sources) as deployed, plus the live
configuration in [`onchain-data/`](./onchain-data). This is the exploitability pass that
[`MAPPING.md`](./MAPPING.md) deliberately did not perform.

**Method:** two complete passes. Pass 1 enumerated every externally-reachable entry point mechanically
from source (§4) and accounted for each. Pass 2 built the state-dependency map (§5) — what each function
writes, who reads it, and which read/write pairs an attacker can interleave — and worked the compositions,
including repetition (split vs. single call) and epoch/boundary cases. Verdict was not formed until both
passes were exhausted.

---

## 1. Verdict

| | |
|---|---|
| Exploitable by a fully unprivileged outsider | **None found.** The deposit/withdraw accounting survives flash-loan price manipulation, call splitting, mid-loop reentrancy callbacks, hostile-token behaviour and extreme inputs. Derivations in §5. |
| Exploitable by a party with `execute()` rights on a vault | **One finding (F-1), critical**, with a V3-specific amplification (F-1b) and a related secondary window (F-2). |
| Configuration | Internally coherent. One parameter (`maxGasFeeX64` = 30 %) is high enough to matter; see §6. |

**F-1 in one line:** `SWAP_AND_INCREASE` (and its V4/Pancake twins) will push vault assets into any LP
position the vault *owns*, but the vault only values positions it *tracks* — so an `execute()`-authorised
actor can atomically move the whole vault off the books, mint ~all the shares for ~$1 of dust, move the
assets back, and redeem ~100 % of every other depositor's money.

**On the privileged-actor caveat.** F-1 requires `execute()` — i.e. the vault owner, an admin they granted,
or the `SharedVaultAutomator` operator holding an owner-signed order. I am reporting it rather than
excluding it as "privileged misuse" because depositor principal is explicitly *not* within the vault
owner's remit anywhere in this design: `deposit()` is permissionless on every vault, `sweepTokens` refuses
vault tokens, `sweepERC721` refuses tracked positions, `vaultOwnerFeeBasisPoint` and `operator` are locked
at init precisely "so the owner cannot retroactively raise their performance-fee cut on existing deposits",
the swap path is signer-gated so "funds cannot be redirected to a non-vault recipient profitably", and
`SharedV4Strategy._execute` carries explicit `require`s so that "no vault-owned NFTs go untracked". Every
one of those guards exists to bound the vault owner. F-1 is a hole in that bound, not one of the powers it
was drawn around.

Practical impact today is limited by the fact that most live vaults look single-depositor (Base vault #40
holds 2 033.28 USDC + 0.0066134 cbBTC against exactly one deposit's worth of shares). The capability, not
the current balance, is the finding — this is a product that solicits third-party deposits into
owner-managed vaults.

**F-1 and F-1b are reproduced by a runnable Foundry PoC** against the real `SharedVault` /
`SharedV3Strategy` / `SharedConfigManager` / `SharedVaultPreviewLib` — see [`poc/`](./poc). It turns
1 000 USDC-units + 1 000 cbBTC-units (~$1.05) into 1 998.00 USDC + 0.00600399 cbBTC, leaving the victim
1.998 USDC of their original 2 000; numbers match the §3 trace.

### Access model — who can actually call what

The apparent tension between "no unprivileged exploit" and "F-1 exists" is a question of *which* surface.
There are three caller tiers:

| Tier | Who | Can reach | Cannot reach |
|---|---|---|---|
| **1 — unprivileged** | any EOA/contract, no relationship to the vault | `deposit`, `withdraw`, all views, `createVault`, **and sending an NFT to the vault** (`onERC721Received` accepts unconditionally) | `execute`, sweeps, drop/recover, role & whitelist setters |
| **2 — vault-authorized** | `onlyAuthorized` = vault owner **OR** an admin the owner granted **OR** `isWhitelistedCaller` (the `SharedVaultAutomator`, itself gated by `OPERATOR_ROLE` + an owner-signed order) | everything in tier 1, plus **`execute`** | sweeps, drop/recover, governance |
| **3 — operator / governance** | the vault's fixed `operator`, the ConfigManager owner, the beacon owners (all the operator Safe) | sweeps, `dropPosition`/`recoverPosition`, whitelists, fees, strategy upgrades | — |

F-1's asset-moving trigger — the `execute(SWAP_AND_INCREASE)` that parks funds — lives in **tier 2**. So it
is *not* reachable by a tier-1 outsider, and my "no fully-unprivileged exploit" verdict (which is about the
permissionless tier-1 surface: `deposit`/`withdraw`/views) stands. What *is* tier-1 in F-1 is only the
harmless *plant* step (anyone can send the NFT in); the step that actually moves value needs `execute()`.

I confirmed tier-1 → F-1 is closed: reaching `_swapAndIncreaseLiquidity` in the vault's context requires
the `execute` DELEGATECALL branch (`onlyAuthorized`); `grantAdminRole` is `onlyOwner`; and the one
whitelisted caller, the automator, will only relay `execute` under `OPERATOR_ROLE` **and** a live
owner-signed order. There is no tier-1 path in.

The one place an unprivileged party *does* profit is **F-2**: there a tier-2/3 action (`dropPosition`) opens
the window, and then a tier-1 depositor mints against the deflated book — which is exactly why F-2 is rated
a medium "window", not a standalone unprivileged exploit.

---

## 2. How the system moves value, and what has to stay true

`SharedVault` is a permissionless-deposit, owner-managed pooled LP vault. A share is a claim on
`getTotalBalances()` — idle ERC-20 balances plus, for each **tracked** position, LP principal at pool spot
price plus uncollected fees net of the platform + vault-owner performance cut.

Value enters through `deposit()` (anyone) and `createVault()`. It leaves through `withdraw()` (share
holders), fee transfers to `configManager.feeRecipient()` and `vaultOwner`, and operator `sweep*`.
Positions enter tracking only through `execute()`/`recoverPosition()`, and only after
`SharedVaultPreviewLib.validatePositionAdd` confirms a whitelisted NFPM, a canonical token pair that is
also a configured vault-token pair, and vault ownership of the NFT.

Four properties have to hold for honest depositors:

* **P1 — Conservation.** Every asset a vault holds on shareholders' behalf is counted by
  `getTotalBalances()`. *Broken by F-1.*
* **P2 — Fair entry.** Minted shares ≤ contributed value ÷ current share price. Holds structurally
  (§5, D-1..D-4) *given P1*.
* **P3 — Fair exit.** Redeemed value ≤ burned shares × share price. Holds (§5, D-5..D-8).
* **P4 — Authority.** `execute()`, the sweeps, `dropPosition`, and every whitelist/fee setter are reachable
  only by their named principal, and swap payloads only with a live whitelisted-signer signature. Holds
  (§4; signature scheme analysed in §5, D-13).

---

## 3. Findings

### F-1 — Vault assets can be parked in an untracked LP position, collapsing the share price on demand — critical

**Offending code**

`sources/06-strategy-impl-v3/contracts/shared-vault/strategies/SharedV3Strategy.sol:123-158`

```solidity
function _swapAndIncreaseLiquidity(bytes calldata data) internal returns (PositionChange[] memory changes) {
  ...
  SharedStrategyGuards.requireWhitelistedNfpm(cm, params.nfpm);
  require(IERC721(params.nfpm).ownerOf(params.tokenId) == address(this), InvalidPoolTokens());   // owned…
  ...                                                                                            // …but not TRACKED
  (, , address token0, address token1, , , , , , , , ) = INFPM(params.nfpm).positions(params.tokenId);
  (uint256 total0, uint256 total1) = _swapAndPrepareIncreaseAmounts(params, token0, token1, ethValue);
  (uint128 liquidity, uint256 added0, uint256 added1) = _increasePosition(
      params.nfpm, params.tokenId, token0, token1, total0, total1,
      params.amountAddMin0, params.amountAddMin1, params.deadline);
  ...
  // No position change — existing position updated, already tracked
  changes = new PositionChange[](0);          // <-- the comment is an assumption, not a check
}
```

with `total0 = params.amount0`, `total1 = params.amount1` verbatim when `swapSourceToken == address(0)`
(`SharedV3Strategy.sol:518-521`) — i.e. caller-chosen, unbounded, drawn from vault idle balance.

The same shape exists in `SharedV4StrategyLib._executeSwapAndIncrease`
(`sources/07-.../SharedV4StrategyLib.sol:250-267`) and `SharedPancakeV4StrategyLib._executeSwapAndIncrease`
(`sources/08-.../SharedPancakeV4StrategyLib.sol:254-271`) — both check `ownerOf(tokenId) == address(this)`
and never check tracking — and reach `_increaseV4WithAmounts`, whose own comment states the problem without
fixing it:

```solidity
// swapAndIncrease/COMPOUND reach this increase chokepoint for any vault-OWNED tokenId —
// vault-TRACKED is not required — so a hooked-pool position planted on the vault ... could
// otherwise route vault funds through its add-liquidity hook.
SharedStrategyGuards.requireNoLiquidityHookV4(poolKey.hooks);
```

A hook guard was added. An accounting guard was not.

**What it breaks:** P1. `SharedVaultPreviewLib.computeTotalBalances` iterates only the `positions` array
(`SharedVault.sol:1036-1040` → `SharedVaultPreviewLib.sol:103-140`). Assets sitting inside a vault-owned
NFT that is not in that array are invisible to `getTotalBalances()`, hence to `previewDeposit`, to
`_subsequentDepositTransfers`, and to `_computeSharesFromDelta` — the entire share-pricing chain.

**Getting an untracked, vault-owned position:** `SharedVault` inherits `ERC721Holder`, whose
`onERC721Received` accepts unconditionally. Anyone can `safeTransferFrom` a Uniswap V3 position NFT into
any vault; it is owned and untracked. No `execute()` needed for this step.

**Exploit path** (single atomic transaction from a contract that is the vault owner or a granted admin):

Setup (any earlier block): mint two tiny Uniswap V3 positions on the whitelisted NFPM in the vault's own
token pair — `P0` with its tick range strictly **above** the current tick (holds token0 only), `P1`
strictly **below** it (token1 only) — and `safeTransferFrom` both into the vault.

1. `vault.execute([{ target: v3StrategyProxy, callType: DELEGATECALL, data: abi.encode(SWAP_AND_INCREASE,
   abi.encode(SwapAndIncreaseLiquidityParams{ nfpm: uniV3NFPM, tokenId: P0, amount0: <idle token0 − dust>,
   amount1: 0, amount2: 0, swapSourceToken: 0, amountAddMin0: 0, amountAddMin1: 0, gasFeeX64: 0,
   deadline: … }, new address[](0), new uint256[](0), 0)) }])`
   → single-sided `increaseLiquidity` absorbs essentially all of token0 into `P0`. `changes` is empty, so
   nothing is tracked.
2. Same for `P1` / token1.
   `getTotalBalances()` is now `[dust0, dust1]` — the assets are inside two NFTs the vault owns and does
   not count.
3. `vault.deposit(amounts, 0, 0, attacker)` — priced against the dust.
4. `vault.execute([WITHDRAW_AND_COLLECT_AND_SWAP on P0 and P1, liquidity = type(uint128).max,
   targetToken = address(0), gasFeeX64 = 0])` → full principal returns to vault idle. The emitted
   `PositionChange(false, …)` passes `verifyPositionExit` (vault owns the NFT, `getPositionAmounts` is now
   `(0,0)`) and `_removePosition` is a no-op because it was never tracked.
5. `vault.withdraw(attackerShares, [0,0], false)`.

Steps 1–5 are five separate external calls; `nonReentrant` is released between them, so one attacker
contract executes all of them in one transaction. This exact sequence is implemented and asserted in
[`poc/test/ParkAssetsPoC.t.sol`](./poc/test/ParkAssetsPoC.t.sol) (`test_F1_parkAssets_dilutesDepositors`).

**Numeric trace** — Base vault #40's live state, `minTokenPrecision = 5`, USDC 6 dec → `minAmt = 10`,
cbBTC 8 dec → `minAmt = 1000`, `S = 10e18 = 1e19`:

| | USDC (units) | cbBTC (units) |
|---|---|---|
| idle before | 2 033 280 000 | 661 340 |
| after steps 1–2 (`getTotalBalances`) | 1 | 1 |

Step 3 with `amounts = [1000, 1000]`:

* `sharesOut = min(mulDiv(1000, 1e19, 1), mulDiv(1000, 1e19, 1)) = 1e22`
* `transferAmounts[USDC] = max(mulDivRoundingUp(1e22, 1, 1e19), 10) = max(1000, 10) = 1000 ≤ amounts[0]` ✓
* `transferAmounts[cbBTC] = max(1000, 1000) = 1000 ≤ amounts[1]` ✓
* `positions.length == 0`, so `_depositProportionalToAllPositions` returns immediately; deltas are exactly
  the pulled amounts → `after = [1001, 1001]`
* `shares = min(mulDiv(1000, 1e19, 1), mulDiv(1000, 1e19, 1)) = 1e22`

New supply `1e19 + 1e22 = 1.001e22`; attacker holds **99.9001 %**.

* **Cost:** 1 000 USDC units = $0.001, plus 1 000 cbBTC units = 1e-5 BTC ≈ **$1.05**. Plus gas.
* **Take (step 5):** 99.9 % of 2 033.28 USDC + 0.0066134 cbBTC ≈ **$2 724**.
* **Net:** ≈ +$2 723 for ≈ $1.05.

The cost is set by the residual dust the attacker chooses to leave, **not** by their own stake or by the
vault's size — the same $1 takes 99.9 % of a $2 700 vault or a $27 million one. That is the
disproportionality bar, met by a wide margin. Even a sloppier execution that leaves 1 000 units of dust per
token instead of 1 costs ~$1 000 for ~99 % of the vault and is still strongly profitable.

**Why the existing protections don't stop it**

* `configManager.isWhitelistedTarget` — satisfied; the action targets the genuine whitelisted strategy proxy.
* `isWhitelistedNfpm` — satisfied; the planted NFT is on the canonical Uniswap V3 NFPM.
* `validatePositionAdd` / `verifyPositionExit` — never reached: `swapAndIncrease` returns
  `PositionChange[](0)`, so `_applyPositionChanges` decodes an empty array and does nothing.
* `sweepERC721`'s `require(positionIndex[key] == 0)` — inverted here; it protects *tracked* positions and
  is silent on untracked ones.
* `maxPositions` — untouched, the array never grows.
* `deposit`'s `minShares` — an attacker-supplied floor; they pass 0.
* `_computeSharesFromDelta`'s ceiling rounding and `minTokenPrecision` floor — both defend against *dust in
  the deposit*; neither defends against *dust in the denominator*.
* `nonReentrant` — irrelevant; the steps are sequential top-level calls.
* Slippage/`amountAddMin` — attacker-supplied, set to 0.

**Minimal fix**

Require the target position to be tracked at every increase chokepoint. Because the strategies execute in
the vault's storage under `delegatecall`, add a tracking view to the vault and gate on it:

```solidity
// ISharedVault
function isTrackedPosition(address nfpm, uint256 tokenId) external view returns (bool);

// SharedVault
function isTrackedPosition(address nfpm, uint256 tokenId) external view override returns (bool) {
  return positionIndex[keccak256(abi.encodePacked(nfpm, tokenId))] != 0;
}
```

then, in `SharedV3Strategy._swapAndIncreaseLiquidity`, `SharedV4StrategyLib._executeSwapAndIncrease` /
`_increaseV4WithAmounts`, and the Pancake twins:

```solidity
require(ISharedVault(address(this)).isTrackedPosition(nfpm, tokenId), InvalidPoolTokens());
```

(The `COMPOUND` path reaches the same chokepoint and is covered by gating `_increaseV4WithAmounts` /
`_increasePosition`.) Optionally also extend `sweepERC721`'s guard so the operator cannot walk off with a
planted, funded position.

---

### F-1b — V3's `swapAndIncrease` does not require the target position's pool tokens to be vault tokens

`SharedV3Strategy._swapAndIncreaseLiquidity` reads `token0`/`token1` straight from
`INFPM(nfpm).positions(tokenId)` and passes them to `_increasePosition`, which approves and spends them —
with **no** `_validateVaultToken` call anywhere on that path. Its V4 and Pancake twins do call
`_validatePoolVaultTokens` (`SharedV4StrategyLib.sol:260`, `SharedPancakeV4StrategyLib.sol:264`), so this
is a V3-only divergence.

Consequence: under F-1's plant-an-NFT step, the planted position may live in a pool of
`(vaultToken, attackerToken)` — a pool the attacker created via the canonical V3 factory and initialised at
a price of their choosing. Step 1 then becomes a one-way outflow rather than a reversible one: the vault's
token0 becomes single-sided liquidity in the attacker's pool, and the attacker buys it out by selling a
token they minted for free. No dilution step, no other depositors required — the vault's entire idle
balance is taken directly.

`_swapAndMint` is not affected (it calls `_validateVaultToken(params.token0/token1)`), and neither are the
V4/Pancake increase paths.

**Minimal fix:** add
`_validateVaultToken(token0); _validateVaultToken(token1);` immediately after the `positions()` read in
`_swapAndIncreaseLiquidity`, matching the V4/Pancake twins.

---

### F-2 — `dropPosition` opens the same share-price window to unprivileged depositors — medium

Same root cause, different trigger. `SharedVault.dropPosition` (`SharedVault.sol:937-944`) untracks a live
position and hands the NFT to the `operator`; only `recoverPosition` (operator-only) puts it back. Between
the two calls `getTotalBalances()` under-reports by the full value of that position, and `deposit()` has no
staleness or floor check. Any outside address watching the chain can deposit into that window, mint shares
against the deflated book, and be a pro-rata owner of the position's value the moment the operator restores
it.

The profit step here is fully unprivileged; the window has to be opened by the owner or the operator, which
is why this is a risk note attached to F-1 rather than a standalone exploit. It is worth stating because
`dropPosition` is documented as the *emergency* path — precisely when it will be used under time pressure.

**Minimal fix:** have `dropPosition` set the vault's `_paused` flag (deposits already respect
`whenVaultNotPaused`; withdrawals correctly do not), cleared by `recoverPosition`.

---

## 4. Artifact A — complete entry-point enumeration

Built mechanically from source before triage
(`scratchpad/enumerate_fns.py`), then each row accounted for. "Reachable directly" = an EOA or arbitrary
contract can call it at that address.

### 4.1 `SharedVaultFactory` — `0xeFDF2E68…dEb74F1`

| Entry point | Guard | Why it isn't exploitable |
|---|---|---|
| `initialize(address,address,address,address)` | `initializer` | Consumed at deployment (one `OwnershipTransferred` at the deploy block on every chain). |
| `createVault(string,address[4],uint256[4],uint16)` `payable` | `whenNotPaused` | Permissionless by design. Pulls only `msg.sender`'s tokens; salt `keccak(name, msg.sender, "shared-1.0")` embeds the creator, so no cross-user address collision (an attacker would need the private key of an address forced by the victim's own name bytes). `predicted.code.length == 0` blocks re-creation. |
| `createVault(…,Action[])` `payable` | `whenNotPaused` | Same, plus the factory is temporary `vaultOwner` for one `execute()`. The factory holds no persistent balances or approvals the actions could reach (its only custody is a same-call `WETH.deposit` → `transfer(vault)`); `vaultsByAddress`/`allVaults`/`isVaultAddress` are written *before* `execute`, so re-entering `createVault` only mints another fresh vault. |
| `isVault`, `getVaultsByAddress`, `allVaultsLength`, `vaultsByAddress`, `allVaults`, `isVaultAddress`, `configManager`, `vaultImplementation`, `weth`, `paused`, `owner` | — | Views. |
| `pause` / `unpause` | `onlyOwner` | Safe (4-of-9). Only gates new vault creation. |
| `setConfigManager` / `setVaultImplementation` | `onlyOwner` | Non-zero enforced; affects only vaults created afterwards — existing clones keep their init-time pointers. |
| `transferOwnership` / `renounceOwnership` | `onlyOwner` | Standard OZ. Note: changing factory ownership changes the hard-coded `operator` of *future* vaults only. |
| `sweepNativeToken` / `sweepERC20` / `sweepERC721` / `sweepERC1155` (`Withdrawable`) | `_checkOwner()` | Sweeps the factory's own balance, which is empty outside a single intra-call WETH wrap. |

### 4.2 `SharedVault` — impl `0x9916…1333`, 92 EIP-1167 clones

| Entry point | Guard | Why it isn't exploitable |
|---|---|---|
| `initialize(…)` | `initializer` | Called atomically by the factory right after `cloneDeterministic`; the pre-check `predicted.code.length == 0` makes front-running impossible. Initialising the implementation copy affects no clone (each has its own storage). |
| `deposit(uint256[4],uint16,uint256)` `payable` | `nonReentrant`, `whenVaultNotPaused` | Permissionless by design; contribution forced proportional in every token with non-zero total balance, ceiling-rounded, floored at `minTokenPrecision`, shares floor-derived from the realised balance delta. Full analysis §5 D-1..D-4. |
| `deposit(…,address receiver)` `payable` | same | `receiver` only selects the mint target; payer is always `msg.sender`. |
| `withdraw(uint256,uint256[4],bool)` | `nonReentrant` | Burns the caller's own shares; pays `floor(shares·idleBefore/supply) + realised LP-exit return`. §5 D-5..D-8. |
| `withdraw(…,address account)` | `nonReentrant` + `_spendAllowance` | Proceeds go to `msg.sender`, not `account` — unusual but strictly equivalent to `transferFrom` + `withdraw`, so an ERC-20 allowance grants no new power. |
| `execute(Action[])` | `nonReentrant`, `onlyAuthorized`, `whenVaultNotPaused` | **Exploitable — F-1 / F-1b** via the DELEGATECALL branch. The CALL branch is sound (whitelisted router, distinct vault tokens, whitelisted-signer signature over chainid‖vault‖signer‖router‖tokenIn‖tokenOut‖amountIn‖minOut‖keccak(swapData)‖deadline‖nonce, per-vault replay set, allowance scoped to `amountIn` and reset, realised `tokenOut` delta ≥ `minAmountOut`). CALL_WITH_POSITIONS is inert: the only whitelisted targets are the four strategy proxies, and every strategy entry point reverts when entered by plain `CALL` because `ISharedVault(address(this)).configManager()` / `.isVaultToken()` hit a proxy whose implementation defines neither and has no fallback; the surviving views return ≤ 128 bytes, which can only ABI-decode to a zero-length `PositionChange[]`. |
| `getTokens`, `getIdleBalances`, `getTotalBalances`, `getPositionCount`, `getPosition`, `previewDeposit`, `previewWithdraw`, `getMinDepositAmounts`, `isVaultToken`, `vaultOwner`, `configManager`, `weth`, `tokenCount`, `vaultOwnerFeeBasisPoint` | — | Views. `previewWithdraw` is a documented upper bound, never used as an on-chain guard. |
| `sweepTokens(address[],uint256[],address)` | `onlyOperator` | `require(!isVaultToken[...])` on every entry. |
| `sweepNativeToken(uint256,address)` | `onlyOperator` | No exclusion, but steady-state native balance is 0: V4/Pancake wrap-unwrap is delta-balanced (`_wrapNativeBalanceDelta` snapshots `address(this).balance` before each `modifyLiquidities`, so a pre-existing balance is never swept into WETH), deposit excess is refunded in-call, withdraw `unwrap` forwards in-call. Privileged in any case. |
| `sweepERC721(address,uint256,address)` | `onlyOperator` + `positionIndex[key] == 0` | Protects tracked positions. Does **not** protect a funded *untracked* position — the custody half of F-1. |
| `sweepERC1155(…)` | `onlyOperator` | No exclusion; the vault never holds ERC-1155 in any code path. Privileged. |
| `grantAdminRole` / `revokeAdminRole` / `setPaused` / `transferOwnership` | `onlyOwner` | `transferOwnership` rejects zero. Pausing does not block `withdraw`, so it cannot trap depositors. |
| `dropPosition(address,uint256)` | `vaultOwner` \|\| `operator` | **F-2.** Also: with `operator == address(0)` the NFT would be stranded, but the factory always passes its own non-zero `owner()`, so that branch is unreachable in the live deployment. |
| `recoverPosition(…)` | `onlyOperator` | Whitelisted NFPM + whitelisted strategy + canonical pair matches vault tokens + post-transfer `ownerOf == address(this)`. |
| `isValidSignature(bytes32,bytes)` | view, delegates to `vaultOwner` | The vault is an ERC-1271 wallet for its owner. Not currently exploitable: extracting value this way needs a *standing* ERC-20 approval from the vault to a spender that honours ERC-1271 (e.g. Permit2), and every such approval in this codebase is opened and reset inside one call. Observation O-5. |
| `onERC721Received` (`ERC721Holder`) | none | Accepts any NFT unconditionally. Harmless alone; load-bearing for F-1's plant step. |
| `onERC1155Received` / `onERC1155BatchReceived` | none | Accept unconditionally; nothing reads ERC-1155 balances. |
| `supportsInterface`, `decimals` | — | Views. |
| ERC-20 + ERC-2612 surface: `name`, `symbol`, `totalSupply`, `balanceOf`, `allowance`, `transfer`, `approve`, `transferFrom`, `permit`, `nonces`, `DOMAIN_SEPARATOR`, `eip712Domain` | standard | OZ v5.1.0 unmodified. The EIP-712 domain binds `chainid` + `address(this)`, so the user-chosen (and freely colliding) vault name cannot enable cross-vault permit replay. |
| `receive()` | none | Accepts ETH; credited nowhere, sweepable by operator only. |

### 4.3 `SharedConfigManager` — `0x67B82362…4518`

| Entry point | Guard | Why it isn't exploitable |
|---|---|---|
| `initialize(…)` | `initializer` | Consumed at deploy (Base block 47 450 856, `Initialized(1)` in the seed log). |
| `setWhitelistTargets` / `Callers` / `Nfpms` / `SwapRouters` / `Signers` | `onlyOwner` | Operator Safe. Base history swept end-to-end: unchanged since seeding. |
| `setVaultPaused`, `setFeeRecipient`, `setPlatformFeeBasisPoint`, `setMaxGasFeeX64`, `setMaxPositions`, `setMinTokenPrecision` | `onlyOwner` | Bounds enforced: fee ≤ 10 000 bps, recipient non-zero, `maxPositions > 0`. `setMaxGasFeeX64` has no upper bound — see C-2. |
| `isWhitelisted*`, `isVaultPaused`, `feeRecipient`, `platformFeeBasisPoint`, `maxPositions`, `minTokenPrecision`, `maxGasFeeX64`, `whitelisted*` mappings, `owner` | — | Views. |
| `transferOwnership` / `renounceOwnership` | `onlyOwner` | Standard OZ. |

### 4.4 `SharedVaultAutomator` — `0x7A03df8b…d34A1` (the only `isWhitelistedCaller`)

| Entry point | Guard | Why it isn't exploitable |
|---|---|---|
| `executeWithAgentAllowance(vault,actions,allowance,sig)` | `onlyRole(OPERATOR_ROLE)` + `whenNotPaused` + EIP-712 allowance signed by `vault.vaultOwner()` | Doubly gated. Allowance binds `vault` and `expirationTime`; cancellable via `cancelOrder`. |
| `executeWithUserOrder(vault,actions,order,sig)` | `onlyRole(OPERATOR_ROLE)` + `whenNotPaused` + EIP-712 Order signed by `vault.vaultOwner()` | Doubly gated. The Order binds neither the vault nor the actions and carries no nonce/expiry, so it is reusable across all of that owner's vaults until cancelled — documented in `AgentAllowanceStructHash`'s NatSpec; observation O-3. |
| `cancelOrder(bytes32,bytes)` | permissionless, keyed `(msg.sender, digest)` | A third party self-signing a known digest writes only their own entry, which no validator ever reads. No cancellation DoS. |
| `isOrderCancelled` | — | View. |
| `grantOperator` / `revokeOperator` / `pause` / `unpause` | `DEFAULT_ADMIN_ROLE` | — |
| `grantRole` / `revokeRole` / `renounceRole` / `hasRole` / `getRoleAdmin` (AccessControl) | role-admin | Standard OZ; `renounceRole` self-scoped. |
| `sweepNativeToken` / `sweepERC20` / `sweepERC721` / `sweepERC1155` | `DEFAULT_ADMIN_ROLE` | Automator holds no user funds. |
| `receive()`, `supportsInterface`, `DOMAIN_SEPARATOR`, `OPERATOR_ROLE_HASH` | — | — |

*Live role holders were not enumerated on-chain (see §7).*

### 4.5 `SharedStrategyProxy` ×4 and `SharedStrategyBeacon` ×4

| Entry point | Guard | Why it isn't exploitable |
|---|---|---|
| Proxy `fallback()` `payable` | none | Reads `beacon.implementation()` (beacon is `immutable`, so correct under a vault's delegatecall) and delegatecalls. Reached directly, every strategy function reverts — see 4.6. |
| Proxy `receive()` | none | Accepts ETH; recoverable by beacon owner. |
| Proxy `beacon()` | — | View. |
| Proxy `sweepNativeToken` / `sweepERC20` / `sweepERC721` / `sweepERC1155` | `msg.sender == beacon.owner()` | Defined on the proxy itself, so also reachable under a vault's DELEGATECALL — but only for a caller equal to the beacon owner, and there is no selector collision with the strategy ABI (verified: `0x09c5eabe`, `0x5690e167`, `0x43c9c469`, `0x2c67db8b` vs `0xba2b9b16`, `0x9225a111`, `0xc9c14d75`, `0xcfd3c73d`). |
| Beacon `setImplementation(address)` | `onlyOwner` | Operator Safe. Silent-upgrade risk O-1. |
| Beacon `implementation` / `owner` / `transferOwnership` / `renounceOwnership` | — / `onlyOwner` | — |

### 4.6 `SharedV3Strategy`, `SharedV4Strategy`, `SharedPancakeV4Strategy`

Every one of these is reachable directly at its proxy address by any caller. The table records what
happens in **both** contexts.

| Entry point | Direct call (`address(this)` = proxy) | Under vault DELEGATECALL |
|---|---|---|
| `execute(bytes)` `payable` | Reverts. V3 `SWAP_AND_MINT` at `ISharedVault(this).isVaultToken()`; `SWAP_AND_INCREASE` and `EXECUTE_INSTRUCTIONS` at `ISharedVault(this).configManager()`; V4/Pancake `_execute`/`_executeInstructions` likewise. The proxy forwards to an implementation that defines neither function and has no fallback. | Guarded by whitelisted NFPM, vault-token validation on the pool pair (V3 mint / all V4 / all Pancake), signer-signed swaps, hook-free pools, and `_applyPositionChanges` re-validation of every add. **F-1 / F-1b live here.** |
| `collectFees(address,uint256,uint16)` | Reverts — `SharedStrategyFeeConfig.performanceFeeConfig()` is evaluated as an argument and dereferences `ISharedVault(this).configManager()`. | Collects to vault idle, applies platform+owner fees; V4/Pancake swallow a hook revert only when `hasCollectableFeesForFailedCollect` is false, so a withdrawer can never over-sweep. |
| `exitProportional(…)` | Reverts at `configManager()` / `_requireWhitelistedPosm`. | Removes `floor(L·shares/totalShares)`; returns a removal change only on genuine full exit or zero liquidity. |
| `depositProportional(…)` | Returns silently for `(0,0)`; otherwise reverts at `configManager()` / `_requireWhitelistedPosm`. | Adds at the position's own range ratio; leftovers stay idle. |
| `getPositionAmounts`, `getPositionTokens`, `getPositionPrincipalAmounts`, `getPositionAmountsSplit` | Permissionless views over caller-supplied `nfpm`/`tokenId`. Read-only, no state, no approvals. `getPositionTokens` additionally enforces the no-liquidity-hook invariant on every tracking entry. `_contextWeth()` trusts `msg.sender.weth()`, but only to label the return value for that caller. | Same. |
| `swapRouter()` | Immutable view. | — |

### 4.7 Separately deployed libraries (each has its own address and `external`/`public` ABI)

| Library / functions | Called directly | Why it isn't exploitable |
|---|---|---|
| `SharedVaultPreviewLib.previewWithdraw`, `previewDeposit`, `computeTotalBalances`, `subsequentDepositTransfers`, `minDepositAmounts`, `validatePositionAdd`, `verifyPositionExit` | yes | All `view`, no state. Under a direct call `address(this)` is the library, so `validatePositionAdd`'s `ownerOf == address(this)` simply fails — nothing to gain. |
| `SharedSwapDataSignature.verify(...)` | yes (`public`) | Writes `consumedDigests` at the namespaced slot of the **library's own** storage, never a vault's, and returns bytes to the caller. Slot verified: `keccak256("krystal.shared-vault.swap-data-signature.storage")` = `0x6ce297c6014d3c10153ad923862990ba409ec008504a76b97755f106d0c7d074`, exactly the constant in source — a namespaced slot that cannot collide with `SharedVault`'s sequential layout. |
| `SharedV4StrategyLib`, `SharedPancakeV4StrategyLib`, `SharedV4SwapPipeline` (`execute`, `executePancake`, `executeToDest`, `executePancakeToDest`, `executeWithInputs`, `executePancakeWithInputs`, `depositProportional`, `collectFees`, `executeCalldata`, `executeInstructionBytes`, `swapAndMintCalldata`, `swapAndIncreaseCalldata`, `exitProportional`) | yes | Every value-moving function dereferences `ISharedVault(address(this)).configManager()` / `.weth()` / `.isVaultToken()`. Called at the library address none of those exist → revert. |
| `SharedV4ValuationLib`, `SharedPancakeV4ValuationLib` (`getPositionAmounts`, `getPositionPrincipalAmounts`, `getPositionAmountsSplit`, `hasCollectableFeesForFailedCollect`) | yes | Pure/view over caller-supplied POSM. |

None of these libraries declares storage; only `SharedSwapDataSignature` touches an explicit slot. The
three strategy implementations hold only `immutable swapRouter`, and `SharedStrategyProxy` only
`immutable beacon` — so **no delegatecalled code can collide with `SharedVault`'s layout** (checked
explicitly because `vaultOwner` sits at slot 1).

### 4.8 `SmartWalletProxy` → `SmartWalletImplementation` — `0x6fD48197…Dd67D` (the only `isWhitelistedSwapRouter`)

| Entry point | Guard | Why it isn't exploitable |
|---|---|---|
| Proxy `fallback()` / `receive()` | none | Delegates to `implementation()` at the EIP-1967-style slot. |
| Proxy `implementation()`, `getAllSupportedSwaps/Lendings/PlatformWallets` | — | Views. |
| Proxy `updateNewImplementation`, `updateSupportedSwaps`, `updateSupportedLendings`, `updateSupportedPlatformWallets` | `onlyAdmin` | Admin is the same operator Safe. |
| `swap(SwapParams)` `payable` | `nonReentrant` | Pulls `srcAmount` from `msg.sender` via allowance and sends output to `msg.sender`. **This is what bounds the vault's transient approval:** the router only ever calls `transferFrom(msg.sender, …)`, so no third party can spend a vault's allowance — only the vault itself, inside its own `nonReentrant` `execute()`. |
| `swapAndDeposit` / `swapAndRepay` `payable` | `nonReentrant` + `supportedLendings` | Destination is an admin-whitelisted lending adapter; position credited to `msg.sender`. |
| `withdrawFromLendingPlatform` | `nonReentrant` + `supportedLendings` | Pulls the caller's own lending token. |
| `claimPlatformFee(IERC20Ext[])` | `nonReentrant`, permissionless | Hard-scoped to `platformWalletFees[msg.sender][token]` and leaves a 1-wei residue; cannot reach another wallet's accrual or the router's unaccrued balance. The archetypal "odd little claim function" — checked, and closed. |
| `adminClaimPlatformFees`, `adminClaimPlatformFeesUrgent`, `setAdminFeeCollector`, `approveAllowances` | `onlyAdmin` | `…Urgent` sweeps the router's whole balance to `adminFeeCollector`; the router custodies nothing between transactions (`nonReentrant` on every mutating path). |
| `getExpectedReturn`, `getExpectedReturnWithImpact`, `getExpectedIn`, `getExpectedInWithImpact` | — | Views. |
| `platformWalletFees`, `adminFeeCollector`, `admin`, `pendingAdmin` | — | Views. |
| `transferAdmin`, `transferAdminQuickly` (`PermissionAdmin`) | `onlyAdmin` | Non-zero enforced. |
| `claimAdmin()` | permissionless *signature* | `require(pendingAdmin == msg.sender)`. Closed. |
| `withdrawToken`, `withdrawEther` (Kyber `Withdrawable`) | `onlyAdmin` | Router holds no user funds between transactions. |
| `receive()` | none | — |

---

## 5. Artifact B — state-dependency map and composition analysis

### 5.1 Writer → reader table

| State | Written by | Read by (and trusted for what) |
|---|---|---|
| `positions[]`, `positionIndex` | `execute` (`_applyPositionChanges`), `withdraw` (removal on full exit), `dropPosition`, `recoverPosition` | `computeTotalBalances` (share price), `previewWithdraw`, `_depositProportionalToAllPositions`, `withdraw`'s exit loop, `sweepERC721`'s guard, `_addPosition`'s `maxPositions` check |
| ERC-20 balances of vault tokens (idle) | any token transfer in/out, `deposit` pull, `withdraw` payout, LP add/remove, fee transfers | `_getIdleBalances` → `computeTotalBalances`, `_measureActualPulled`, `withdraw`'s `idleBefore`/`idleAfter`, every strategy's before/after deltas |
| `totalSupply`, `balanceOf` | `_mint` in `deposit`/`initialize`, `_burn` in `withdraw`, ERC-20 transfers | `deposit` (`currentTotalSupply`), `withdraw` (`currentTotalSupply`, allowance), previews |
| Pool `slot0.sqrtPriceX96`, `feeGrowth*`, tick data | **anyone**, by swapping | `getPositionAmountsSplit`/`PrincipalAmounts` → `computeTotalBalances` → share price; `depositProportional`'s liquidity quote |
| NFPM `positions().liquidity` / `tokensOwed` | vault LP ops; `increaseLiquidity` also by anyone | valuation, `exitProportional` |
| `configManager` whitelists / `platformFeeBasisPoint` / `minTokenPrecision` / `maxPositions` / `maxGasFeeX64` / `isVaultPaused` / `feeRecipient` | `onlyOwner` | every guard in `execute`, fee math, deposit floors, pause |
| `consumedDigests` (namespaced slot, per vault) | `SharedSwapDataSignature.verify` | itself, for replay |
| `vaultOwner`, `admins`, `_paused`, `_status` | `transferOwnership`, `grant/revokeAdminRole`, `setPaused`, `nonReentrant` | `_onlyAuthorized`, `_whenVaultNotPaused`, fee recipient (`fc.vaultOwner`) |

### 5.2 Compositions examined

**D-1 — `execute` writes `positions`, `deposit`/`withdraw` read it for pricing.** This is the pair F-1
breaks: `execute` can move assets *without* writing `positions`, so `deposit`'s reader trusts a figure the
writer just falsified. All other `execute` → `positions` transitions are re-validated
(`validatePositionAdd`: strategy probe, canonical pair from the NFPM, vault-token membership, `ownerOf ==
vault`; `verifyPositionExit`: if the vault still holds the NFT, the strategy must report `(0,0)`).

**D-2 — Anyone writes pool price; `deposit` reads it.** *No exploit.* Write the price to `p`, then deposit.
The depositor must contribute `k·B_i(p)` of **every** token. For a concentrated-liquidity position, value
`V(p)` is concave with `V'(p) = a₀(p)`, so the bundle held at `p` valued at the true price `p*` is the
tangent line `V(p) + V'(p)(p*−p) ≥ V(p*)`. Carrying that through both sub-cases:

* deposit reaches the LP (`toAdd = k·principal`, adding exactly `k·L`): the whole vault scales by
  `(1+k)`, the attacker owns `k/(1+k)` and gets back exactly `k ×` the original vault at `p*`, having paid
  `k·[W(I+F) + W(a(p))] ≥ k ×` that. Loss.
* deposit stays idle (clamped `toAdd`): paid − received `= k·[W(a(p)) − W(a(p*))]/(1+k) ≥ 0`. Loss.

**D-3 — Same, with the attacker owning the pool.** No change: the inequality does not depend on who
supplies the rest of the pool's liquidity. Deposit-side manipulation is loss-making regardless.

**D-4 — `deposit` repetition (split vs. single).** `transferAmounts` uses `mulDivRoundingUp` and is floored
at `minAmt`; `shares` uses floor `mulDiv`. Both round against the depositor and both apply per call, so
N small deposits pay ≥ what one large deposit pays and mint ≤ what it mints. Adding liquidity also rounds
against the payer per call (`getLiquidityForAmounts` floors, the pool charges `getAmount*Delta` rounded
up), so splitting is strictly worse. **Splitting is never profitable here.**

**D-5 — Anyone writes pool price; `withdraw` reads it.** *Exactly self-cancelling, therefore no exploit.*
For a full-range position with pool liquidity `L_pool`, vault liquidity `L_v`, share `f`, `u = √p`,
`u* = √p*`: the mispriced withdrawal gains `f·L_v·(u−u*)²/u`, while the round-trip swap (out with
liquidity `L_pool`, back with `L_pool − f·L_v`) costs exactly `f·L_v·(u−u*)²/u`. Net zero before swap fees
and flash-loan fees, negative after. Remaining holders are also unharmed once the price returns. The
concentrated-liquidity case is the same computation restricted to the active range.

**D-6 — `withdraw` repetition.** Withdrawing `s` in one call vs. `s₁+s₂`: `currentTotalSupply` is read
pre-burn each time, the idle slice is `floor(sⱼ·idleⱼ/Sⱼ)`, and the LP removal is
`floor(Lⱼ·sⱼ/Sⱼ)`. Telescoping gives the identical total before rounding; every floor loses the splitter
dust. The `liquidityToRemove == 0` early return makes very small splits strictly worse (the LP portion is
forfeited to the remaining holders). **Splitting is never profitable.**

**D-7 — `collectFees` writes idle; `withdraw`'s `idleBefore` reads it.** Correct ordering: the collect loop
runs over **all** positions *before* the snapshot, so accumulated fees are split pro-rata rather than swept
by the current withdrawer. The subsequent `collect(type(uint128).max)` inside `exitProportional` can only
return principal, because no swap occurs between the two and fee growth cannot advance within a
transaction. Verified the preview math matches the settlement math wei-for-wei:
`SharedVaultPreviewLib.netAfterPerformanceFees` reproduces `SharedStrategyFees.applyFees` exactly
(each fee computed from the original amount, applied sequentially, each clamped to the remainder), and
`_performanceFeeBps` reproduces `performanceFeeConfig`'s owner-share clamp.

**D-8 — Mid-loop callback inside `withdraw`.** The payout loop hands control to `msg.sender` between token
iterations, either via `WETH.withdraw` + `call{value:}` when `unwrap == true`, or via a callback-style
token. Traced: during that window the attacker can donate tokens to inflate `idleAfter[j]` for a later
`j`, which returns exactly the donation (`amounts[j] = fair + lpExit + D`, net zero), and cannot re-enter
`deposit`/`withdraw`/`execute` — all three share one `nonReentrant` slot. `dropPosition`, `setPaused` and
ERC-20 transfers are reachable but affect nothing already computed in this call. **No gain.**

**D-9 — `initialize`/`withdraw` write `totalSupply`; `deposit` reads `totalSupply == 0`.** The fixed
`INITIAL_SHARES` first-deposit branch is only reachable at genuine zero supply. A full withdrawal drains
idle to zero (`shares == supply` ⇒ `floor(shares·idle/supply) = idle`) and fully exits every position
(`liquidityToRemove = posLiquidity`), so the "zero supply with lingering value" state the source comment
acknowledges is not attacker-reachable. Donating to a not-yet-created vault (the clone address is
predictable) only forfeits the donation: `initialize`'s `balanceOf > 0` check is satisfiable by a donation
but the creator still pays their full `initialAmounts` via `safeTransferFrom`. Classic first-depositor
inflation does not apply: subsequent deposits pull `ceil(sharesOut·B_i/S)` rather than the caller's
declared `amounts`, so inflating `B` inflates the price *and* the required payment symmetrically.

**D-10 — LP-add rounding writes principal; `_computeSharesFromDelta` reads it.** Quantified: the reported
principal can exceed the amount actually paid by at most 1 wei per token per position
(`getAmountsForLiquidity` floors a linear function, the pool charges the ceiling). The resulting share
over-mint is `1 wei × S/B_i`, worth exactly 1 wei of that token, and the binding token is the min across
all required tokens. ≤ ~20 wei of value at `maxPositions = 20`. Not exploitable.

**D-11 — Dust denominators.** Checked the case that F-1 weaponises, in isolation: with `B_i` at 1 wei,
`S/B_i` is enormous, so 1 extra wei buys `S` shares. Reached only if something *else* drove `B_i` to dust.
Absent F-1/F-2 nothing an unprivileged actor can do moves `B_i`: they cannot untrack a position
(`_removePosition` is reachable only via `execute`, a full-supply `withdraw`, or `dropPosition`), cannot
burn an NFT, and cannot make `positions()` revert into the valuation libraries' `catch → (0,0,0,0)` paths.
The gas-griefing variant (starving the inner `positions()` call so the `catch` fires) fails on the 63/64
rule: after the catch only ~1/64 of ~15 k gas remains, nowhere near enough to finish the deposit.

**D-12 — Epoch/boundary crossings.** There are no epochs, checkpoints, or time-weighted accumulators in
this system. The only time-dependent values are `deadline` on swap signatures and NFPM calls, and
`block.timestamp` passed as the deadline on internal calls. Nothing accrues per-block, so there is no
boundary to straddle.

**D-13 — Swap-signature binding and replay.** The digest covers `chainid`, `vault`, `signer`, `swapRouter`,
`tokenIn`, `tokenOut`, `amountIn`, `amountOutMin`, `keccak256(swapData)`, `deadline`, `nonce`; the envelope's
`vault` is checked against `address(this)`, the `signer` against the live whitelist, and the digest is
recorded in `consumedDigests` **in the vault's own storage** (the library is `public`, hence delegatecalled
from every path — vault `execute`, `SharedV3Strategy._swap`, `SharedV4SwapPipeline._swap` — so all three
share one per-vault replay set). Replay is closed across chains, vaults, routers, amounts, payloads and
call paths. The replay check precedes signature verification so a bad signature cannot burn a digest.
Residual: the signer sets `amountOutMin`, and the digest is a raw `keccak256` rather than an EIP-191/712
envelope — see O-4.

**D-14 — Router allowance window.** `execute`'s CALL branch approves exactly `amountIn` to the router and
resets to 0 after. During the window only the vault can cause a spend, because
`SmartWalletImplementation.swapInternal` only ever calls `safeTransferFrom(msg.sender, …)` and routes
output to `msg.sender`. The router's own `nonReentrant` blocks re-entry, and the vault's blocks re-entry
into the vault. Caveat: `SafeApprovalLib.safeApprove(token, spender, 0)` intentionally ignores the return
value, so a token that reverts on a zero approval would leave a residual allowance to the (whitelisted)
router — not currently reachable for a value loss, but worth noting.

**D-15 — Cross-vault coupling.** Vaults share only the `ConfigManager` (read-only from a vault's
perspective), the router (per-call allowance, `nonReentrant`), and the strategy proxies (stateless,
`immutable`-only). No vault can read or write another's state. Confirmed no storage collision from any
delegatecalled code (§4.7).

**D-16 — `CALL_WITH_POSITIONS` as a composition.** The only whitelisted targets are the four strategy
proxies. Entered by plain `CALL` every mutating entry point reverts at the first `ISharedVault(this).…`
dereference, and the surviving views return at most 128 bytes — which can ABI-decode to a `PositionChange[]`
only if the length word is zero, i.e. an empty array. So this path cannot add, remove, or fund a position.

**D-17 — `withdraw`'s position-array mutation during iteration.** `while (p < positions.length)` with `p`
advanced only when nothing was removed: correct for the swap-with-last pattern, and terminating. It would
mis-iterate (re-entering `exitProportional` on the same index) if a strategy returned a removal for a
*different* `(nfpm, tokenId)` than the one passed. V3, V4 and Pancake all return changes for the same
position. **Unverifiable for the fourth strategy** — §7.

---

## 6. Configuration audit (as deployed)

| Parameter | Live value | Assessment |
|---|---|---|
| `platformFeeBasisPoint` | 500 (5 %), identical on all 6 chains | Coherent; ≤ 10 000. Live-read, so a change instantly reprices every vault — documented, and a governance action. |
| `feeRecipient` | `0x12Eb25bc…8be4`, 2-of-3 Safe | Non-zero, separate from the operator Safe. |
| `maxPositions` | 20 | > 0. Bounds the deposit/withdraw loops. A vault owner filling all 20 slots with expensive strategies is a gas-griefing vector against their own depositors' withdrawals; not a theft. |
| `minTokenPrecision` | 5 | **C-1.** Effective floor per token is `10^(dec−5)`: 10 units USDC (≈ $0.00001), 1 000 units cbBTC (≈ $1). Correct direction — sub-threshold depositors over-pay, existing holders are never diluted. It is also the reason F-1's floor cost is ~$1 rather than ~$0. |
| `maxGasFeeX64` | `(3 << 64)/10` = 30 % | **C-2 — the one parameter worth changing.** `gasFeeX64` is caller-supplied and applied to the *full input amounts* in `_takeInputGasFee` (V3 swap-and-mint / swap-and-increase) and `_takeInputGasFeesAndSplit` (V4/Pancake), and to removed principal in `_decreasePrincipal`. An `execute`-authorised caller can therefore skim 30 % of whatever passes through, repeatedly. It goes to `configManager.feeRecipient()`, never to the caller, so this is destruction rather than theft — but a 30 % ceiling on a "gas fee" is far above what a gas reimbursement needs, and no code path bounds it against actual gas. Recommend lowering to a value consistent with real reimbursement (or 0, which the interface documents as supported). |
| `isVaultPaused` | `false` everywhere | Expected. |
| Whitelisted targets | 4 strategy proxies, **one unverified** (`0x724a00c8…c4F5` → `0x16BF4C53…5608`) | **C-3.** A live DELEGATECALL target running in every vault's storage whose source could not be read. §7. |
| Whitelisted callers | 1 — `SharedVaultAutomator` | Consistent with the design; the automator is itself doubly gated. |
| Whitelisted NFPMs | 8, all identity-checked genuine | Note: **no pool or fee-tier whitelist exists.** Whitelisting an NFPM admits every pool it can mint into, including pools an attacker creates and initialises at an arbitrary price. This is what makes F-1b's extraction step free. |
| Whitelisted swap routers | 1 — `SmartWalletProxy` | Its `swap()` always pays out to `msg.sender`, which is what keeps the vault's transient allowance safe. |
| Whitelisted signers | 3 EOAs (`0x7d9c8f32…838f`, `0xb7ff8003…c664`, `0x05c5b3d2…ee58`) | Hot keys, as the interface NatSpec says. Blast radius on compromise is bounded: a signer alone cannot call `execute()` on anyone's vault, so compromise requires *also* a vault owner key or the automator operator role. Good compartmentalisation. |

No combination of these values makes a guard vacuous or a cap unreachable. C-2 is the only value I would
change on its own merits.

---

## 7. Boundary — what this audit does not establish

**Off-chain components.** Two parts of this system's safety live off-chain and cannot be verified from the
chain:

1. *The swap signers' policy.* The on-chain half is sound (D-13): the digest binds every field the vault
   acts on, replay is closed per vault, and the realised output delta is checked against the signed
   `amountOutMin`. But the vault never forms an opinion about whether `amountOutMin` is *reasonable* — it
   only checks the delta clears it. If the backend signs `amountOutMin = 0`, or a stale floor, or a
   `swapData` that routes through an adapter which pays out somewhere unhelpful, the vault will execute it
   and the loss is bounded only by the vault's balance of `tokenIn`. What the on-chain code *does*
   guarantee is that the proceeds must land in the vault and that `tokenIn`/`tokenOut` are both configured
   vault tokens — so a compromised signer cannot exfiltrate to an arbitrary recipient in one step, and
   still needs an `execute()`-authorised caller.
2. *The automator's operator set and order issuance.* `executeWithUserOrder` accepts an owner-signed Order
   that binds neither the vault nor the actions and never expires (O-3). Everything that keeps this safe —
   how orders are scoped, how long they are held, who holds `OPERATOR_ROLE` — is off-chain. Live role
   holders were not enumerated; if `OPERATOR_ROLE` were held broadly, every vault whose owner has ever
   signed any order is exposed to arbitrary whitelisted `execute()` calls, which is exactly the
   authorisation F-1 needs.

**Code I could not read.** The fourth whitelisted strategy implementation
(`0x16BF4C53Fa55149f5A36B9795c96D849AFda5608`, 20 158 bytes, unverified) is a live DELEGATECALL target
reachable from every vault's `execute()` — and from `deposit()`/`withdraw()` for any position tracked
against it. I have assumed it behaves like its three verified siblings. Conclusions that would change if
that assumption is wrong: D-17 (the withdraw loop's termination and correctness depend on it returning
changes only for the position it was passed); D-7 (fee-settlement parity with the preview math); D-2/D-5
(valuation honesty); and, if it declares storage variables, §4.7's no-collision result — a delegatecalled
contract with a state variable at slot 1 would overwrite `vaultOwner`. It should be reviewed or
de-whitelisted before F-1's fix is considered complete.

**Configuration I could not verify.** Whitelist membership was swept end-to-end only on Base. The other
five chains were confirmed for owner / pause / fee-recipient / platform-fee only. If any of them whitelists
a different target, caller, router or signer set, §4 and §6 do not cover it.

**Third-party contracts** (Uniswap V3/V4, PancakeSwap V3/Infinity, SushiSwap V3, Aerodrome Slipstream,
Permit2, the Kyber swap adapters behind `supportedSwaps`, and any `supportedLendings` adapter) were treated
as trusted-by-reputation and their sources were not reviewed. Notably, the router's `swapAndDeposit` /
`swapAndRepay` paths hand vault tokens to an admin-whitelisted lending adapter whose behaviour I did not
verify.

---

## 8. Observations (not findings)

* **O-1 — Beacon upgrades are silent.** Each `SharedStrategyProxy` reads `beacon.implementation()` on every
  call, so the operator Safe can change what a permanently-whitelisted DELEGATECALL target does without
  touching the ConfigManager. Deliberate, but it means whitelist immutability is not behavioural
  immutability.
* **O-2 — `dropPosition` custody is one-way.** The operator can unilaterally untrack any position on any
  vault and take the NFT; only the operator can return it. Documented in the source, but it is the largest
  single trust concentration in the graph.
* **O-3 — `executeWithUserOrder` orders are unscoped and permanent.** The Order struct binds neither the
  vault nor the actions and carries no nonce or expiry, so one signature authorises arbitrary whitelisted
  `execute()` calls on *every* vault that owner controls, until cancelled. `executeWithAgentAllowance` is
  strictly narrower (binds `vault` + `expirationTime`) and should be preferred.
* **O-4 — Swap digests are raw hashes.** `SharedSwapDataSignature.hash` returns a bare `keccak256` with no
  EIP-191/712 domain envelope, and it is verified with `ECDSA.tryRecover`. Deliberate per the NatSpec, but
  it means those three hot keys must never be exposed to a generic "sign this 32-byte hash" interface, and
  it removes the type-domain separation that would otherwise make cross-protocol signature confusion
  impossible by construction.
* **O-5 — `isValidSignature` is a blanket ERC-1271 delegation.** The vault will attest to anything its
  owner signs. Not currently monetisable (every ERC-20 approval the vault issues is opened and reset inside
  one call, so there is no standing spender to permit), but it becomes a direct drain the moment any
  standing approval to a Permit2-style spender is introduced.
* **O-6 — EIP-7702 and `SignatureChecker`.** `isValidSignatureNow` branches on `signer.code.length`. If any
  whitelisted swap signer EOA ever takes an EIP-7702 delegation, signature checking silently switches to
  ERC-1271 against the delegate. One of the nine multisig signers already has an active delegation
  (`MAPPING.md` §5), so this is not hypothetical for this team's key-management practices — worth an
  explicit policy that signer keys never delegate.
* **O-7 — `SafeApprovalLib.safeApprove(_, _, 0)` ignores failure** by design (for tokens that reject
  zero-approvals). A token that *reverts* on `approve(spender, 0)` would leave a residual allowance to a
  whitelisted spender after a strategy call. Not currently exploitable; a latent sharp edge.

---

*Findings F-1 and F-1b were each tested against the guards elsewhere in the codebase before being
reported: whitelist checks, `validatePositionAdd`/`verifyPositionExit`, the sweep exclusions, `maxPositions`,
`minShares`, the deposit rounding floors and the reentrancy guard were all checked individually and none
closes the path. The numeric trace in §3 uses the live Base state and the live `minTokenPrecision`.*
