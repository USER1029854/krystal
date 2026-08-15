# 4th strategy implementation — UNVERIFIED

- Address: `0x16BF4C53Fa55149f5A36B9795c96D849AFda5608` (Base mainnet, chainid 8453)
- Reached via: `SharedStrategyProxy` `0x724a00c87A7949E78B54524bb8b8865Da0dcc4F5` → beacon `0x3C4e4A38f52205728DCd5C24eCdF99734e22eea7` → `implementation()`
- Bytecode size: 20,158 bytes (`bytecode.hex` in this folder — the only artifact available; Etherscan returns `"Contract source code not verified"` for this address)
- Whitelist status: `SharedConfigManager.isWhitelistedTarget(...) == true` as of this mapping pass — a **live, currently-reachable DELEGATECALL target** from every `SharedVault.execute()` call on Base.

## Why this is presumed to be `SharedAerodromeStrategy`

Not confirmed from source — inferred only from two independent, weaker signals:

1. `ISharedStrategy.sol` (see `../02-shared-vault-implementation/`) names the sibling shared strategies in its NatSpec as `SharedV3Strategy` and `SharedAerodromeStrategy`, alongside `SharedV4Strategy` / `SharedPancakeV4Strategy` — all four of which are accounted for elsewhere in this graph except this one.
2. This is the only one of the four whitelisted strategy proxies without a verified implementation, and the whitelisted NFPM set includes three separate "Slipstream Position NFT v1" (Aerodrome) position managers with no other strategy proxy pairing with them.

Treat this identification as a plausible hypothesis for triage purposes only, **not** as a substitute for reviewing the actual bytecode or obtaining verified source before forming any conclusion about what this contract does.
