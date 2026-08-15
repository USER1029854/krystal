# Krystal Community Vault — exploitability review

Adversarial review of the `SharedVaultFactory` contract graph mapped in [`MAPPING.md`](./MAPPING.md).
Scope: protocol execution, asset movement, accounting, pricing, permissions, integrations.

Target for a reportable finding: a reachable state that breaks a solvency / accounting / access
invariant **and** yields attacker gain that is large and roughly independent of attacker capital.

---

## 1. System model

**What the protocol is.** `SharedVaultFactory` deploys EIP-1167 clones of `SharedVault`. Each vault is
an ERC20 share token over a basket of **up to 4 fixed ERC20s** chosen at creation, plus **up to 20
tracked concentrated-liquidity LP positions** (Uniswap V3 / SushiSwap V3 / PancakeSwap V3 / Aerodrome
Slipstream / Uniswap V4 / PancakeSwap Infinity) held as NFTs by the vault itself.

**Accounting identity.** Every share is backed by a proportional slice of

```
totalBalances[i]  =  idle[i]                               // ERC20 balanceOf(vault)
                  +  Σ_p principal[p][i]                   // LP liquidity valued at pool spot price
                  +  Σ_p (1 − f) · uncollectedFees[p][i]   // LP fees, NET of performance fees
```

where `f = (platformFeeBasisPoint + vaultOwnerFeeBasisPoint)/10_000`, computed sequentially and
clamped so `platform + owner ≤ 100%`. Live on all six chains: `platformFeeBasisPoint = 500` (5%),
`maxPositions = 20`, `minTokenPrecision = 5`, `maxGasFeeX64 = 0.3·2⁶⁴`.

The `(1 − f)` factor is the load-bearing part: uncollected LP fees are only **partly** shareholder
value; the `f` slice is earmarked for the platform fee Safe and the vault owner, and is deliberately
**excluded** from `totalBalances` so share price never prices in money the shareholders will not get.

**Value in.** `createVault` (tokens pushed to the clone pre-`initialize`, `INITIAL_SHARES = 10e18`
minted flat) and `deposit()` (permissionless, proportional, shares derived from the realized
`totalBalances` delta).

**Value out.** `withdraw()` (permissionless, proportional; pre-collects fees on every tracked
position, then exits `shares/supply` of each position's liquidity); performance/platform/gas fee
transfers inside `SharedStrategyFees.applyFees`; operator `sweep*` (vault tokens and tracked NFTs
excluded).

**Authority.** `vaultOwner` (set at init, transferable) + `admins` + `configManager.isWhitelistedCaller`
may call `execute()`. `operator` (= factory owner, **fixed forever at init**) may sweep non-vault
assets and `recoverPosition`. `SharedConfigManager` owner controls all five whitelists, fees and the
global pause. `execute()` is not an arbitrary-call dispatcher — DELEGATECALL/CALL_WITH_POSITIONS
targets must be whitelisted, and the CALL swap path additionally requires an unexpired,
non-replayed signature from a whitelisted signer binding
`chainId‖vault‖router‖tokenIn‖tokenOut‖amountIn‖minAmountOut‖keccak(swapData)`.

## 2. Invariants targeted

| # | Invariant |
|---|---|
| I1 | Shares minted ≤ value actually contributed, priced at the pre-deposit share price |
| I2 | Tokens paid out on `withdraw` ≤ `shares/supply` × shareholder-owned assets |
| I3 | `totalBalances` never counts value the shareholders have no claim on (the `f` fee slice) |
| I4 | Performance + platform fees are charged exactly once on every LP fee that is realized into the vault |
| I5 | Position tracking ⇒ vault owns the NFT, pool tokens are vault tokens, NFPM is whitelisted |
| I6 | Value can only leave to `msg.sender` (proportionally) or to governance-set fee recipients |
| I7 | `execute` authority is not obtainable without owner/admin/whitelist grant |
| I8 | Swap calldata executes only with a live whitelisted-signer signature, single-use, vault-bound |
| I9 | Reaching `totalSupply == 0` implies the vault is empty |
| I10 | Deposit/withdraw cannot be re-entered across each other or across `execute` |
| I11 | Non-standard ERC20 behaviour (FOT, reentrant, returns-false) credits actual received amounts only |

Finding 1 below breaks **I4**, and through it **I1** and **I3**.

---

## 3. Findings

### F-1 — Permissionless `deposit()` realizes uncollected V4 / Infinity LP fees with **no performance fee**, and mints the un-charged fee to the depositor as free shares

| | |
|---|---|
| **Bug class** | Accounting / fee-settlement omission on a permissionless path |
| **Severity** | Medium |
| **Confidence** | High — mechanism verified against the deployed `PositionManager` / `CLPositionManager` source |

#### Root cause

`SharedVault._deposit` pushes each depositor's proportional slice into every tracked position and then
prices the deposit off the **realized** `totalBalances` delta:

`sources/02-shared-vault-implementation/contracts/shared-vault/core/SharedVault.sol:291-297`
```solidity
actualPulled = _measureActualPulled(idleBeforePull);
_depositProportionalToAllPositions(currentTotalSupply, totalBalancesBefore, actualPulled, slippageBps);
uint256[4] memory totalBalancesAfter = _getTotalBalances();
shares = _computeSharesFromDelta(currentTotalSupply, totalBalancesBefore, totalBalancesAfter, transferAmounts);
```

For V4/Infinity positions that lands in
`sources/07-strategy-impl-v4/contracts/shared-vault/libraries/SharedV4StrategyLib.sol:96-114`
(and the byte-identical twin `SharedPancakeV4StrategyLib.sol:96-114`):

```solidity
bytes memory actions = hasNative
  ? abi.encodePacked(
    uint8(Actions.INCREASE_LIQUIDITY),
    uint8(Actions.CLOSE_CURRENCY),
    uint8(Actions.CLOSE_CURRENCY),
    uint8(Actions.SWEEP)
  )
  : abi.encodePacked(
    uint8(Actions.INCREASE_LIQUIDITY), uint8(Actions.CLOSE_CURRENCY), uint8(Actions.CLOSE_CURRENCY)
  );
...
pm.modifyLiquidities{ value: nativeValue }(abi.encode(actions, params), block.timestamp);
```

There is **no `SharedStrategyFees.applyFees` call anywhere in `depositProportional`**. Compare the
operator-driven twin, which settles fees before touching liquidity
(`SharedV4StrategyLib.sol:373-380`):

```solidity
ICommon.FeeConfig memory fc = SharedStrategyFeeConfig.performanceFeeConfig();
if (gasFeeX64 > 0) { ... }
(uint256 fee0, uint256 fee1) = SharedStrategyFees.applyFees(token0, collected0, token1, collected1, fc);
```

In Uniswap V4 / PancakeSwap Infinity an `INCREASE_LIQUIDITY` **realizes the position's entire accrued
fee balance into the caller's open delta**, and `CLOSE_CURRENCY` pays it out. From the deployed
`PositionManager` (Ethereum `0xbD216513d74C8cf14cf4747E6AaA6420FF64ee9e`, and identically Pancake's
`CLPositionManager` on BSC `0x55f4c8ab…cC226`):

```solidity
function _increase(uint256 tokenId, uint256 liquidity, uint128 amount0Max, uint128 amount1Max, bytes calldata hookData) ... {
    (BalanceDelta liquidityDelta, BalanceDelta feesAccrued) = _modifyLiquidity(...);
    // Slippage checks should be done on the principal liquidityDelta which is the liquidityDelta - feesAccrued
    (liquidityDelta - feesAccrued).validateMaxIn(amount0Max, amount1Max);
}

function _close(Currency currency) internal {
    int256 currencyDelta = poolManager.currencyDelta(address(this), currency);
    address caller = msgSender();              // == the SharedVault (delegatecall preserves it as the locker)
    if (currencyDelta < 0) _settle(currency, caller, uint256(-currencyDelta));
    else                   _take(currency, caller, uint256(currencyDelta));   // ← fees paid to the vault
}
```

Note `validateMaxIn` is applied to `liquidityDelta − feesAccrued`, i.e. the **principal only** — the
`amount0Max`/`amount1Max` caps the vault passes do **not** bound the fee sweep.

**Invariant violated (I4/I3).** Before the call the fees were valued at `(1 − f)·owed` inside
`totalBalances` (`SharedVaultPreviewLib.computeTotalBalances → _netPositionAmount →
netAfterPerformanceFees`). After the call they sit in `idle` at **100%**. The vault's measured
`totalBalances` therefore jumps by `f · owed` beyond anything the depositor supplied — and
`_computeSharesFromDelta` credits the whole jump to that depositor:

`SharedVault.sol:394-416`
```solidity
uint256 added = balancesAfter[i] - balancesBefore[i];
uint256 s = FullMath.mulDiv(added, currentTotalSupply, balancesBefore[i]);
if (s < shares) shares = s;
```

`added_i = pulled_i + f·owed_i`, where only `pulled_i` came from the depositor.

This does **not** affect V3-family strategies: `INFPM.increaseLiquidity` leaves fees as `tokensOwed*`
on the NFT, so `_positionAmountsSplit` keeps valuing them net and no jump occurs.

#### Attack flow

1. Pick any live vault with ≥ 1 tracked Uniswap-V4 or PancakeSwap-Infinity position carrying
   uncollected fees (the steady state — fees only reset on a `withdraw()` or an operator compound).
2. Call `deposit(amounts, slippageBps = 0, minShares = 0)` with the smallest `amounts` that satisfy
   `_buildTransferAmounts` and still produce `liquidityToAdd ≥ 1` in `depositProportional`
   (order of $1–$10 for any realistic pool). `slippageBps` **must** be 0 — see "why protections fail".
3. `_depositProportionalToAllPositions` delegatecalls `depositProportional` for each position;
   `INCREASE_LIQUIDITY + CLOSE_CURRENCY` sweeps 100% of each position's accrued fees into vault idle,
   fee-free.
4. `_getTotalBalances()` is re-read; `shares` is computed from the inflated delta and minted.
5. Call `withdraw(shares, 0, false)` — in the same transaction is fine, the two entry points are
   sequential, not nested. `collectFees` now finds `owed == 0`, so nothing is charged, and the
   attacker takes their proportional slice, which includes the `f · owed` they were just credited.

#### Proof — numeric trace

Vault: `tokens = [WETH(18), USDC(6)]`, `S = totalSupply = 1e19`, one in-range Uniswap V4 position.
`platformFeeBasisPoint = 500` (live), `vaultOwnerFeeBasisPoint = 2000` ⇒ `f = 25%`.
`minTokenPrecision = 5` ⇒ `minAmt_WETH = 1e13`, `minAmt_USDC = 10`. WETH = $3,000.

| | WETH | USDC |
|---|---|---|
| position principal | 100 | 300,000 |
| uncollected fees `owed` | 0.5 | 1,500 |
| idle | 0 | 0 |
| `B` = principal + 0.75·owed | **100.375** | **301,125** |

Attacker deposits `amounts = [3.33e15 wei WETH (≈$10), 1e7 wei USDC ($10)]`:

- `sharesOut = min(⌊3.33e15·1e19/100.375e18⌋, ⌊1e7·1e19/3.01125e11⌋) = 3.3176e14`
- `T_WETH = ⌈3.3176e14·100.375e18/1e19⌉ = 3.33e15` ✓, `T_USDC = ⌈3.3176e14·3.01125e11/1e19⌉ = 9,990,300` ✓ (≤ supplied)
- `toAdd0 = 3.3176e15`, `toAdd1 = 9.9528e6` (both > 0, clamp applied) → `liquidityToAdd > 0`

`modifyLiquidities` net deltas: token0 `+0.5 − 0.0033 = +0.4967 WETH` (**taken to vault**),
token1 `+1500 − 9.95 = +1490.05 USDC` (**taken to vault**).

| | WETH | USDC |
|---|---|---|
| idle after | 0.00333 − 0.0033 + 0.5 = **0.50003** | 9.9903 − 9.9528 + 1500 = **1500.0375** |
| principal after | 100.0033 | 300,009.95 |
| `B'` | **100.5033** | **301,510.0** |
| `added = B' − B` | **0.12833** | **385.0** |
| = `pulled + f·owed` | 0.00333 + 0.125 ✓ | 9.9903 + 375 ✓ |

`shares = min(⌊0.12833e18·1e19/100.375e18⌋, ⌊385e6·1e19/301125e6⌋) = 1.27849e16`

- new supply `= 1e19 + 1.27849e16`; attacker fraction `= 1.27686e-3`
- `TotalValue' = 100.5033 WETH ($301,510) + $301,510 = $603,020`
- attacker's redeemable value `= 1.27686e-3 × $603,020 = $770.0`
- attacker paid `$10.00 + $9.99 = $19.99`

**Net profit = $750.00 = f × owed = 0.25 × ($1,500 + $1,500).** The deposit size cancels out
entirely — profit equals exactly the performance fee that was never charged.

Existing holders are **not** diluted: per-share value before `= $602,250/1e19`, after
`= $603,020/1.0012785e19` — identical to 6 significant figures. The loss falls entirely on the
platform fee Safe (`0x12eb25bc…8be4`) and the vault owner.

#### Preconditions & capital

- **Reachable by anyone.** `deposit()` is `external payable nonReentrant whenVaultNotPaused` with no
  caller gate; the required state (a tracked V4/Infinity position with pending fees) is the protocol's
  normal operating state, produced by third-party swap flow in the pool — no victim action, no admin
  error, no ordering/mempool dependency.
- **Capital:** the dust floor + enough to make `liquidityToAdd ≥ 1` (~$1–$10), fully recovered on the
  same-transaction withdraw. Real cost ≈ gas.

#### Disproportionality

- **Gain** `= f × uncollected LP fees` on the vault's V4/Infinity positions, where `f ≥ 5%` on every
  chain today and rises to `min(95%, 5% + vaultOwnerFeeBasisPoint)`.
- **Cost** ≈ gas. Gain/cost ratio is unbounded, and the gain is **completely independent of the
  attacker's stake** — a 1-wei-scale position captures the same absolute amount as a whale's.
- Repeatable every fee-accrual cycle; run persistently it drives platform + owner fee capture on all
  V4/Infinity positions toward zero, a permanent revenue drain rather than a one-shot.
- **Honest bound:** it never touches principal and never dilutes other depositors, so it does not
  reach major-loss scale. The magnitude scales with vault size and fee income, not with attacker
  capital. Severity is therefore Medium, not High.

#### Measured live exposure

Only vaults holding a **Uniswap V4 or PancakeSwap Infinity** position are affected — V3-family
positions (Uniswap V3, PancakeSwap V3, SushiSwap V3, Aerodrome Slipstream) are not. Enumerating
`allVaults` and classifying every tracked position by whether its manager exposes
`poolManager()` / `clPoolManager()`:

| Chain | Vaults | With positions | **V4/Infinity vaults** |
|---|---|---|---|
| Ethereum | 4 | 0 | 0 |
| Polygon | 10 | 2 | **1** |
| Arbitrum | 3 | 1 | **1** |
| BSC | 27 | 3 | **1** |
| HyperEVM | 7 | 1 | 0 |
| Base | 41 | — | *not reachable from this environment* |

Current stealable amount on the three affected vaults (`f = 500 bps + vaultOwnerFeeBasisPoint`):

| Vault | TVL | `f` | Pending LP fees | **`f × owed` at risk now** |
|---|---|---|---|---|
| Polygon `0x8acbf2ba…ba51` (DAI/USDT0) | ≈ $740 | 20% | 0.0764 DAI + 0.0791 USDT0 ≈ $0.156 | **≈ $0.031** |
| Arbitrum `0x977fc8aa…de08` (cbBTC/WBTC) | ≈ $230 | 15% | ≈ 0.00000033 BTC ≈ $0.035 | **≈ $0.005** |
| BSC `0x5d2f20a8…8a03` (USDC/USDT) | ≈ $10 | 15% | ≈ 0.0000019 units ≈ $0.000002 | **≈ $0.0000003** |

**≈ $0.04 total, below the gas cost of executing it.** The bug is not economically live today; it is
a structural leak that becomes material as TVL and fee income grow. The steady-state exposure is
not the snapshot but the *rate*: run before each natural fee collection, it converts up to `f` × the
entire LP-fee revenue of every V4/Infinity position into attacker profit. At $1M TVL earning 20% APR
in fees with `f = 20%`, that is ≈ $40k/yr of platform + owner fee revenue.

Base (41 vaults, the largest population, and the only chain with a sampled vault above $2.5k) could
not be reached — see assumptions. Those figures are therefore a **lower bound over 51 of 92 vaults**.

#### Why existing protections fail

- **`SharedStrategyFeeConfig.performanceFeeConfig()` / `SharedStrategyFees.applyFees`** — the correct
  settlement helper exists and is used on every *other* fee-realizing path (`collectFees`,
  `_collectV4GeneratedFees`, `_decreaseV4Principal`, `SharedNfpmProportionalExit`). It is simply not
  called from `depositProportional`, because the authors did not model `INCREASE_LIQUIDITY` as a
  fee-realizing action.
- **`minShares`** is the depositor's own floor — it bounds shares from below, never from above.
- **`amount0Max`/`amount1Max`** passed into `INCREASE_LIQUIDITY` do not constrain the sweep: V4
  validates them against `liquidityDelta − feesAccrued` (principal only), by design.
- **`slippageBps` post-check** — the only guard that would have caught this actually *reverts*:
  `SharedV4StrategyLib.sol:126-134`
  ```solidity
  uint256 used0 = balance0Before - IERC20(token0).balanceOf(address(this));
  ```
  is checked arithmetic. When swept fees exceed the principal paid on a side, the vault's balance goes
  **up** and this panics (0x11); when they are smaller but non-trivial, `used0` collapses and the
  `used0 >= expected0·(1−bps)/10000` floor fails. So an honest depositor who follows the NatSpec
  advice and passes a conservative `slippageBps` gets an unexplained revert, while the attacker
  passing `slippageBps = 0` sails through. That asymmetry is a second, independent bug from the same
  root cause: **deposits with slippage protection are DoS'd on any V4/Infinity vault with pending fees.**

  The check passes only when `pendingFees ≤ principalAdded × slippageBps/10_000`, so it reverts on
  *small* deposits and *tight* slippage. This is live right now: on Polygon vault `0x8acbf2ba…ba51`
  (0.0764 DAI pending, 126.6 DAI position principal), a depositor passing `slippageBps = 100` (1%)
  must add ≥ 7.64 DAI of principal — ~6% of the whole position — or the deposit reverts; below
  ~0.076 DAI it fails as a raw panic (0x11) rather than a named error. Unlike the value leak, this
  effect needs no attacker and costs the protocol usability today.
- **`_computeSharesFromDelta`'s `min` across tokens** limits the attacker to
  `min_i(f·owed_i/B_i)` — it caps but does not remove the leak (and equals the full `f·owed` whenever
  fees accrue roughly in the position's own token ratio, the common case).

#### Fix

Settle fees before the liquidity add, exactly as the operator paths already do. In
`SharedV4StrategyLib.depositProportional` (and the Pancake twin), before building the
`INCREASE_LIQUIDITY` batch:

```solidity
_collectFees(posm, tokenId, SharedStrategyFeeConfig.performanceFeeConfig());
```

so the position's `owed` is realized *and* charged, leaving `feesAccrued == 0` for the subsequent
`INCREASE_LIQUIDITY`. Then `added_i == pulled_i` and I4/I3/I1 hold again.

Independently (and required either way, since a fee-sync collect can still leave a 1-wei surplus),
make the slippage measurement underflow-safe:

```solidity
uint256 bal0After = IERC20(token0).balanceOf(address(this));
uint256 used0 = balance0Before > bal0After ? balance0Before - bal0After : 0;
```

Note the pre-collect also fixes the natural ordering problem that `_depositProportionalToAllPositions`
sizes the top-up from `getPositionPrincipalAmounts` (principal only) while the POSM was silently
handing back fee tokens mid-call.

---

## 4. Coverage — considered and dismissed

| Candidate | Why dismissed |
|---|---|
| Share-price manipulation of the LP spot valuation during `deposit` (incl. via a reentrant ERC20 transfer hook) | Out of scope (spot manipulation); also `_computeSharesFromDelta`'s `min` makes a price rotation strictly loss-making for the depositor, and `minShares` guards it |
| ERC4626-style inflation / donation on first deposit | Deposits are proportional; `transferAmounts` round **up** (`mulDivRoundingUp`) and shares round **down** — both toward the vault |
| `INITIAL_SHARES` capture on a zero-supply vault that still holds value (acknowledged in-code) | Unreachable by an attacker: reaching `totalSupply == 0` requires burning every share, and that same `_withdraw` drains `idleBefore[i] + lpExitReturn` = the entire balance. Only reachable via donation to a dead vault or operator `recoverPosition` — user/admin error |
| Dust floor (`minTokenPrecision`) forcing overpayment on sub-threshold slices | Real value leak (~$1 per dust deposit at cbBTC's 1e3-wei floor) but the **depositor** overpays; an attacker cannot force it on anyone |
| Reentrancy via `withdraw`'s `unwrap` ETH callback / `deposit`'s excess-ETH refund | `deposit`/`withdraw`/`execute` share one `nonReentrant` guard; the ERC20 functions still reachable in the callback cannot move vault assets, and donating tokens mid-loop returns exactly what was donated |
| Cross-vault replay of `SharedSwapDataSignature` | Digest binds `block.chainid` + `vault`; `envelope.vault == expectedVault` checked; `consumedDigests` lives in per-vault storage (public-library delegatecall) |
| `execute` CALL swap path redirecting funds | Router whitelisted, calldata signed by a whitelisted signer, approval scoped to `amountIn` and reset, realized `tokenOut` delta checked ≥ signed `minAmountOut`, `tokenIn`/`tokenOut` must be distinct vault tokens |
| `CALL_WITH_POSITIONS` reaching `Withdrawable.sweepERC20`/`sweepERC721` on a strategy proxy | `_checkWithdrawPermission` requires `msg.sender == beacon.owner()`; and the four selectors the vault ever delegatecalls (`09c5eabe`, `2c67db8b`, `5690e167`, `43c9c469`) collide with none of `Withdrawable`'s (`ba2b9b16`, `9225a111`, `c9c14d75`, `cfd3c73d`) — computed, not assumed |
| Tracking a position the vault does not own / mispriced token pair | `SharedVaultPreviewLib.validatePositionAdd` enforces canonical `getPositionTokens` match, `isVaultToken` on both sides, and `ownerOf(tokenId) == address(this)`; `_addPosition` re-checks the NFPM whitelist |
| Untracking a live position to understate TVL | `verifyPositionExit` requires `getPositionAmounts == (0,0)` whenever the vault still holds the NFT |
| Automator `executeWithUserOrder` / `executeWithAgentAllowance` not binding `actions` to the signed order | Genuine trust escalation (one stale owner signature authorizes arbitrary future actions) but gated behind `OPERATOR_ROLE` — not attacker-reachable |
| Uninitialized `SharedConfigManager`/factory ⇒ whitelist-yourself-as-caller takeover of every vault on a chain | Probed live: `owner()` non-zero and config seeded on Ethereum/Polygon/Arbitrum/HyperEVM; Base confirmed from the initialize event log in `onchain-data/`. BSC/Base `eth_call` blocked by API tier — see assumptions |
| Re-initializing the shared `SharedVault` implementation and abusing its `execute` | Clones read their own storage, so the implementation's state is inert for them; post-Cancun `selfdestruct` cannot remove its code |
| `createVault(..., actions)` running `execute` while the **factory** is `vaultOwner` | The vault is brand new and holds only what the caller funded; targets are still whitelist-gated and swaps still signature-gated |
| Vault-name salt collision / front-running a victim's vault address | `keccak256(abi.encodePacked(name, msg.sender, "shared-1.0"))` — the fixed-width sender sits between two unambiguous fields, so equal digests force equal `(name, sender)` |
| Vault owner minting depositor funds into a **self-created pool** at an arbitrary price, then trading it out (100% drain) | Real capability — `params.fee`/`tickLower`/`tickUpper`/`amountAddMin*`/`minLiquidity` are all operator-chosen and no pool-legitimacy or price-sanity check exists — but it requires the attacker to be that vault's owner *and* for third parties to have chosen to deposit with them. That is the product's explicit trust boundary (a "Community Vault" manager), not an unprivileged-attacker path. Flagged as a design gap, not a finding: worth closing given how carefully the *swap* path is bounded |
| `gasFeeX64` skimming up to 30% of LP **principal** per operator op (`_decreasePrincipal`, `_takeInputGasFee`) | Recipient is `configManager.feeRecipient()` (governance Safe), never the caller — griefing with zero attacker gain |
| `SafeApprovalLib.safeApprove(..., 0)` swallowing reset failures ⇒ lingering allowances | Grantees are the whitelisted router (pulls only from `msg.sender`), the NFPM (pulls only inside its own `mint`/`increaseLiquidity`) and Permit2 (whose allowance mapping is separately zeroed and expires at `block.timestamp + 1`) |
| Self-referential vault (`tokens[i] == address(vault)`) — passes `initialize`, makes the vault's own shares count as backing | Reachable (address is deterministic, `decimals()` is `pure`) and it does break the backing identity, but it is self-inflicted on the attacker's own vault and monetizing it needs victims to buy the shares — no capital-independent extraction |
| `_minTokenAmt` overflow (`10 ** (decimals − 5)`) for tokens with ≳ 83 decimals | Bricks deposits on a self-created vault; DoS only |
| Withdraw fee-sync tolerance (`hasCollectableFeesForFailedCollect` uses non-wrapping compare while `_feeOwed` wraps) | Requires the fee-sync collect to revert, which requires a remove-liquidity hook — rejected at mint and at every tracking entry by `requireNoLiquidityHook{V4,CL}` |
| `_removePosition` swap-with-last vs. the withdraw loop's `p` advance | Correct: strategies only ever return a removal for their own `(nfpm, tokenId)`, `_addPosition` prevents duplicates, and `p` is held back exactly when a swap-in occurred |
| `_computeSharesFromDelta` skipping tokens with `requiredAmounts[i] == 0` | That set is exactly `{i : totalBalances[i] == 0}`; such tokens carry no backing, and `_buildTransferAmounts` forces `amounts[i] == 0` for them |
| `SharedV4SwapPipeline` intermediate ledger (out-of-bounds writes, stranded tokens, dest-token exemption) | Array sized `swaps.length + seeds`; an unseeded/unproduced `tokenIn` yields `tracked = 0` so only a no-op hop passes; final exact-zero check forces every non-dest intermediate back into pool currencies |
| Pancake vs. Uniswap V4 strategy-lib divergence (copy-paste bug) | Diffed line-by-line — structurally identical; Pancake additionally pins `poolKey.poolManager` to the POSM's own manager (F19), which Uniswap V4 does not need |

## 5. Assumptions & limitations

- **Verified, not assumed:** V4/Infinity `_increase` + `_close` semantics were read from the deployed,
  verified `PositionManager` (Ethereum `0xbD216513…ee9e`) and `CLPositionManager` (BSC
  `0x55f4c8ab…cC226`) — only interfaces are vendored in this repo. F-1 depends on that behaviour; if a
  chain runs a fork whose `INCREASE_LIQUIDITY` does *not* realize fees, F-1 does not apply there.
- **Fee parameters** were read live: `platformFeeBasisPoint = 500` on Ethereum/Polygon/Arbitrum/HyperEVM.
  Base's seeded config is taken from the `initialize` event log in `onchain-data/`. If any chain runs
  `platformFeeBasisPoint = 0` **and** every vault there has `vaultOwnerFeeBasisPoint = 0`, F-1's gain
  on that chain is zero.
- **Base was not reachable** from this environment: Etherscan's free tier refuses `eth_call` on chain
  8453 and every public Base RPC endpoint tried was blocked by the outbound proxy. Base holds 41 of
  the 92 vaults and the largest balances sampled in `MAPPING.md`, so the measured F-1 exposure table
  covers 51 of 92 vaults and is a lower bound. Re-running the enumeration against a Base RPC is the
  single highest-value follow-up.
- **Position classification** used `poolManager()` / `clPoolManager()` probes on each tracked
  position's manager to separate V4-family from V3-family. A V4-family manager that does not expose
  either getter would be misclassified as V3-family and its exposure under-counted.
- **The 4th whitelisted delegatecall target** (`0x724a00c8…c4F5` → impl `0x16BF4C53…5608`) is unverified
  and has no source in this repo (gap register §1). It is whitelisted for `DELEGATECALL` on **every**
  vault, i.e. it runs in vault storage. If it is another V4-family strategy, F-1 applies to it too; if
  it exposes anything beyond `ISharedStrategy`, that surface is untraced here. This is the single
  largest residual unknown.
- **Third-party DEX contracts** (V3 NFPMs, Slipstream, pool managers) were treated as behaving to spec;
  their source is not reproduced (gap register §8). Vault tokens were assumed canonical ERC20 where the
  live vaults use canonical assets; hostile-token behaviour was modelled explicitly against the vault
  code but not against the DEX contracts.
- **Not traced to completion:** `SharedVaultGateway` (referenced throughout the NatSpec as the
  user-facing zap/swap front end) is not part of this contract set and was not available; the
  gateway↔vault boundary is therefore unreviewed.
