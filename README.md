# Outguard X

An on-chain prison escape game built for **X Layer**, where three AI guards learn your habits. **Live on X Layer mainnet**, served fully on chain from TapeOut DeWEB.

**▶ Play: https://5-2-423.tapekit.org/** (on-chain name `5.2.423.tape`; any wallet on X Layer, the page switches or adds the network for you). The start screen's **How it works** panel explains a turn and links every contract on OKLink.

> Built for OKX X Layer · TapeOut Accelerate (Nov–Dec 2026).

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

### What is live (X Layer mainnet, chain 196)

| What | Where |
|---|---|
| Game site (26 files stored on chain, every file read back and sha256-checked) | DeWEB container `0x2Cd1fd807aacE59afA7daA8A3c8C347024fAb595` on circuit #5, processor #423, served by the TapeKit gateway |
| Guard circuits (FULL edition, one trained NAND circuit per guard, fed your stored habits) | TapeOut processor #423 "Forkcast" `0x0f096F9669b082Df098Db16157Aeb848BD59d504`, circuit IDs **5, 6, 7** (G1, G2, G3) |
| Game contracts | Kernel, Engine, Brains, Bribes, Lens: see [Addresses](#addresses-x-layer-mainnet-chain-196) |
| Free first run, invite only | `OutguardSponsor` [`0xbCF2A014bfc002e55ADcf98F691eE99AC09da1f5`](https://www.oklink.com/x-layer/evm/address/0xbCF2A014bfc002e55ADcf98F691eE99AC09da1f5): an invited wallet gets 0.001 OKB starter gas, then one claim of 0.015 OKB pays the guards' gas for a full run (budget 0.15 OKB, 10 players) |
| One real mainnet escape (Medium, 6 turns, 30 session-key transactions) | a guard think through its circuit [`0x54ddd5fd…`](https://www.oklink.com/x-layer/evm/tx/0x54ddd5fd9b5fa8df216702c557e1e070de323ca3cb127717d9af545500c9cc7b), a commit [`0xc373950e…`](https://www.oklink.com/x-layer/evm/tx/0xc373950e778280a75ce4de03223a3dbb68452607650b6c1ea75db81665dc1918), its reveal [`0x031cc866…`](https://www.oklink.com/x-layer/evm/tx/0x031cc866c0645cb6039a94b71bbd19184e412199adb6bd3cd11a92a4fc5614fb), the escaping reveal [`0x497f4a4f…`](https://www.oklink.com/x-layer/evm/tx/0x497f4a4f6022f3277626c5033a8b7ec1c938842b7f64a88c3b427a86ceb51313) |

Every turn is: three guard `think` transactions (each runs that guard's TapeOut circuit on chain, ~9.6M gas per think), one commit, one reveal.
Cost (measured on mainnet, 1 Dec 2026): ~0.0006 OKB of gas per turn, ~0.015 OKB for a full 24-turn run, paid by the player's browser
session key; the page shows the estimate under Start, and unused OKB can be returned to the wallet.
Revenue: bribes. From the 3rd catch on (except on the final turn), the player can pay OKB to keep the run (and the streak) alive; the base is 0.002 OKB and it doubles with each bribe in a run.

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

## How it uses TapeOut

The FULL edition runs three distinct NAND circuits on the TapeOut processor, one per guard. Before each reveal,
each guard's `think` transaction uses the current game state and stored player memory to compute a forecast.
The game uses those forecasts when resolving the turn. Player memory persists across runs.

The three FULL netlists use 219 input bits and produce six output bits encoding the top move, second move and
confidence. The local X Layer fork exercises all three circuits. A separate JOINT edition uses one shared netlist
across the three guard slots.

The original M3-L prototype used one circuit for G2 and Solidity habit counters for G1 and G3. We also evaluated an
experimental G2 replacement on held-out bot careers and retained the current FULL lineup. [G2 evaluation results](docs/g2/results.md)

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

The money lives in a separate module (`OutguardBribes`, behind the `IOutguardRescue` interface), so the game itself knows nothing about money; details in [docs/OPERATIONS.md](docs/OPERATIONS.md#rescue-modules).

## Winning streaks and leaderboards

Each player has a winning streak per mode (Easy, Medium, Hard), stored on chain in the career slot.

| Event | Streak of that mode |
|---|---|
| Escape | +1; a new personal best (strictly higher) is offered to that mode's top 10 |
| Caught (reveal, forfeit, abandon of a retired set, declined or expired bribe offer), or out of turns | back to 0 at the player's next start; the best is kept. `Lens.streakView` shows 0 at once |
| Paid bribe | the run continues, so a later escape counts +1 |
| A run in another mode | never touches this mode |

Each mode has a top 10 by best streak (`Lens.leaderboard(mode)`), one entry per player, updated inside the escaping reveal; equal scores keep their arrival order. The bribe screen names the streak a decline would end, with the board rank at stake. Storage layout and gas: [docs/OPERATIONS.md](docs/OPERATIONS.md#leaderboard-storage).

## Security model

- **Game keys.** Outguard X rebuilds your game key from a wallet signature. The contracts authorize it for game actions in the current run until its expiry block. The key holds OKB for gas, and you can return unused OKB to your wallet after the run.
- **Sponsored first runs.** Invited wallets can claim gas funding once per address. The sponsor contract enforces a per-claim amount and a total claim cap.
- **Fair moves.** Your move is sealed (commit) before the guards' random roll exists, and revealed at least 2 blocks later. A commit names the run and turn it was sealed for, so a late duplicate reverts (`WrongRun` / `WrongTurn`). A reveal must come within 200 blocks, after which anyone may `forfeit` the run.
- **Upgrades.** Engine upgrades are forward only, so every live run keeps the rules it started with. `contracts/deploy/manifest.json` pins the processor, beacon, implementation and netlist hashes, and the deploy refuses a chain that does not match.
- **Contract administration.** The upgradeable game contracts initialize during proxy deployment. Their implementations have initialization disabled, and ownership transfers require the new owner to accept.
- **Roadmap.** Relayer-paid gas for open onboarding, so a game key can play with a zero balance.

Gas budgets, fee quoting, RPC handling and wallet recovery: [docs/OPERATIONS.md](docs/OPERATIONS.md#production-safeguards).

## Roadmap

| Next | What it brings |
|---|---|
| Open the free first run to more players | Invite batches of up to 20 wallets per transaction; the budget and cap are raised on chain as the community grows |
| Gas tank / smart-account sessions (ERC-4337 EntryPoints are live on X Layer) | Players keep their funds in their own account while the browser signs moves; gas sponsorship without upfront transfers |
| Multi-node RPC | Reads and sends spread over several X Layer nodes for large player waves |
| Seasons | Leaderboard prizes funded by a share of bribes; new guard editions as season content |

## Test suites

| Suite | Command | Needs |
|---|---|---|
| Solidity | `cd contracts && forge test` | foundry; fork tests read the public X Layer RPC |
| Python reference | `cd sim && python3 test_ref.py` (more in [docs/OPERATIONS.md](docs/OPERATIONS.md#run-the-tests)) | uv + numpy for some |
| UI fake server | `cd sim && uv run --no-project --with pycryptodome python -I test_ui_fake_server.py` | uv |
| UI headless | `node web/test/headless.mjs` | node >= 18, uv (it starts the fake server on a free port itself; no browser) |
| Client unit | `cd client && npm ci && npm run test:unit` | node >= 18 |
| Client on local stack | `cd client && npm run test:stack` | foundry, anvil, jq, public RPC |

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

## Repository layout

```
web/        Three.js UI (3D prison, How it works panel, sound, 3 themes): simulation adapter + real chain adapter
client/     chain adapter (ethers) with unit and local-stack tests
contracts/  Solidity (Foundry): Kernel, Engine, Rules, Brains, Bribes, Lens, Sponsor + forge tests
sim/        Python rules reference, test vectors, guard-chip training (sim/train)
docs/       OPERATIONS.md (deploy, safeguards, gas, full file map), g2/ (evaluation results)
```

## Built during the event

We built Outguard X during TapeOut Accelerate (November–December 2026): the game design and Python
reference, the chip training, the Solidity rules engine and game contracts, the TapeOut chip integration, the deploy
tooling, and the invite-only sponsor for a player's first run.
