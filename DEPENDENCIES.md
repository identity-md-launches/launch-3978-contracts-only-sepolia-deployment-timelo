# Vendored dependencies

Dependencies are delivered as ordinary Solidity files with licenses; there are no submodules or package-manager requirements.

| Dependency | Pinned version | Included material | Source |
| --- | --- | --- | --- |
| OpenZeppelin Contracts | `v5.0.2` | Unmodified `MerkleProof.sol`, `ReentrancyGuard.sol`, MIT license | https://github.com/OpenZeppelin/openzeppelin-contracts/tree/v5.0.2 |
| forge-std | `v1.9.7` | Complete `src/` tree and MIT/Apache licenses, test-only | https://github.com/foundry-rs/forge-std/tree/v1.9.7 |

The application imports only the two OpenZeppelin files. `MerkleProof.verify` uses sorted pairs and the ordinary keccak256 proof format. `ReentrancyGuard` uses persistent storage and requires no external contract. Remappings are specified in the root `foundry.toml`. Solidity 0.8.24 is pinned by version; no compiler executable is included.
