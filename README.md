# TimeLockMerkleDropH06

Contracts-only Sepolia deliverable for cee.wtf Secret Santa (#simsanta), **Hour 06 — Quarter Turn (90°): The Hex Clock Counts in Base Six**.

This is a non-token, time-locked Merkle claim recorder. A successful claim records the transaction caller, supplied leaf, and timestamp and emits `DropClaimed`. It neither distributes assets nor creates a token. There are no fees, pausing, upgrade paths, initializers, or external protocol dependencies.

## Deployment parameters

| Parameter | Baked-in value |
| --- | --- |
| Network | Sepolia, chain ID `11155111` |
| Application | `src/TimeLockMerkleDropH06.sol:TimeLockMerkleDropH06` |
| Constructor arguments | None (`[]`); nonpayable deployment with zero ETH |
| Solidity | Exactly `0.8.24` |
| Symbol | `TLMD06` |
| Total supply | Always `0` |
| Drop hour | `6` |
| Unlock (inclusive) | `1798671600` — 2026-12-30 23:00:00 UTC |
| Expiry (exclusive for claims) | `1798758000` — 2026-12-31 23:00:00 UTC |
| Validity | Exactly `86400` seconds |
| Merkle root | `0x1f4833418ccffecb04d8b2f5f5dece51f13f848687350ad21388c673362c11bb` |
| Fixed owner | `0x293a101C65A367263141E0F354f1c6fCD190CEf3` |

The owner is the supplied launch owner, fixed in code, independent of the deployer or factory. Its only privilege is `sweepAfterExpiry`. There is no ownership transfer or renunciation function. The constructor has no time checks or external calls and can deploy before, during, or after the window. Late deployment does not extend or reopen the window. The intended network is a deployment parameter; the contract does not reject other chain IDs.

The separate deployment service launches the single application from its compiled creation bytecode. This project does not broadcast a transaction or provide a deployed address or launch manifest. Build settings target Shanghai, enable the optimizer with 200 runs, and omit the metadata bytecode hash. All called library functions are internal; no library linking or separate library deployment is needed.

## Claim interface and assumptions

`claim(uint256 index, bytes32 leaf, bytes32[] proof)` is nonpayable and permissionless. Revert checks occur in this order:

1. `NotYetUnlocked()` before unlock.
2. `DropExpired()` at or after expiry.
3. `AlreadyClaimed()` for a previously consumed index.
4. `InvalidProof()` if `proof` is empty, or if OpenZeppelin `MerkleProof.verify(proof, MERKLE_ROOT, leaf)` is false.

Successful claims set one bit in a 256-index bitmap word, persist the record, and emit:

```solidity
DropClaimed(uint8 indexed dropHour, uint256 indexed index,
            address indexed claimant, bytes32 leaf, uint64 claimedAt)
```

`isClaimed(index)` and `claimRecord(index)` remain available permanently. The latter returns `(claimant, leaf, claimedAt)` in that order; an unclaimed record returns default empty values. `isWindowOpen()` uses the exact inclusive/exclusive bounds above. `verifyLeaf` is the raw OpenZeppelin `MerkleProof.verify(proof, MERKLE_ROOT, leaf)` regardless of time or claim status; it is not a claimability check (see the empty-proof rule below). `symbol()` and `totalSupply()` are compatibility views only; there are no ERC-20 transfers, approvals, balances, or minting functions.

### Empty proofs are refused: the tree must have at least two leaves

OpenZeppelin's verifier returns the leaf unchanged for a zero-length proof, so `verify([], MERKLE_ROOT, MERKLE_ROOT)` is true. `MERKLE_ROOT` is a public constant, so accepting that pair would let any address consume any index with no tree data at all. `claim` therefore reverts `InvalidProof()` for every zero-length proof, whatever the leaf. `verifyLeaf(MERKLE_ROOT, [])` still returns `true`, because that view is specified as the unmodified OpenZeppelin call; integrators must not read it as "claimable".

**Assumption the organizer must confirm before the window opens:** the tree behind `MERKLE_ROOT` has at least two leaves, so every genuine proof has at least one element. If the root were a single-leaf tree (the root is itself the only leaf), the only proof of that leaf is the empty one and nothing could ever be claimed on this contract. The root, the dates and this rule are immutable; a wrong root needs a new deployment.

### Leaves are opaque: what the contract does not bind

**The specified API treats leaves as opaque.** `claim(uint256 index, bytes32 leaf, bytes32[] proof)` receives a finished leaf hash. The contract does not derive the leaf from the caller or the index, enforce a leaf schema, limit indices, or enforce uniqueness per leaf or wallet. Consequently:

- A valid `(leaf, proof)` pair can be recorded at any number of unused indices, by any caller who has it.
- Whoever sends a valid pair first for an index becomes its permanent recorded claimant; calldata copied from a pending transaction works for the copier.
- An interior node of the tree, submitted as `leaf` with the remaining siblings of a published proof, verifies exactly like a leaf. Without a leaf schema on chain an interior node cannot be told from a leaf; only the root itself (the empty-proof case) can, and that is refused.

These residual behaviors are pinned by tests (`test_suppliedLeafIsNotBoundToCallerOrIndex`, `test_interiorNodeWithShortenedProofIsIndistinguishableFromLeaf`). Do not treat a record alone as proof of an individual's eligibility, ownership, or reward entitlement: consumers of `DropClaimed` should check the recorded `leaf` against the published leaf list and the `claimant` and `index` against what that leaf stands for. Closing these on chain means deriving the leaf inside `claim` (for example from `index` and `msg.sender`), which requires the schema used to build `MERKLE_ROOT`. That schema was not part of the brief and is the requester's decision; it would be a different contract.

No organizer tree, leaf schema, or valid production proof was supplied, so no test can make a successful claim against the production root. Tests run every revert, view and sweep path on the unmodified production build, and run success paths on the same runtime with only the 32-byte `MERKLE_ROOT` literal swapped (`vm.etch`) for the root of a real multi-leaf test tree; one test asserts that swapping the literal back reproduces the production runtime byte for byte. Organizers remain responsible for publishing the intended tree data and interpreting records off chain.

## Optional ETH and owner responsibilities

The payable `receive()` accepts optional native ETH without granting any entitlement. Claims do not transfer ETH and do not require deposits. Avoid sending ERC-20s or NFTs: there is no token recovery API.

Only the fixed owner may call `sweepAfterExpiry(address payable to)`, and only at `block.timestamp >= EXPIRES_AT`. It transfers the entire current ETH balance using a checked call, protected by OpenZeppelin `ReentrancyGuard`. A zero recipient or the vault itself reverts with `InvalidRecipient()`. A rejecting recipient causes `SweepFailed()` and leaves the transaction and balance unchanged; the owner can retry another recipient. A successful call emits `SweptAfterExpiry(to, amount)`. Empty-balance sweeps and later sweeps of subsequent donations are supported. Sweeping does not erase records or reopen claims.

The owner can select any valid recipient after expiry and must secure its account and arrange the sweep if ETH is present. Losing control of that fixed owner leaves ETH unrecoverable. The owner cannot sweep early, change dates/root/records, pause claims, mint tokens, or upgrade the contract.

## Build and verification

All Solidity dependencies and their licenses are ordinary files in `lib/`; no network or package installation is needed once Solidity 0.8.24 and Foundry are available. See [DEPENDENCIES.md](DEPENDENCIES.md) for versions and sources.

```sh
forge build
FOUNDRY_FUZZ_SEED=0x0e461714d2aea1073286d5e194a25e5cfc05c2f69d96cd02581bc67fe30f2a0a forge test
forge fmt --check
```

The test suite has 40 tests, including 14 fuzz tests at 1,024 runs each. It checks exact unlock/expiry boundaries with valid multi-leaf proofs; all claim error precedence; records and event data; arbitrary deployment timestamps; full-range bitmap indices; rejection of the public root and of every other leaf with an empty proof, on the production root; wrong, tampered, truncated and extended proofs; fuzzed trees of 2 to 32 leaves in which every leaf claims once; ETH deposit and zero-fee behavior; sweep authorization and timing; failed-transfer retry; repeated sweeps; and reentry by the actual authorized owner. Tests use no environment configuration, network, FFI, filesystem cheatcodes, or live accounts.

Foundry build lint warnings cover intentional time comparisons, the bounded timestamp cast, and guarded external ETH calls. The manual review of those paths is recorded in [SECURITY.md](SECURITY.md). These checks do not constitute an independent audit.

## After launch

There are no setters, initialization calls, or missing operational configuration. The deployment service should publish the confirmed Sepolia address and verified source matching this exact build, and confirm `owner()`, constants, and runtime before announcing it. Before the window opens, organizers must confirm that the tree behind `MERKLE_ROOT` has at least two leaves (see above) and that a known leaf and proof return `true` from `verifyLeaf` with a non-empty proof. Organizers should publish their claim instructions and tree data, explain the caller/index limitations above, and monitor `DropClaimed` events during the fixed window. The owner should sweep optional ETH after expiry if desired. Independent adversarial review remains a release responsibility; none is claimed by this deliverable.
