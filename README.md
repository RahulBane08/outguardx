# OutguardX

A turn-based prison escape played entirely on-chain on **X Layer**, where the guards **learn you**.

The guards' brain is a small neural network compiled to a NAND-gate circuit and **taped out on TapeOut**. It watches
your moves, predicts your next one, and remembers you from one escape attempt to the next. There is no game server and
no off-chain AI. Every guard decision comes from contract code or the circuit, and anyone can re-check it.

> Built for OKX X Layer · TapeOut Accelerate (Nov–Dec 2026).

## How a turn works

1. **Briefing (free read).** You see your room, the alert level and the guards' prediction of your next move, with its
   confidence. The brain is public on purpose.
2. **Commit.** You seal your move as a hash:
   `keccak256(abi.encode(player, uint32 runId, uint8 turn, uint8 move, bytes32 salt))`.
3. **Reveal.** At least 2 blocks later you reveal it. The guards are placed using the brain's prediction **plus a random
   roll from the block after your commit**, which did not exist when you chose your move.
4. **Resolve.** If a guard is in your room you are caught. Otherwise you move on.

You win by reaching one of the 2 exits within 24 turns. You lose after 3 catches or when the turns run out. The way to
beat a guard that learns is to **feint**: train it on a fake habit somewhere safe, then break the habit at a chokepoint.
A guard that is confident and wrong is stunned for a turn.

A reveal must come within 200 blocks of its commit. After that anyone may call `forfeit`, and the run ends as caught.

## Bribe and rescue

From the 3rd catch on, a catch does not end the run at once. The run is paused (status `PENDING`) for 200 blocks. In that
window the player can pay a bribe to go back to the Cell and keep playing, or decline. If the window passes, or the
player declines, the run ends as caught. There is no bribe on the final turn, because a revived run would have no turn left.

The bribe price doubles within a run: 1x, 2x, 4x of a base price. The base price is fixed when the module is deployed.

This is split into modules, so the game knows nothing about money:

| Contract | Job |
|---|---|
| `IOutguardRescue` | what a game offers to any rescue module: `pendingUntil`, `acceptRescue`, `declineRescue` |
| `OutguardRescuable` | the pause logic, inside the game: the 200-block window, accept, decline, expiry |
| `OutguardBribes` | the money module: prices, payment, season and set totals. Takings go to a `treasury` address, so a revenue splitter can take that address later |

## How it uses TapeOut

| Piece | Use |
|---|---|
| **Taped-out circuit** | Guard 2's brain is the **M3-L** chip: 186 input bits → 6 output bits (top move, second move, confidence), 4,149 gates. `OutguardXG2` calls `eval` on the processor every turn |
| **Processor** | Forkcast on X Layer mainnet (below). Its code hashes are pinned in the constructor and checked before each chip call (`PinMismatch`) |
| **On-chain data** | Per-player guard memory (notebooks and personal counters) persists across runs on X Layer |

The other two guards use on-chain 2-bit habit counters, so the game also has a plain-Solidity baseline to measure the chip against.

## Addresses (X Layer mainnet, chain 196)

| What | Address / ID | Status |
|---|---|---|
| TapeOut processor (Forkcast) | `0x0f096F9669b082Df098Db16157Aeb848BD59d504` | live (third-party) |
| Processor beacon | `0xf70d1ed4f62CF3780157B0b421b7E2F45bD0991C` | live (third-party) |
| M3-L guard circuit ID | after mainnet tape-out | tape-out script ready (`contracts/script/TapeoutM3L.s.sol`) |
| `OutguardXG2` game contract | after mainnet deploy | deploy script ready (`contracts/script/DeployOutguardXG2.s.sol`) |
| Full game stack (`OutguardChips`, `OutguardBribes`) | after mainnet deploy | deploy script ready (`contracts/script/DeployStack.s.sol`); runs today only on a local fork |

`contracts/deploy/manifest.json` pins the processor, beacon and implementation code hashes, the chip shape and the
netlist hash. The deploy script refuses to run if the live chain does not match.

## Status (honest)

| Done | Not done yet |
|---|---|
| Rules engine in Solidity, checked against the Python reference with differential vectors | Mainnet tape-out of the chip |
| Commit-reveal game with session keys and forfeit | **Mainnet deployment: not deployed yet** |
| Bribe and rescue modules (`OutguardRescuable`, `OutguardBribes`) | Trained guard sets on **mainnet** (P3 taped the four real FULL/JOINT chips out on the fork only) |
| M3-L chip integration: plays real turns on a **fork** of X Layer mainnet (G2 build, the 3-guard M3-L build, and P3: the four real 219-input FULL/JOINT chips with Encoder219) | Play modes (Easy / Medium / Hard) and memory fade: they exist in the Python reference (`sim/modes.py`), not in Solidity |
| Gas safety: explicit `gasFloor()` for the chip call; cold-state gas tests | Browser frontend (not in this repo yet) |
| Deploy manifest with fork and offline checks; local stack script | Playtests with outside players |

Game balance has so far been tuned with **simulated bots** and a small number of playtests, not with outside players.

## Repository

```
contracts/          Foundry project (Solidity 0.8.28, Cancun)
  src/OutguardRules.sol   pure rules engine: map, guards, alert, lockdown, turn resolution
  src/OutguardX.sol        runs, commit-reveal, session keys, forfeit, persistent guard memory
  src/OutguardXG2.sol      Guard 2 driven by the TapeOut chip, with pinning and gas checks
  src/BrainM3L.sol        builds the chip's 186-bit input from game state
  src/IOutguardRescue.sol   interface a game offers to any rescue module
  src/OutguardRescuable.sol pause after the 3rd catch (the game side of the bribe)
  src/OutguardBribes.sol    bribe money module: price, payment, treasury
  src/OutguardChips.sol     game with 3 guard slots driven by chips
  src/GuardBrains.sol, BrainIO.sol, EncoderM3L.sol, IChipCPU.sol, IGuard.sol   guard sets, chip I/O and encoding
  script/                 tape-out, deploy, manifest checks
  script/DeployStack.s.sol  deploys the whole game stack
  script/stack.sh           one command: local fork, deploy, play (see Local stack)
  script/smoke.sh           the play-and-assert part of stack.sh
  deploy/stack-config.json  stack settings: chip files, guard sets, bribe base price
  test/                   unit, differential, invariant, fork and deploy tests (about 278)
sim/                Python reference
  ref.py, hive*.py, maps.py   reference rules (hive6 is the version ported to Solidity)
  export_*_vectors.py         test vectors consumed by the Solidity tests
  brain_m3l.py, export_brain.py, verify_brain_netlist.py   chip model and netlist export
  train/                      training of the guard chip on simulated and playtest careers
  data/agentplay/, playtest*_log.jsonl   playtest logs used as real-player data
```

## Local stack

```bash
bash contracts/script/stack.sh
```

This starts an `anvil` fork of X Layer at a pinned block, deploys the whole game, then plays 2 runs. Each run pays 3
bribes (1x, 2x, 4x) and then declines the next offer, so it ends as caught. The script makes 159 assertions, almost all read from contract
state (not on logs) and takes about 25 seconds. The run is deterministic for a pinned fixture (fork block, Foundry 1.4.3,
same bytecode); its final block hash is printed as a fingerprint. It stops anvil when it finishes and exits non-zero on any failure.

Notes:

- It needs `foundry` and `jq`.
- It only reads from the public X Layer RPC. The fork is local, so nothing is sent to mainnet.
- The stack config holds the real FULL (3 chips) and JOINT (1 chip x3) sets with `Encoder219`, taped out on the local fork only. Mainnet is untouched.

Gas limits a client must set (S6f, re-measured for Easy, Medium and Hard on the fork; the numbers are tested, see `runs/s23/results-s6f.txt`): **reveal** 500,000
(`clientRevealGasLimit` in `deploy/stack-config.json`; the worst reveal over all outcomes, play modes and sets is 422,364, which is 84.5 % of the limit, the test
keeps it under 90 %), **think** the guard's `gasFloor` plus about 700,000 (the exact complete limits are 11,542,398 / 11,440,200 / 11,440,859 FULL and
11,643,811 / 11,643,215 / 11,643,619 JOINT in Easy; Medium adds up to 1.4k and the largest of all is 11,645,223), tape-out about 12.1M. Deploy
transactions must be sent with `--gas-estimate-multiplier 110` (the forge default 130 % put the tape-out limits at 17.4M, above the 16,777,216 per-transaction cap of
EIP-7825; `script/stack.sh` now asserts every deploy limit is under 16,000,000, the largest is 14.7M). Every transaction stays under 16,000,000.
`bash contracts/script/s6f-limits.sh` replays the think and reveal limits (every set and play mode) as real transactions on an anvil fork.

## Run the tests

```bash
git clone --recurse-submodules <this repo> && cd outguardx

# Solidity: about 278 tests (optimizer_runs = 500 in foundry.toml, set to keep contracts under the size limit). The fork tests read X Layer mainnet over the public RPC; nothing is sent.
cd contracts && forge test

# Python reference
cd ../sim
python3 test_ref.py
uv run --no-project --with numpy python test_rules_vectors.py
uv run --no-project --with numpy python test_brain_m3l.py
uv run --no-project --with numpy python train/test_train.py
```

## Built during the event

All code in this repository was written during TapeOut Accelerate (November 2026): the game design and Python
reference, the chip training, the Solidity rules engine and game contracts, the TapeOut chip integration, and the deploy
tooling.
