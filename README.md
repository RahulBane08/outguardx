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
| M3-L guard circuit ID | pending | tape-out script ready (`contracts/script/TapeoutM3L.s.sol`) |
| `OutguardXG2` game contract | pending | deploy script ready (`contracts/script/DeployOutguardXG2.s.sol`) |

`contracts/deploy/manifest.json` pins the processor, beacon and implementation code hashes, the chip shape and the
netlist hash. The deploy script refuses to run if the live chain does not match.

## Status (honest)

| Done | Not done yet |
|---|---|
| Rules engine in Solidity, checked against the Python reference with differential vectors | Mainnet tape-out of the chip |
| Commit-reveal game with session keys and forfeit | Mainnet deployment |
| M3-L chip integration: plays real turns on a **fork** of X Layer mainnet (G2 build, and the 3-guard build with M3-L as a stand-in in all 3 slots) | Browser frontend |
| Gas safety: explicit `gasFloor()` for the chip call; cold-state gas tests | Playtests with outside players |
| Deploy manifest with fork and offline checks | |

Game balance has so far been tuned with **simulated bots** and a small number of playtests, not with outside players.

## Repository

```
contracts/          Foundry project (Solidity 0.8.28, Cancun)
  src/OutguardRules.sol   pure rules engine: map, guards, alert, lockdown, turn resolution
  src/OutguardX.sol        runs, commit-reveal, session keys, forfeit, persistent guard memory
  src/OutguardXG2.sol      Guard 2 driven by the TapeOut chip, with pinning and gas checks
  src/BrainM3L.sol        builds the chip's 186-bit input from game state
  script/                 tape-out, deploy, manifest checks
  test/                   unit, differential, invariant, fork and deploy tests (223)
sim/                Python reference
  ref.py, hive*.py, maps.py   reference rules (hive6 is the version ported to Solidity)
  export_*_vectors.py         test vectors consumed by the Solidity tests
  brain_m3l.py, export_brain.py, verify_brain_netlist.py   chip model and netlist export
  train/                      training of the guard chip on simulated and playtest careers
  data/agentplay/, playtest*_log.jsonl   playtest logs used as real-player data
```

## Run the tests

```bash
git clone --recurse-submodules <this repo> && cd outguardx

# Solidity: 223 tests. The fork tests read X Layer mainnet over the public RPC; nothing is sent.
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
