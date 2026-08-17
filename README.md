# Krystal Community Vault — contract graph mapping

Defensive-security mapping of the `SharedVaultFactory` contract (Krystal Community Vault) surfaced via a DeFiLlama discovery lane: `0xeFDF2E686099bd2A8D6AF226652735503dEb74F1`, deployed identically across Ethereum, Polygon, Arbitrum One, BSC, Base and HyperEVM.

This is a mapping pass, not an audit — it resolves the full graph around the target (everything it depends on, everything that holds power over it, every proxy traced to running code, and live on-chain state) so a subsequent exploitability review has nothing left unlooked-at. No exploitability judgment is made here.

**Start here → [`MAPPING.md`](./MAPPING.md)** — the full report.
**Exploitability review → [`AUDIT.md`](./AUDIT.md)** — the follow-on pass that does make exploitability judgments.

## Contents

| Path | What it is |
|---|---|
| [`MAPPING.md`](./MAPPING.md) | The full resolved graph: target, downstream dependencies, upstream authorities, live state, genuine-surroundings checks, and a ranked gap register |
| [`AUDIT.md`](./AUDIT.md) | Exploitability audit: findings, the complete entry-point enumeration, the state-dependency/composition map, a configuration review, and an explicit statement of the off-chain boundary |
| [`sources/`](./sources) | Complete verified Solidity source for every Krystal/Kyber-authored contract in the graph, pulled directly from the block explorer and organized one folder per contract (each folder is a self-contained compiler input — original import paths preserved) |
| [`onchain-data/`](./onchain-data) | Raw supporting evidence: live-state snapshots, whitelist event logs, chain-presence probes, identity checks |

## Source tree index

| Folder | Contract | Role |
|---|---|---|
| `01-target-shared-vault-factory` | `SharedVaultFactory` | the target |
| `02-shared-vault-implementation` | `SharedVault` | logic behind every vault clone |
| `03-shared-config-manager` | `SharedConfigManager` | whitelist / fee / pause authority |
| `04-shared-vault-automator` | `SharedVaultAutomator` | whitelisted keeper caller |
| `05-strategy-proxy-and-beacon` | `SharedStrategyProxy` + `SharedStrategyBeacon` | upgradeable strategy dispatch |
| `06-strategy-impl-v3` | `SharedV3Strategy` | Uniswap-V3-style LP strategy |
| `07-strategy-impl-v4` | `SharedV4Strategy` | Uniswap V4 LP strategy |
| `08-strategy-impl-pancake-v4` | `SharedPancakeV4Strategy` | PancakeSwap Infinity LP strategy |
| `09-strategy-impl-unverified` | *(unverified)* | bytecode only — see gap register §1 in `MAPPING.md` |
| `10-swap-router-proxy` | `SmartWalletProxy` | swap-router proxy |
| `11-swap-router-implementation` | `SmartWalletImplementation` | swap-router logic |

Third-party DEX contracts referenced by the graph (Uniswap V3/V4, PancakeSwap V3/Infinity, SushiSwap V3, Aerodrome Slipstream) were verified by live identity check (`factory()` / `name()`) but their source is not reproduced here — see `MAPPING.md` §2.4 and gap register §8 for that scoping decision.

## Method

All addresses, roles, balances and whitelist state were read directly from each chain (Etherscan V2 unified API + public RPC `eth_call` / `eth_getLogs` / `eth_getCode`) during this pass, not taken from documentation. Source code was pulled from block-explorer verification records and cross-checked against Krystal's public GitHub repository (`KrystalDeFi/krystal-vault-contracts-v2`).
