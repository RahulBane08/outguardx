# Outguard X: operations and deployment

Engineering detail moved from the README. Start with the [README](../README.md) for the game itself.

## Production safeguards

| Constraint | Design and verification |
|---|---|
| Per-turn chain work | One commit, three independent guard forecasts and one reveal. Forecasts are submitted in nonce order and checked before reveal. |
| Per-transaction gas | The largest pinned think budget is 11,647,940 gas (JOINT g0 Medium, re-pinned 29 Nov after rules v3), below the 14,400,000 release threshold. The Hard JOINT reveal sweep measured 427,430 gas against its 450,000 threshold; the cold per-outcome reveal maximum is 412,212 gas (catch with rescue offer), against the 500,000 client limit. An escape that also updates a streak board costs at most 430,569 gas (Medium, a player with a stale board slot re-entering a full board at rank 1; S34, `test_revealGasEscapeWithBoard`), under the 450,000 (90%) cap. |
| Read traffic | Lens batches the player state into a block-pinned read. Career stats use a single read. The browser shares RPC limits across tabs on the same origin. |
| Fee quote | Every transaction and the session-key top-up are priced from the latest block's base fee: `2 x baseFee + 1e6 wei` tip (X Layer: 0.02 gwei base, so 0.04 gwei). `eth_gasPrice` is used only when a block has no base fee or the block read fails, because it folds in the node's suggested tip. A quote above 0.5 gwei, or a malformed fee value, is refused with `fee_spike` before anything is signed, and a top-up above 0.1 OKB is refused too. A replacement of a stuck tx bumps an accepted quote by 30% at most twice, so it can reach 0.845 gwei. The session key is topped up to 0.03 OKB or 1.5x the start reserve (8 worst-case turns plus 3 capped thinks), whichever is larger (about 2-4 runs at today's fees). A run starts only when the key holds that reserve, and each move checks it can pay its whole turn before it is sealed. Reads after our own transactions are pinned at or above their block, because the public RPC is load-balanced over nodes about one block apart. |
| Wallet state | Wallet actions use explicit clicks. The client uses durable session keys and checks the live run and rescue quote before signing. |
| Stale commits | `commit(player, h, expectedRunId, expectedTurn)` reverts `WrongRun` / `WrongTurn` when the run or turn it was sealed for has moved on, so a late duplicate (wallet retry, key and wallet racing) cannot park a hash that can never be revealed. |
| Wallet request recovery | A request rejected while the tab was gone stays `UNKNOWN` and blocks wallet actions; the page offers **Clear a stuck wallet request** (click + confirm) for one that was never broadcast. A request whose transaction hash is known is never cleared, because it may still land: it settles from chain evidence. |
| Upgrades | Engine upgrades are forward only (never back to code older than rules v3), so every live run keeps the rules it started with. |
| Rescue module rotation | The Lens stores its Bribes proxy as an immutable. After the Kernel's rescue module is swapped (only possible after the game is closed and settled), deploy a new `OutguardLens(kernel, newBribes)` and switch the client's Lens address in the same change. Until then the old Lens quotes the old module and a payment reverts `NotRescueModule` (no funds move). |

## Rescue modules

This is split into modules, so the game knows nothing about money:

| Contract | Job |
|---|---|
| `IOutguardRescue` | what a game offers to any rescue module: `pendingUntil`, `acceptRescue` (decline is the game's own call: `declineRescue(player, expectedRunId, expectedUntil)`, bound to one offer) |
| `OutguardKernel` (rescue part) | the pause logic, inside the game: the 200-block window, accept, decline, expiry |
| `OutguardBribes` | the money module: prices, payment, season and set totals. Takings go to a `treasury` address, so a revenue splitter can take that address later |

## Leaderboard storage

255 means 255 or more. Each mode has a top 10 by best streak (`Lens.leaderboard(mode)`), one entry per player. It is updated inside the
escaping reveal: entries sit in fixed slots and one packed word per mode holds the order, so an update writes at most two storage words
(all board words are seeded at deploy, so no reveal pays a fresh-slot write). Equal scores keep their
arrival order, so a player who reaches a score later goes behind those already on it, and a full board refuses a score equal to its last entry.
The bribe screen names the streak a decline would end, with the board rank when the player is on the board or the next escape would put them on it.
`declineRescue` takes the run id and the offer's `pendingUntil`, so a delayed decline cannot end a later offer the player paid to reach.

## Client gas limits

Gas limits a client must set (S6f, measured for Easy, Medium and Hard on the fork; replay them with `contracts/script/s6f-limits.sh`): **reveal** 500,000
(`clientRevealGasLimit` in `deploy/stack-config.json`; the S6f sweep peaked at 422,364 gas; later measurements include a board-updating escape at 430,569 gas; both are below the 450,000-gas test threshold and the 500,000-gas client limit), **think** the guard's `gasFloor` plus about 700,000 (the exact complete limits are 11,542,398 / 11,440,200 / 11,440,859 FULL and
11,643,811 / 11,643,215 / 11,643,619 JOINT in Easy in the pre-H7 sweep; the H7 pin recheck put the largest think budget at 11,645,663 for JOINT g0 Medium, up 440 gas from 11,645,223; the 29 Nov re-pin after the rules v3 resolve path puts it at 11,647,940, +2,277), tape-out about 12.1M. Every transaction stays under 16,000,000.

## Guarded deploy (the only supported way to deploy to a real chain)

`contracts/script/deploy-guarded.sh` replaces the old README-only note ("send deploys with `--gas-estimate-multiplier 110`"). Forge's default 130 % estimate put the
tape-out limits at 17.4M, above the 16,777,216 per-transaction cap of EIP-7825, so the limits are checked in code, before anything is sent, and the guard sends
exactly the transactions it reviewed:

```bash
# real chain: two steps. Step 1 writes plan.json and prints PLANHASH; a human reviews both.
PK=<deployer key> contracts/script/deploy-guarded.sh --rpc <url> --i-really-mean-mainnet --plan-only
# Step 2 sends exactly that plan; refuses unless the plan's hash equals the hash you pass.
PK=<deployer key> contracts/script/deploy-guarded.sh --rpc <url> --i-really-mean-mainnet --send-plan <plan.json> --approved <PLANHASH> [--report deploy-report.json] [--accept-fork-plan]
# a one-shot run (no --plan-only / --send-plan) is allowed on a LOCAL anvil fork only: on a real chain it refuses to approve its own plan.
```

`GUARD_FORGE_FLAGS` may only hold simulation flags (`-v`..`-vvvvv`, `--slow`, `--threads N`); anything else (`--broadcast`, `--resume`, `--unlocked`, build flags) is refused before forge runs.
`GUARD_HEADROOM_BPS` can only be >= 150 and `GUARD_MAX_LIMIT` only <= 16,000,000; measured minima must be positive integers.

1. **Binding.** `deploy/gas-minima.json` carries a `binding`: sha256 of every `src/**/*.sol` (and the sorted file list), `script/DeployStack.s.sol`, `deploy/stack-config.json`,
   `foundry.toml`, the chip vector files DeployStack reads, every setting of the EFFECTIVE build (`forge config --json`, one key per setting, so a `FOUNDRY_*` env override such as
   `FOUNDRY_OPTIMIZER_RUNS=7` is caught as `forge config.optimizer_runs`), the contents of every dependency tree the remappings point at (forge-std, OpenZeppelin, OpenZeppelin-upgradeable),
   plus the `forge --version` and `solc --version` strings and the fork block. The guard recomputes it first and
   refuses on any difference (`REFUSE: binding key differs: <key>`). Meaning: the measured minima no longer describe this code or toolchain; run `script/measure-gas-minima.sh`
   (heavy, local fork, through `safe-run.sh`) and commit the new file. Addresses and chip ids are not bound.
2. **Chain gate.** Chain id must be 196. A real X Layer RPC (anything that is not a loopback anvil fork) is refused unless `--i-really-mean-mainnet` is given (and
   `CONFIRM_MAINNET=1`, which `DeployStack` asks for); a caller-set `FORK=1` is dropped there.
3. **Dry run.** The deployment is simulated without `--broadcast` against the RPC's current state (`--gas-estimate-multiplier 110`, fees `--with-gas-price 50000000
   --priority-gas-price 1000000`; override with `GUARD_GAS_PRICE` / `GUARD_PRIORITY_PRICE`).
4. **Plan check, before any send.** One rule per tx, printed in the plan table:
   - `fixed-100k`: measured minimum below 100,000 (approve, acceptOwnership x4, setOpen): the planned limit is exactly 100,000. The guard requires minimum <= 60,000
     (so 100,000 is at least 1.66x), else `REFUSE: tiny tx (fixed-100k rule) has measured minimum ...`.
   - `min+bps`: everything else: limit >= measured minimum + 1.5 % (`headroomBps`), below 16,000,000 and not above the block gas limit.
   A tx count / shape that differs from the measured file, a missing file or an unmeasured tx exits 1 with nothing sent. The dry run is written to
   `<GUARD_OUT>/plan.json`: per tx `to` or create, `data`, `value`, `nonce`, `chainId`, `gas`, the planned create address and a `sha256`, plus fees and a plan hash. `--plan-only` stops here.
5. **Send exactly plan.json** (no new forge run; `cast mktx` + `cast publish`, one tx at a time). plan.json is read once; that in-memory plan is verified against the approved hash
   (`REFUSE: plan.json changed since review`) and every tx is signed from it. The key's address must equal the plan's deployer. Before each tx: chain id 196, chain nonce == planned
   nonce (`chain nonce N != planned nonce M`), and the signed envelope is decoded and equals the plan (to, data, value, nonce, gas, chainId, both fees) before it is published. The
   signed hash is written to the sent file before publishing (an `attempted` list with a state per tx). After each tx: receipt for that hash, status 1 and, for a create,
   `contractAddress == planned`. Any mismatch or error prints `STOP: ...`, the confirmed txs and a `RECOVERY` line for every attempted-but-unconfirmed tx (check those hashes on chain
   before re-running), and exits 1; nothing after it is sent.
   **Plan provenance.** `plan.json` (and so the approved hash) also carries the sha256 of the `gas-minima.json` it was checked against, the digest of the full binding, chain id 196,
   the simulation kind (`local-fork` or `live`) and the simulation block number + hash (for a local fork: the fork block). `--send-plan` refuses (`REFUSE plan provenance: ...`, nothing sent) when
   the minima file or the binding differs from the plan's, when a plan simulated on a local fork is sent to a live chain (only with an explicit `--accept-fork-plan`, and only for a fork of 196),
   when the simulation block is not an ancestor of the chain being sent to (block hash differs), or when it is older than 1,200 blocks (`GUARD_MAX_PLAN_AGE` may only lower that), and when a
   planned gas limit is not below 16,000,000 or is above the current block gas limit. Post-check and report come from the same in-memory plan (never a second read of the path) and name the approved hash.
   Each invocation works in its own private directory (`<GUARD_OUT>/run.XXXXXX`); only the finished `plan.json` is renamed into `GUARD_OUT`, after the anchor re-check. `--report` must be a new path (an existing
   file, such as an earlier journal, is refused before anything is sent) and is written atomically. Each attempt writes its own `sent-<timestamp>-<pid>.json` journal, replaced atomically (tmp file, fsync, rename, fsync of the directory) after every change.
6. **Post-check** (second line). Sent plan == dry run (limits may differ only on `fixed-100k` txs), every mined tx equals `plan.json` (including chainId and both fees), every receipt has status 1 and gasUsed below its limit; the report file is written.

Measured on the fork: tape-out limits carry about +15 % over the real minimum (12.07M to 12.27M against 13.97M to 14.71M).
`script/test-deploy-guarded.sh` tests it on a local anvil fork (refusals leave the nonce and block untouched, `--plan-only`, plan.json tampered after review, then the happy path
and the game opening); `script/test-m123.sh` tests the limit rule, the send checks and the binding on a plain local anvil with a fake forge (no fork needed); `script/test-gascheck.sh`
tests the fail-closed limit check that `stack.sh` also uses. `GUARD_TEST_HOOK` (test only) is honoured on a local fork only.
**Pre-deploy checklist (funded deploy).** Before any funded deploy: check out the pinned dependencies (`git submodule update --init`), re-run `script/measure-gas-minima.sh` from that clean checkout, re-run the 28-tx fork check
(`script/test-deploy-guarded.sh`), commit the new minima, then do the two-step flow. A clean dependency checkout must fail against minima measured on different bytes.
The test scripts use public anvil keys against a local fork only. The mainnet deploy of 1 Dec 2026 used this two-step flow with a separate deployer key.

`bash contracts/script/s6f-limits.sh` replays the think and reveal limits (every set and play mode) as real transactions on an anvil fork.

## Run the tests

```bash
git clone --recurse-submodules <this repo> && cd outguardx

# Solidity tests (optimizer_runs = 500 in foundry.toml, set to keep contracts under the size limit). The fork tests read X Layer mainnet over the public RPC; nothing is sent.
cd contracts && forge test

# Python reference
cd ../sim
python3 test_ref.py
uv run --no-project --with numpy python test_rules_vectors.py
uv run --no-project --with numpy python test_brain_m3l.py
uv run --no-project --with numpy python train/test_train.py
```

## Full file map

```
web/                Three.js UI (3D prison, How it works panel, sound, 3 themes) with a simulation adapter and a real chain adapter
client/             chain adapter (ethers) with unit and local-stack tests
contracts/          Foundry project (Solidity 0.8.28, Cancun)
  src/OutguardKernel.sol    the game (UUPS proxy): runs, commit-reveal, session keys, forfeit, rescue pause, careers, streaks, top-10 boards
  src/OutguardEngine.sol    the game world: per-player prison state, the shared guard notebooks, move history
  src/OutguardRules.sol     pure rules engine: map, guards, alert, lockdown, turn resolution
  src/OutguardBrains.sol    guard sets and `think`: runs each guard's TapeOut circuit through the processor
  src/OutguardBribes.sol    bribe money module: price, payment, treasury
  src/OutguardLens.sol      batched read views (run, streaks, leaderboards) for the browser
  src/OutguardDeployer.sol  one-transaction stack wiring used by DeployStack
  src/IOutguardRescue.sol   interface a game offers to any rescue module
  src/Encoder219.sol, EncoderM3L.sol, BrainIO.sol, BrainM3L.sol, BrainP4.sol, ChipCall.sol, OutguardBindings.sol, IChipCPU.sol, IGuardEncoder.sol, IOutguardBrains.sol, IOutguardEngine.sol   circuit I/O, encoders, interfaces
  script/                 tape-out, deploy, manifest checks
  script/DeployStack.s.sol  deploys the whole game stack
  script/stack.sh           one command: local fork, deploy, play (see Local stack)
  script/smoke.sh           the play-and-assert part of stack.sh
  deploy/stack-config.json  stack settings: chip files, guard sets, bribe base price
  test/                   unit, differential, invariant, fork and deploy tests
sim/                Python reference
  ref.py, hive*.py, maps.py   reference rules (hive6 is the version ported to Solidity)
  export_*_vectors.py         test vectors consumed by the Solidity tests
  brain_m3l.py, export_brain.py, verify_brain_netlist.py   chip model and netlist export
  train/                      training of the guard chip on simulated and playtest careers
  data/agentplay/, playtest*_log.jsonl   playtest logs used as real-player data
```
