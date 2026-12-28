# Implementation review

This is a local implementation review, not an independent security audit. Foundry build, unit tests and seeded fuzz tests were run; Slither, Mythril and live-chain deployment were not run.

| Area | Behavior and evidence |
| --- | --- |
| Authorization | `owner()` is the task-supplied address fixed in code; deployment caller has no special authority. Only the owner may sweep. Tests reject deployer and fuzzed non-owner calls. |
| Time bounds | Claims require `UNLOCK_AT <= block.timestamp < EXPIRES_AT`; sweeping requires `block.timestamp >= EXPIRES_AT`. Tests cover both exact boundaries, adjacent seconds, full-range fuzzed times, and constructor timestamps. Chain timestamp is the clock required by the task and is subject to chain inclusion and timestamp rules. |
| Proofs | OpenZeppelin v5.0.2 verifier with the unmodified fixed root. Duplicate checks precede proof checks; failed calls consume no index. Proofs are opaque and not bound to caller/index. Empty proof of the root is accepted; see README for the resulting permissionless claim semantics. |
| Bitmap | Word is `index >> 8`; mask is `uint256(1) << (index & 255)`. No arithmetic increments or bounded array indexing on the user index. Tests cover neighboring words, bit 255, maximum uint256 index and fuzzed non-aliasing indices. |
| Records | State is written only after all checks; claiming has no external calls. The timestamp cast to uint64 is safe because successful timestamps are less than `1798758000`, far below the uint64 maximum. Event fields and persistence are tested. |
| ETH transfer | The only outbound ETH path is an owner-only, expiry-gated sweep protected by the unmodified OpenZeppelin storage reentrancy guard. Return status is checked. Tests cover a receiver that rejects ETH, successful retry, and reentry from code installed at the fixed owner, demonstrating guard rejection rather than just authorization rejection. |
| Supply and fees | No ERC-20 storage, minting, token transfers or protocol fees. Claims leave native balances unchanged. Voluntary receive transfers carry no rights. |
| Deployment | Zero-argument nonpayable constructor with no timestamp checks or external calls. Single application, no proxy, initializer, delegatecall, token, external linked library, or configuration setter. Runtime size is asserted below EIP-170's limit. |

Forge lint reports conservative warnings for required timestamp comparisons, the proven-bounded timestamp cast, and external-call/event paths. `claim` makes no external calls; Merkle verification is an inlined pure library operation. The sweep is the sole outbound external call and is guarded. A recipient callback may donate ETH back; a later authorized sweep can recover any resulting balance. Claims are closed whenever a sweep can execute, and no sweep mutates a record. Sweep logging occurs after successful delivery, and reverting delivery rolls back the transaction.

Residual operational constraints: no protection against caller/index front-running or proof reuse, no unpublished production-tree membership fixture, no extension for a late deployment or missed window, no token recovery, and no owner rotation. These follow the deliberately limited API and must be understood before use. Optional ETH is entirely recoverable by the owner after expiry and has no relationship to claim records.
