# ASH Burn — Verification (Do Not Mint)

Read-only on-chain verification of the ASH Burn mint. The site's claims
were checked against the contracts, and the verdict was: **do not mint**.

## What is here

- `AshMint.sol`, `AshToken.sol`, `IAgentIdReader.sol`, `IPancakeRouter02.sol`
  — contract sources (Sourcify-verified)
- `mint-sourcify.json`, `token-sourcify.json` — Sourcify metadata
- `read_chain.py` — read-only chain reads used for the verification

## Findings (2026-11-06)

- The site's "7,585 sold / 22.76 BNB" figures are hardcoded fake constants.
- No on-chain refund exists.
- Both contracts' ownership is renounced, so the promised
  double-compensation airdrop cannot run (`airdrop()` is owner-only).
- Expected outcome at open: ~93% loss.

This repo is a record of the check. Nothing here mints, buys or spends.
