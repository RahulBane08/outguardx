# Outguard X

An on-chain prison escape game built for **X Layer**, where three AI guards learn your habits. **Live on X Layer mainnet**, served fully on chain from TapeOut DeWEB.

**▶ Play: https://5-2-423.tapekit.org/** (on-chain name `5.2.423.tape`; any wallet on X Layer, the page switches or adds the network for you). The start screen's **How it works** panel explains a turn and links every contract on OKLink.

Each guard's brain is a trained AI model: a learned-wiring logic-gate network, trained offline on simulated and playtest
games and compiled into a ~4,100-gate TapeOut circuit. The live FULL edition runs three distinct circuits, one per guard
(the JOINT edition shares one netlist across the three guard slots). Every turn, before the reveal, each guard's on-chain
`think` uses the current game state and your notebook to forecast your next move. The trained weights stay fixed; your
notebooks are stored on chain, update after every move and carry across runs (subject to the mode's fade policy), so the
guards adapt to how you play. The site is served from DeWEB and gameplay goes straight to the X Layer RPC, with no game
server, so anyone can verify the game state.

### Modes

| Mode | What you see | Engine notebook between runs (`Engine.fadePolicy`) |
|---|---|---|
| Easy | every active guard's placement plan | kept in full (policy 0) |
| Medium | one guard's plan and a prediction of your move | memory fades between runs (policy 1) |
| Hard | no plans; sometimes a prediction of your move | memory fades between runs (policy 2) |

Each mode has its own winning streak and its own on-chain top 10.

> Built for OKX X Layer · TapeOut Accelerate (Nov–Dec 2026).

### What is live (X Layer mainnet, chain 196)

| What | Where |
|---|---|
| Game site (26 files stored on chain, every file read back and sha256-checked) | DeWEB container `0x2Cd1fd807aacE59afA7daA8A3c8C347024fAb595` on circuit #5, processor #423, served by the TapeKit gateway |
| Guard circuits (FULL edition, one trained NAND circuit per guard, fed your stored habits) | TapeOut processor #423 "Forkcast" `0x0f096F9669b082Df098Db16157Aeb848BD59d504`, circuit IDs **5, 6, 7** (G1, G2, G3) |
| Game contracts | Kernel, Engine, Brains, Bribes, Lens: see [Addresses](#addresses-x-layer-mainnet-chain-196) |
| Free first run, invite only | `OutguardSponsor` [`0xbCF2A014bfc002e55ADcf98F691eE99AC09da1f5`](https://www.oklink.com/x-layer/evm/address/0xbCF2A014bfc002e55ADcf98F691eE99AC09da1f5): an invited wallet gets 0.001 OKB starter gas, then one claim of 0.015 OKB pays the guards' gas for a full run (budget 0.15 OKB, 10 players) |
| One real mainnet escape (Medium, 6 turns, 30 session-key transactions) | a guard think through its circuit [`0x54ddd5fd…`](https://www.oklink.com/x-layer/evm/tx/0x54ddd5fd9b5fa8df216702c557e1e070de323ca3cb127717d9af545500c9cc7b), a commit [`0xc373950e…`](https://www.oklink.com/x-layer/evm/tx/0xc373950e778280a75ce4de03223a3dbb68452607650b6c1ea75db81665dc1918), its reveal [`0x031cc866…`](https://www.oklink.com/x-layer/evm/tx/0x031cc866c0645cb6039a94b71bbd19184e412199adb6bd3cd11a92a4fc5614fb), the escaping reveal [`0x497f4a4f…`](https://www.oklink.com/x-layer/evm/tx/0x497f4a4f6022f3277626c5033a8b7ec1c938842b7f64a88c3b427a86ceb51313) |

Every turn is: three guard `think` transactions (each runs that guard's TapeOut circuit on chain, ~9.6M gas), one commit, one reveal.
Cost (measured on mainnet, 1 Dec 2026): ~0.0006 OKB of gas per turn, ~0.015 OKB for a full 24-turn run, paid by the player's browser
session key; the page shows the estimate under Start, and unused OKB can be returned to the wallet.
Revenue: bribes. From the 3rd catch on (except on the final turn), the player can pay OKB to keep the run (and the streak) alive; the base is 0.002 OKB and it doubles with each bribe in a run.

## How a turn works

1. **Briefing (free read).** You see your room and the alert level; how much of the guards' plans and forecasts you see
   depends on the mode. The brain is public on purpose.
2. **Commit.** You seal your move as a hash:
   `keccak256(abi.encode(player, runId, turn, move, salt, chainId, kernel, editionId))`.
3. **Guards think.** Before the reveal, any remaining guard `think` transactions run their TapeOut circuits on chain and store all three forecasts.
4. **Reveal.** At least 2 blocks after the commit you reveal it. The guards are placed using the brain's prediction **plus a random
   roll from the block after your commit**, which did not exist when you chose your move.
5. **Resolve.** You are caught if a guard ends in your destination room or swaps rooms with you; a catch sends you back to the Cell if the run continues. Otherwise you move on.

You win by reaching one of the 2 exits within 24 turns. From the 3rd catch on, the run ends as caught if you decline the bribe or let its offer expire (there is no bribe on the final turn). You also lose if the turns run out. The way to
beat a guard that learns is to **feint**: train it on a fake habit somewhere safe, then break the habit at a chokepoint.
A guard that is confident and wrong is stunned for a turn.

A reveal must come within 200 blocks of its commit. After that anyone may call `forfeit`, and the run ends as caught.

## Bribe and rescue

From the 3rd catch on, a catch does not end the run at once. The run is paused (status `PENDING`) for 200 blocks. In that
window the player can pay a bribe to go back to the Cell and keep playing, or decline. If the window passes, or the
player declines, the run ends as caught. There is no bribe on the final turn, because a revived run would have no turn left.

The bribe price doubles after each successful payment in a run. The owner can change the base price only after the game is closed and every open run has settled.

This is split into modules, so the game knows nothing about money:

| Contract | Job |
|---|---|
| `IOutguardRescue` | what a game offers to any rescue module: `pendingUntil`, `acceptRescue` (decline is the game's own call: `declineRescue(player, expectedRunId, expectedUntil)`, bound to one offer) |
| `OutguardKernel` (rescue part) | the pause logic, inside the game: the 200-block window, accept, decline, expiry |
| `OutguardBribes` | the money module: prices, payment, season and set totals. Takings go to a `treasury` address, so a revenue splitter can take that address later |

## How it uses TapeOut

The FULL edition runs three distinct NAND circuits on the TapeOut processor, one per guard. Before each reveal,
each guard's `think` transaction uses the current game state and stored player memory to compute a forecast.
The game uses those forecasts when resolving the turn. Player memory persists across runs.

The three FULL netlists use 219 input bits and produce six output bits encoding the top move, second move and
confidence. The local X Layer fork exercises all three circuits. A separate JOINT edition uses one shared netlist
across the three guard slots.

The original M3-L prototype used one circuit for G2 and Solidity habit counters for G1 and G3. We also evaluated an
experimental G2 replacement on held-out bot careers and retained the current FULL lineup. [G2 evaluation results](docs/g2/results.md)

## Addresses (X Layer mainnet, chain 196)

Deployed 1 Dec 2026 from commit `4b1f343` with the guarded two-step deploy (28 transactions, all status 1, first block 77297165). Owner and treasury: `0x6d965764352A7a8985dD11998339010FF991ec98`.

| What | Address / ID |
|---|---|
| `OutguardKernel` (proxy; the game: runs, commit-reveal, session keys, streaks, boards) | [`0x519C47Aa5ca85052669a45ac0b38DFa2122f141D`](https://www.oklink.com/x-layer/evm/address/0x519C47Aa5ca85052669a45ac0b38DFa2122f141D) |
| `OutguardEngine` (proxy; per-player prison state, guard notebooks, move history) | [`0x143E4C78dBB89f948c8C9dacF11492DE34F97587`](https://www.oklink.com/x-layer/evm/address/0x143E4C78dBB89f948c8C9dacF11492DE34F97587) |
| `OutguardBrains` (proxy; guard sets, `think` through the circuits) | [`0x4535010D0B26772F0eA83981a2772A271e0F2077`](https://www.oklink.com/x-layer/evm/address/0x4535010D0B26772F0eA83981a2772A271e0F2077) |
| `OutguardBribes` (proxy; bribe prices, payments, treasury) | [`0xE57fc5CF7769910e39f61F788fe177d240436E00`](https://www.oklink.com/x-layer/evm/address/0xE57fc5CF7769910e39f61F788fe177d240436E00) |
| `OutguardLens` (read views: run, streaks, leaderboards) | [`0x2007B16AD6EFd24d1c4144670bfFF147732be18b`](https://www.oklink.com/x-layer/evm/address/0x2007B16AD6EFd24d1c4144670bfFF147732be18b) |
| TapeOut processor #423 "Forkcast" | `0x0f096F9669b082Df098Db16157Aeb848BD59d504` |
| Guard circuits, FULL edition (live, edition 1) | circuit IDs `5` (G1), `6` (G2), `7` (G3) |
| Guard circuit, JOINT edition (taped out, edition 2 closed) | circuit ID `8` |
| Processor beacon | `0xf70d1ed4f62CF3780157B0b421b7E2F45bD0991C` |
| `OutguardSponsor` (free first run for invited wallets; deployed 1 Dec 2026, block 77372129, owner = treasury) | [`0xbCF2A014bfc002e55ADcf98F691eE99AC09da1f5`](https://www.oklink.com/x-layer/evm/address/0xbCF2A014bfc002e55ADcf98F691eE99AC09da1f5) |
| DeWEB site | `5.2.423.tape` → https://5-2-423.tapekit.org/ (container `0x2Cd1fd807aacE59afA7daA8A3c8C347024fAb595`, name activated for 120 months) |

`contracts/deploy/manifest.json` pins the processor, beacon and implementation code hashes, the chip shape and the
netlist hash. The deploy script refuses to run if the live chain does not match.

## Status

| Shipped |
|---|
| **Mainnet deployment** (1 Dec 2026): game contracts deployed with a guarded two-step deploy; ownership and wiring verified on chain |
| **Mainnet tape-out** of the 4 guard circuits (IDs 5-8); FULL set live |
| **Site on DeWEB**, verified file by file; real mainnet runs played through it, including a Medium escape that took #1 on its board |
| Rules engine in Solidity, checked against the Python reference with differential vectors |
| Commit-reveal game with session keys and forfeit; one-click network switch / add for X Layer |
| Bribe and rescue modules (`IOutguardRescue`, `OutguardBribes`); per-mode streaks and on-chain top-10 boards |
| FULL and JOINT circuits, Easy / Medium / Hard, memory fade; gas-floor and cold-state gas tests |
| Invite-only free first run (`OutguardSponsor`): owner allowlist + starter gas, so new players start with no OKB; security-reviewed (contract-spawned claimers are refused) |

Game balance is tuned with simulated bot careers and team playtests.

### Roadmap

| Next | What it brings |
|---|---|
| Open the free first run to more players | Invite batches of up to 20 wallets per transaction; the budget and cap are raised on chain as the community grows |
| Gas tank / smart-account sessions (ERC-4337 EntryPoints are live on X Layer) | Players keep their funds in their own account while the browser signs moves; gas sponsorship without upfront transfers |
| Multi-node RPC | Reads and sends spread over several X Layer nodes for large player waves |
| Seasons | Leaderboard prizes funded by a share of bribes; new guard editions as season content |

## Winning streaks and leaderboards

Each player has a winning streak per mode (Easy, Medium, Hard), stored on chain in the career slot.

| Event | Streak of that mode |
|---|---|
| Escape | +1; a new personal best (strictly higher) is offered to that mode's top 10 |
| Caught (reveal, forfeit, abandon of a retired set, declined or expired bribe offer), or out of turns | back to 0 at the player's next start; the best is kept. `Lens.streakView` shows 0 at once |
| Paid bribe | the run continues, so a later escape counts +1 |
| A run in another mode | never touches this mode |

255 means 255 or more. Each mode has a top 10 by best streak (`Lens.leaderboard(mode)`), one entry per player. It is updated inside the
escaping reveal: entries sit in fixed slots and one packed word per mode holds the order, so an update writes at most two storage words
(all board words are seeded at deploy, so no reveal pays a fresh-slot write). Equal scores keep their
arrival order, so a player who reaches a score later goes behind those already on it, and a full board refuses a score equal to its last entry.
The bribe screen names the streak a decline would end, with the board rank when the player is on the board or the next escape would put them on it.
`declineRescue` takes the run id and the offer's `pendingUntil`, so a delayed decline cannot end a later offer the player paid to reach.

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


## Security model

- **Game keys.** Outguard X rebuilds your game key from a wallet signature. The contracts authorize it for game actions in the current run until its expiry block. The key holds OKB for gas, and you can return unused OKB to your wallet after the run.
- **Sponsored first runs.** Invited wallets can claim gas funding once per address. The sponsor contract enforces a per-claim amount and a total claim cap.
- **Contract administration.** The upgradeable game contracts initialize during proxy deployment. Their implementations have initialization disabled, and ownership transfers require the new owner to accept.
- **Roadmap.** Relayer-paid gas for open onboarding, so a game key can play with a zero balance.

## Test suites

| Suite | Command | Needs |
|---|---|---|
| Solidity | `cd contracts && forge test` | foundry; fork tests read the public X Layer RPC |
| Python reference | `cd sim && python3 test_ref.py` (more under "Run the tests") | uv + numpy for some |
| UI fake server | `cd sim && uv run --no-project --with pycryptodome python -I test_ui_fake_server.py` | uv |
| UI headless | `node web/test/headless.mjs` | node >= 18, uv (it starts the fake server on a free port itself; no browser) |
| Client unit | `cd client && npm ci && npm run test:unit` | node >= 18 |
| Client on local stack | `cd client && npm run test:stack` | foundry, anvil, jq, public RPC |

## Repository layout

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

## Local stack

```bash
bash contracts/script/stack.sh
```

This starts an `anvil` fork of X Layer at a pinned block, deploys the whole game, then plays 2 runs. Each run pays 3
bribes (1x, 2x, 4x) and then declines the next offer, so it ends as caught. Most of its assertions read contract
state directly. The run is deterministic for a pinned fixture (fork block, Foundry 1.4.3,
same bytecode); its final block hash is printed as a fingerprint. It stops anvil when it finishes and exits non-zero on any failure.

Notes:

- It needs `foundry` and `jq`.
- It only reads from the public X Layer RPC. The fork is local, so nothing is sent to mainnet.
- The stack config holds the real FULL (3 chips) and JOINT (1 chip x3) sets with `Encoder219`; the local stack tapes them out on the fork. The same sets are live on mainnet (circuit IDs 5-8).

Gas limits a client must set (S6f, measured for Easy, Medium and Hard on the fork; replay them with `contracts/script/s6f-limits.sh`): **reveal** 500,000
(`clientRevealGasLimit` in `deploy/stack-config.json`; the S6f sweep peaked at 422,364 gas; later measurements include a board-updating escape at 430,569 gas; both are below the 450,000-gas test threshold and the 500,000-gas client limit), **think** the guard's `gasFloor` plus about 700,000 (the exact complete limits are 11,542,398 / 11,440,200 / 11,440,859 FULL and
11,643,811 / 11,643,215 / 11,643,619 JOINT in Easy in the pre-H7 sweep; the H7 pin recheck put the largest think budget at 11,645,663 for JOINT g0 Medium, up 440 gas from 11,645,223; the 29 Nov re-pin after the rules v3 resolve path puts it at 11,647,940, +2,277), tape-out about 12.1M. Every transaction stays under 16,000,000.

### Guarded deploy (the only supported way to deploy to a real chain)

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

## Built during the event

We built Outguard X during TapeOut Accelerate (November–December 2026): the game design and Python
reference, the chip training, the Solidity rules engine and game contracts, the TapeOut chip integration, the deploy
tooling, and the invite-only sponsor for a player's first run.
