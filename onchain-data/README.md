# Raw on-chain evidence

Supporting data pulled live during the mapping pass — referenced from `../MAPPING.md`.

| File | Contents |
|---|---|
| `factory_live_state.json` | `owner()`, `paused()`, `configManager()`, `vaultImplementation()`, `weth()`, `allVaultsLength()` read live from the factory on all 6 chains |
| `whitelist-seed-events-base.json` | The 7 raw event logs emitted in `SharedConfigManager.initialize()` on Base (block 47,450,856) — `OwnershipTransferred`, `WhitelistTargetsUpdated`, `WhitelistCallersUpdated`, `WhitelistNfpmsUpdated`, `WhitelistSwapRoutersUpdated`, `WhitelistSignersUpdated`, `Initialized`. A full log sweep from this block to the current chain tip found no further whitelist-changing events. |
| `whitelisted_addrs_identity.csv` | Contract-name lookup for every address whitelisted on Base ConfigManager (strategy proxies, NFPMs, caller, router) |
| `chain-bytecode-probe.csv` | Result of probing ~25 EVM chains for bytecode at the target factory address, distinguishing genuine hits from Etherscan free-tier error text |
