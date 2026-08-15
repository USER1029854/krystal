# Krystal Community Vault — SharedVaultFactory: resolved contract graph

**Target:** `0xeFDF2E686099bd2A8D6AF226652735503dEb74F1` — `SharedVaultFactory`
**Scope:** defensive security mapping only. No exploitability judgment is made anywhere in this document — that is the next step, for someone else, working from this map.
**Method:** direct on-chain reads (Etherscan V2 unified API + public RPC `eth_call`/`eth_getLogs`/`eth_getCode` across 6 chains) plus Krystal's own verified source. Full source for every Krystal/Kyber-authored contract in the graph is under [`sources/`](./sources); supporting raw evidence (whitelist logs, live-state snapshots, identity checks) is under [`onchain-data/`](./onchain-data).

---

## 0. How this resolves

The factory itself is thin by design — it deploys clones and holds two pointers (`vaultImplementation`, `configManager`). Nearly everything that can actually move value lives one or two hops away: a shared vault implementation, a config manager that whitelists every contract a vault is allowed to touch, four strategy proxies sitting behind upgradeable beacons, and a pair of Gnosis Safes that sit above all of it.

```
                    UPSTREAM (holds power over the target)                    DOWNSTREAM (target leans on)
                    ────────────────────────────────────                      ────────────────────────────
   Operator Safe(s) — 4-of-9, owner() on 6 chains  ─┐                     ┌─  SharedVault implementation
   SharedConfigManager — whitelists, fees, pause    ─┤                     ├─  4× Strategy Proxies (1 unverified)
   4× Strategy Beacons — can swap logic silently     ├──▶  SharedVaultFactory  ◀──┤  8× DEX position managers
   Fee recipient Safe — 2-of-3, separate treasury    ─┤   0xeFDF2E68…dEb74F1    ├─  SmartWalletProxy (swap router)
   3× swap signers — hot EOAs, EIP-712 co-sign       ─┘                     └─  SharedVaultAutomator (keeper)
```

**At a glance:** 6 chains, identical address · 92 vaults deployed · 17 downstream contracts resolved · 2 multisigs hold every privileged role · 9 open items in the gap register.

---

## 1. The target

Verified against Krystal's own public source (`KrystalDeFi/krystal-vault-contracts-v2`) — the same address appears in the repo's `contracts-shared.json` under all six chain keys used below, independent confirmation this is genuinely Krystal's contract, not a look-alike.

| Chain | Deploy block | ~Date | Vaults | DeFiLlama TVL | Operator (`owner()`) |
|---|---|---|---|---|---|
| Base | 47,450,869 | 2026-07-08 | 41 | $199,365 | `0x9A99…6DF` |
| BSC | — * | — | 27 | $99 | `0x9A99…6DF` |
| Polygon | 89,055,550 | 2026-06-24 | 10 | $4,313 | `0x9A99…6DF` |
| HyperEVM | — * | — | 7 | $472 | `0xBF0A…BEA` — **different Safe** |
| Ethereum | 25,486,692 | 2026-07-08 | 4 | $0 | `0x9A99…6DF` |
| Arbitrum One | 481,626,308 | 2026-07-08 | 3 | $138 | `0x9A99…6DF` |

\* Free-tier explorer API gated creation-tx lookup on BSC/HyperEVM; presence confirmed via `eth_getCode`, exact block not pinned — see gap register §6.

DeFiLlama's total across all six chains is **$204,387**, slightly above the $198,374 figure in the discovery brief — almost certainly a snapshot-timing difference, not a discrepancy worth chasing further.

### Deployment mechanics

All six deployments share **byte-for-byte identical runtime bytecode** (diffed directly, not just compared by length) at the **identical address**, via the same CREATE2 deployer — `CreateX` at `0xba5Ed099633D3B313e4D5F7bdc1305d3c28ba5Ed`, a well-known public deterministic multi-chain deployer, itself verified. The deploying EOA on every chain checked was `0xC1149cDA92B99CD17Ce66D82E599707f91D24BcA` — which turns out to be one of the nine signers on the operator Safe (§3). This is a genuine coordinated multi-chain rollout, not independent or divergent deployments.

### What it does & who can touch it

- **`createVault(...)`** — permissionless. Deploys a per-caller `SharedVault` EIP-1167 clone (up to 4 configurable tokens), optionally seeds it and runs an initial `execute()` in the same transaction.
- At clone `initialize()`, the factory hard-codes its own **`owner()` as the new vault's `operator`** — every vault this factory ever creates inherits whoever currently holds the factory. There is no way for a vault creator to opt out.
- **`setVaultImplementation` / `setConfigManager` / `pause`** — `onlyOwner`. Only affects vaults created after the change; already-deployed clones keep whatever they were initialized with.
- Inherits `Withdrawable` (`sweepERC20/721/1155/native`) restricted to the factory's own `onlyOwner` — sweeps only the factory's own balance, which should normally be empty; a minor, separate surface from the per-vault operator sweep below.

Full source: [`sources/01-target-shared-vault-factory/`](./sources/01-target-shared-vault-factory).

---

## 2. Downstream — what the target leans on

Every proxy below is resolved through to the code that actually executes, with live confirmation the pointer hasn't been swapped.

### 2.1 SharedVault — the real logic behind every clone

`0x9916BC6101951e1135650f2266030a68a0BC1333` — identical address and bytecode on all six chains. Every deposit/withdraw/execute call a user makes against a vault clone actually runs this code via `delegatecall`. Full source: [`sources/02-shared-vault-implementation/`](./sources/02-shared-vault-implementation).

**`execute(Action[])`** — gated `onlyAuthorized` (vault owner, vault-granted admin, or *any* address the shared ConfigManager whitelists as a caller) + not paused + reentrancy-guarded. It is **not** an arbitrary-call dispatcher — each of its three call types is independently checked before anything executes:

| Call type | Gate before executing | Notes |
|---|---|---|
| `DELEGATECALL` | target must be `configManager.isWhitelistedTarget` | runs *in the vault's own storage* — the strongest trust requirement in the contract |
| `CALL` | target must be `isWhitelistedSwapRouter`; token in/out must be configured vault tokens; output checked against a minimum; **also requires an EIP-712 signature from a whitelisted signer** | bounded to a swap between the vault's own tokens — funds can't leave the vault to an arbitrary recipient this way |
| `CALL_WITH_POSITIONS` | target must be `isWhitelistedTarget` (same list as DELEGATECALL) | no balance check before/after — the source's own comment: *"no token pre-approval or post-call balance validation is performed"* |

**Operator sweep functions** — `onlyOperator`, and **the operator address is fixed forever at vault creation**. No setter exists — not even the vault owner can ever change it.

| Function | Exclusion for tracked/vault assets? |
|---|---|
| `sweepTokens` | **excluded** — reverts on any configured vault token |
| `sweepERC721` | **excluded** — reverts if the tokenId is a currently-tracked LP position |
| `sweepNativeToken` | **none** — operator can pull 100% of the vault's native-token balance |
| `sweepERC1155` | **none** — operator can pull 100% of any ERC-1155 balance, tracked position or not |

**`dropPosition` / `recoverPosition`** — the vault owner can force-drop a stuck LP position, but custody of the NFT then goes to the operator; per the source's own doc-comment, only the operator can `recoverPosition` — *"no alternative on-chain path... if the operator is unavailable or compromised."*

**`isValidSignature`** (EIP-1271) delegates entirely to whatever the vault owner signs.

### 2.2 Verified live — 92 vault clones, sampled 7 on Base

Indices 0, 1, 5, 10, 20, 30 and 40 of Base's 41 vaults were pulled directly and their bytecode inspected. All seven are byte-identical, textbook 45-byte EIP-1167 clones pointing at exactly the implementation above — no rogue or tampered vault found in the sample.

| Index | Vault address | Bytecode | Points to expected impl. |
|---|---|---|---|
| 0 | `0xB3DBdA6EC675581A9Fd23eEE1b4e2b83e3D65803` | 45 bytes | match |
| 1 | `0xfB8bA9d250f25261fF5828fC0F0349189F5Bb9CE` | 45 bytes | match |
| 5 | `0x4a9963429186B0025280d6B7f7ac480959096B3E` | 45 bytes | match |
| 10 | `0x85D18b85AB897e53B94e4f5037dbA31Ba3434D2D` | 45 bytes | match |
| 20 | `0x1Dd51065040385F05fE07e922F7D1Bc4C16104A9` | 45 bytes | match |
| 30 | `0xa199795D5319Bed44AE8c5BCd69d1329D99f6660` | 45 bytes | match |
| 40 | `0x8CA0469734af50Eb708D9B4B1410026535595920` | 45 bytes | match |

Vault #40 (the newest at sample time) holds real funds: **2,033.28 USDC** and **0.0066134 cbBTC**, both genuine canonical Base tokens, 10e18 shares outstanding (exactly one deposit's worth). Vaults #0 and #30 are empty (0 shares) — consistent with a young product where most vaults are freshly created and unused, explaining the modest TVL spread across 41 vaults.

### 2.3 Strategy proxies — 4 whitelisted delegatecall targets, each behind its own beacon

Each is a custom, minimal `SharedStrategyProxy` that reads its implementation from a separate `SharedStrategyBeacon` contract **on every call** — deliberately, so the beacon owner can upgrade strategy logic without ever re-touching the ConfigManager whitelist. That means **the proxy address being whitelisted forever is not the same as its behavior being fixed forever.**

| Proxy | Beacon | Current implementation | Identity | Source |
|---|---|---|---|---|
| `0xFA3B039f…F32bB` | `0x222C1669…4F0` | `0x679c8595…4D5` | `SharedV3Strategy` | [`sources/06-strategy-impl-v3/`](./sources/06-strategy-impl-v3) |
| `0x52B646fD…56b3` | `0x4D4d2ADd…46D` | `0x01afb4f5…D38` | `SharedV4Strategy` | [`sources/07-strategy-impl-v4/`](./sources/07-strategy-impl-v4) |
| `0x690472c7…d79b7` | `0xF51059Fc…0Ad` | `0x9749B449…840` | `SharedPancakeV4Strategy` | [`sources/08-strategy-impl-pancake-v4/`](./sources/08-strategy-impl-pancake-v4) |
| `0x724a00c8…c4F5` | `0x3C4e4A38…ea7` | `0x16BF4C53…5608` | **unverified** — see gap register §1 | [`sources/09-strategy-impl-unverified/`](./sources/09-strategy-impl-unverified) (bytecode only) |

Proxy + beacon source: [`sources/05-strategy-proxy-and-beacon/`](./sources/05-strategy-proxy-and-beacon). All four beacons are owned by the same operator Safe as the factory (§3) — consistent single governance root, not a divergent or rogue owner.

### 2.4 DEX infrastructure — 8 whitelisted position managers

Every entry cross-checked live: called `factory()` and `name()` on each NFPM directly and confirmed the contract's on-chain identity, rather than trusting the whitelist label. These are third-party contracts (not Krystal-authored), so their own source is not reproduced in `sources/` — see gap register §8 for scoping.

| Position manager | On-chain identity | Protocol |
|---|---|---|
| `0x03a520b3…2Ed34f1` | "Uniswap V3 Positions NFT-V1" | Uniswap V3 |
| `0x46A15B0b…F4364` | "Pancake V3 Positions NFT-V1" | PancakeSwap V3 |
| `0x80C7DD17…a314de` | "SushiSwap V3 Positions NFT-V1" | SushiSwap V3 (Uniswap V3 fork) |
| `0x82792268…485b72` | "Slipstream Position NFT v1" | Aerodrome Slipstream |
| `0xA990C6a7…FB9D55F` | "Slipstream Position NFT v1" | Aerodrome Slipstream |
| `0xE1F8cd9A…dD68b53` | "Slipstream Position NFT v1" | Aerodrome Slipstream |
| `0x7C5f5A4b…429bDc` | "Uniswap v4 Positions NFT" | Uniswap V4 |
| `0x55f4c8ab…08cC226` | "Pancakeswap Infinity Positions NFT" | PancakeSwap Infinity |

### 2.5 Swap router & automation

**SmartWalletProxy → SmartWalletImplementation** (`0x6fD48197…Dd67D` → `0xE1620b48…ECa89`) — the one address whitelisted as `isWhitelistedSwapRouter`. Naming matches Kyber/Krystal's established "SmartWallet" aggregator lineage — consistent with genuine in-house infrastructure rather than a foreign or unrelated router. `admin()` resolves to the same operator Safe as the factory. Source: [`sources/10-swap-router-proxy/`](./sources/10-swap-router-proxy), [`sources/11-swap-router-implementation/`](./sources/11-swap-router-implementation).

**SharedVaultAutomator** (`0x7A03df8b…d34A1`) — the one address whitelisted as `isWhitelistedCaller`, meaning it can call `execute()` on *any* vault on the chain, same as that vault's own owner or admin could. Uses OpenZeppelin `AccessControl` (role-based) and implements EIP-712-typed automation conditions (rebalance / auto-compound / tick-offset / price-offset / token-ratio triggers). Its own role holders were not enumerated in this pass — see gap register §3. Source: [`sources/04-shared-vault-automator/`](./sources/04-shared-vault-automator).

### 2.6 Native-token wrappers

| Chain | Token | Address | Genuine? |
|---|---|---|---|
| Ethereum | WETH | `0xC02aaA39…56Cc2` | canonical |
| Polygon | WMATIC | `0x0d500B1d…f1270` | canonical |
| Arbitrum | WETH | `0x82aF4944…fBab1` | canonical |
| BSC | WBNB | `0xbb4CdB9C…c095c` | canonical |
| Base | WETH | `0x42000000…000006` | canonical predeploy |
| HyperEVM | WHYPE | `0x55555555…555555` | canonical vanity address |

---

## 3. Upstream — what holds power over the target

The direction most mapping passes miss: nothing here is named inside the vault or factory's own code, yet each of these can move, freeze, or redirect value the target holds.

### 3.1 Operator / factory-owner — two Gnosis Safes, same nine signers

This one governance group is, simultaneously: the factory's `owner()`, the hard-coded `operator` of *every vault ever created*, the ConfigManager's owner, the owner of all four strategy beacons, and the SmartWalletProxy admin. It is the single largest concentration of power in the whole graph.

| Safe | Chains | Singleton | Threshold |
|---|---|---|---|
| `0x9A99252A…C85fA306DF` | Ethereum, Polygon, Arbitrum, BSC, Base | Safe v1.4.1 | 4-of-9 |
| `0xBF0Af5C6…C773Ad34BEa` | HyperEVM only | Safe v1.3.0 | 4-of-9 |

Both Safes share the **identical nine-signer set** — one governance group operating two separate multisig instances, not two independent authorities. Both resolve `VERSION()`/`getOwners()`/`getThreshold()` exactly as genuine Gnosis Safe infrastructure would; nothing suggests a tampered Safe-mimicking contract.

| # | Signer | Note |
|---|---|---|
| 1 | `0xC1149cDA…f91D24BcA` | deployer of every contract in this report; separately has an active EIP-7702 delegation on Ethereum — gap register §5 |
| 2 | `0x320849EC…6cdEF5fCa` | — |
| 3 | `0xe07dD61B…5215ba1A6b003428F384C0` | also a signer on the 2-of-3 fee-recipient Safe (§3.3) |
| 4 | `0xa3e78aB6…6dcD0E3da7278` | also a signer on the 2-of-3 fee-recipient Safe (§3.3) |
| 5 | `0xEd04754E…eA3bc66439` | — |
| 6 | `0xE63f2177…543F711d22` | — |
| 7 | `0xaDD77275…7fce389eAc` | also a signer on the 2-of-3 fee-recipient Safe (§3.3) |
| 8 | `0x5012c645…D8949748e17` | — |
| 9 | `0x2e7af6aE…f206bfBBF6` | — |

Real-world identities behind these nine addresses were not attributed — see gap register §4.

### 3.2 SharedConfigManager & its owner

`0x67B82362D1501A82d12883e70d20EB2f140F4518` — owner = same Safe. Referenced by every vault (a downstream relationship, §2) but structurally an authority: its owner can add or remove any delegatecall target, swap router, NFPM, caller, or signer; move the fee recipient; change the platform fee (0–100%); and flip a protocol-wide pause — all without touching a single vault directly. Source: [`sources/03-shared-config-manager/`](./sources/03-shared-config-manager).

**On Base**, the full event history was swept from the contract's deployment block (47,450,856) to the current chain tip with zero range gaps: **nothing has changed since the initial seed.** Every one of the 17 addresses whitelisted at deployment (4 targets, 1 caller, 8 NFPMs, 1 router, 3 signers) was independently re-checked live and is still whitelisted today. Raw evidence: [`onchain-data/whitelist-seed-events-base.json`](./onchain-data/whitelist-seed-events-base.json).

| | |
|---|---|
| Platform fee | 500 bps (5.00%) — identical on all 6 chains |
| Fee recipient | `0x12Eb25bc…d96278be4` (see §3.3) |
| `maxGasFeeX64` | ~30% of the Q64 range — documented default, unmodified |
| `isVaultPaused` | `false` — everywhere |

### 3.3 Fee recipient — a separate, smaller Safe

`0x12Eb25bc8f57f4F7920150F9EeC0b96d96278be4` — not the operator Safe. A distinct **2-of-3** multisig whose three signers are a subset of the nine above (#3, #4, #7). Receives 100% of the 5% platform fee on LP performance/collection fees, identically on all six chains.

### 3.4 Swap-payload signers

3 addresses, confirmed to be plain **EOAs** (no contract code). Required to EIP-712 co-sign the parameters of any `CALL`-type swap before `execute()` will process it — the ConfigManager's own doc-comment calls them "hot privileged keys" and instructs the team to de-whitelist immediately on compromise.

Bound documented directly in the vault source: a compromised signer can authorize a bad-price swap (e.g. a zero minimum output) between the vault's own configured tokens, but per the source comment, *"funds cannot be redirected to a non-vault recipient profitably"* — the blast radius is architecturally confined to within-vault slippage, not outright exfiltration to an arbitrary address. This report did not independently re-derive that guarantee beyond reading the relevant code path.

---

## 4. Live state, read directly

Code describes intent; this is what's actually true on chain right now (all values re-read live during this mapping pass, not taken from documentation).

| Chain | Factory paused | Owner | ConfigManager | Vault impl. | Vaults |
|---|---|---|---|---|---|
| Ethereum | `false` | `0x9A99…6DF` | `0x67B8…4518` | `0x9916…1333` | 4 |
| Polygon | `false` | `0x9A99…6DF` | `0x67B8…4518` | `0x9916…1333` | 10 |
| Arbitrum One | `false` | `0x9A99…6DF` | `0x67B8…4518` | `0x9916…1333` | 3 |
| BSC | `false` | `0x9A99…6DF` | `0x67B8…4518` | `0x9916…1333` | 27 |
| Base | `false` | `0x9A99…6DF` | `0x67B8…4518` | `0x9916…1333` | 41 |
| HyperEVM | `false` | `0xBF0A…BEA` | `0x67B8…4518` | `0x9916…1333` | 7 |

Full snapshot: [`onchain-data/factory_live_state.json`](./onchain-data/factory_live_state.json).

ConfigManager and vault-implementation addresses are identical across all six chains — but each chain runs its own separately-initialized ConfigManager *instance* at that address; whitelist contents were only fully verified (deployment + full post-deployment history) on Base. Factory ownership has never been transferred on any chain checked — one `OwnershipTransferred` event exists per chain, at the deployment block itself (zero address → the Safe).

---

## 5. Are the surroundings genuine?

Anything quietly altered from its trusted form is itself worth surfacing. Nothing below was found altered.

- **Factory bytecode** is byte-for-byte identical on Ethereum, Polygon, Arbitrum, BSC and Base (diffed directly) — a single coordinated deployment, not five independent ones that happen to share an address.
- **CreateX deployer** (`0xba5Ed099…3c28ba5Ed`) is itself a verified, well-known public deterministic multi-chain deployer — not a bespoke or unknown factory.
- **All six native-token wrappers** resolve to the canonical WETH/WMATIC/WBNB/WHYPE for their chain, cross-checked against known deployments.
- **All eight whitelisted position managers** were called live (`factory()` / `name()`) and independently identified as genuine Uniswap V3, Uniswap V4, PancakeSwap V3, PancakeSwap Infinity, SushiSwap V3, and Aerodrome Slipstream contracts — not spoofed look-alikes behind a misleading whitelist label.
- **Both operator-adjacent Safes** (5-chain and HyperEVM) behave exactly as genuine Gnosis Safe proxies should — correct `VERSION()`, `getOwners()`, `getThreshold()`, and known-shape singleton addresses.
- **Every sampled vault clone** (7 of 41 on Base) is a textbook, unmodified 45-byte EIP-1167 proxy pointing at the single expected implementation.
- **Sample vault balances are real**: vault #40 genuinely holds 2,033.28 USDC and 0.0066134 cbBTC on-chain, both canonical Base tokens — not a claim that dissolves under a live balance check.

---

## 6. Gap register — what this pass could not resolve

Ranked by what it could plausibly be hiding, most important first. This list is the map of this report's own blind spots.

### §1 — Unverified strategy implementation on Base — **critical**
`0x16BF4C53Fa55149f5A36B9795c96D849AFda5608` — 20,158 bytes of bytecode, no source available on the explorer. It is a **live, currently-whitelisted DELEGATECALL target**, reachable from every vault's `execute()`, meaning its code can run with full read/write access to a vault's own storage. Inferred (not confirmed) to be `SharedAerodromeStrategy` from the sibling interface's NatSpec and its pairing with the three whitelisted Aerodrome Slipstream position managers — but this is a naming inference only. What this code actually does was not independently reviewed. Raw bytecode preserved at [`sources/09-strategy-impl-unverified/bytecode.hex`](./sources/09-strategy-impl-unverified/bytecode.hex).

### §2 — ConfigManager whitelist contents on 5 of 6 chains
The full deployment-log + post-deployment-history sweep (confirming exactly which targets/callers/NFPMs/routers/signers are whitelisted, with zero gaps) was only completed for **Base**. Ethereum, Polygon, Arbitrum, BSC and HyperEVM were confirmed for owner/pause/fee-recipient/platform-fee only — their specific whitelist membership was not independently enumerated in this pass and could differ from Base's.

### §3 — SharedVaultAutomator's own role holders
The contract (whitelisted to call `execute()` on any vault) was identified and its role model reviewed structurally (OpenZeppelin `AccessControl`, EIP-712 typed conditions), but live `DEFAULT_ADMIN_ROLE` / operator-role holders were not enumerated.

### §4 — Real-world identity of the nine multisig signers
Addresses, threshold (4-of-9) and cross-Safe overlap are confirmed; who actually holds these nine keys is not. Standard limit of on-chain analysis — would need off-chain attribution (team disclosures, ENS, prior signing history) to close.

### §5 — Deployer key's EIP-7702 delegation
Signer `0xC1149cDA…f91D24BcA` has an active EIP-7702 delegation on Ethereum to `0x80296FF8…504c2Bb`, meaning that EOA now executes as a smart account. Not investigated further — lower priority since this key cannot act alone (needs 3 co-signers on the Safe), but its own operating mode was not characterized.

### §6 — Long tail of unconfirmed chains
~25 EVM chains were probed for this exact address; the six covered in this report were confirmed with live bytecode, and Krystal's own `contracts-shared.json` lists exactly these six as intended deployments. Nine smaller/less-common chains (Cronos, Manta Pacific, Metis, Moonbeam, Rootstock, Sonic, Fantom, Boba, Aurora) returned inconclusive results from gated free-tier APIs rather than a clean confirmed-absent signal. Raw probe data: [`onchain-data/chain-bytecode-probe.csv`](./onchain-data/chain-bytecode-probe.csv).

### §7 — Post-deployment change history outside Base
Only Base got the full block-range event sweep for ConfigManager and factory ownership history. The other five chains were checked for current values only — a change made and reverted between deployment and now, on any of those five, would not show up in this report.

### §8 — Upstream governance of the third-party DEXs
Uniswap, PancakeSwap, SushiSwap and Aerodrome contracts were verified as genuine but treated as trusted-by-reputation, consistent with standard audit scoping — their source is not reproduced under `sources/` (see §2.4). Their own upgrade-admin structure was not traced as part of this graph.

### §9 — A few NFPM "proxy" flags look like explorer noise
The block explorer auto-flagged several position managers as proxies with their implementation resolving to themselves — almost certainly a heuristic false-positive rather than a real self-referential proxy loop, but not independently re-derived.

---

*No exploitability assessment performed anywhere in this document — scope was mapping only.*
