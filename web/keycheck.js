// Step 7 key check (scope s35 §5.5): sign the game-key typed data twice (one click per signature, so wallets that need a fresh tap work),
// derive the game key from each signature exactly as the game does (client/src/derive.js), show SAME / DIFFERENT / REFUSED.
// No transaction, no OKB, nothing stored; signatures and wallet error text are never shown, logged or sent.
import { typedData, deriveFromSig } from '../client/src/derive.js';
import { X_LAYER_ADD_CHAIN } from '../client/src/config.js';

const $ = (id) => document.getElementById(id);
const status = (t) => { $('status').textContent = t; };
const provider = () => globalThis.ethereum || globalThis.okxwallet || null;   // resolved at click time (late injection, OKX-only provider)
const walletName = (p) => !p ? 'none' : p.isOkxWallet || p.isOKExWallet || p === globalThis.okxwallet ? 'OKX Wallet' : p.isRabby ? 'Rabby' : p.isMetaMask ? 'MetaMask' : 'other';
const device = () => (/Mobile|Android|iPhone/i.test(navigator.userAgent) ? 'mobile' : 'desktop');
const code = (e) => String(e?.code ?? e?.data?.originalError?.code ?? '');
const shownCode = (e) => (/^-?\d+$/.test(code(e)) ? code(e) : 'unknown');   // only numeric codes are shown (a string code could carry request data)
const rejected = (e) => ['4001', '4100', 'ACTION_REJECTED'].includes(code(e));
const sameChain = (raw, want) => { try { return BigInt(raw) === BigInt(want); } catch { return false; } };   // "0xc4", "0xC4", "196"
let run = null;   // { eth, player, cfg, acct, keys: [] } for the current pair of signatures

async function onX(eth, chainId) {
  const hex = '0x' + chainId.toString(16);
  const ok = async () => sameChain(await eth.request({ method: 'eth_chainId' }), chainId);
  if (await ok()) return;
  try { await eth.request({ method: 'wallet_switchEthereumChain', params: [{ chainId: hex }] }); }
  catch (e) {
    if (code(e) !== '4902') throw e;
    await eth.request({ method: 'wallet_addEthereumChain', params: [{ ...X_LAYER_ADD_CHAIN, chainId: hex }] });
  }
  if (!(await ok())) await eth.request({ method: 'wallet_switchEthereumChain', params: [{ chainId: hex }] });   // some wallets add without switching
  if (!(await ok())) throw Object.assign(new Error('chain'), { code: 'wrong_chain' });
}

function show(verdict) {
  const keys = run?.keys || [];
  $('wallet').textContent = walletName(run?.eth);
  $('player').textContent = run?.player || '-';
  $('k1').textContent = keys[0] || '-';
  $('k2').textContent = keys[1] || '-';
  $('verdict').textContent = verdict.text;
  $('verdict').className = verdict.cls;
  $('report').textContent = [walletName(run?.eth), run?.acct || $('acct').value, device(), run?.player || '-', keys[0] || '-', keys[1] || '-', verdict.tag, `kernel ${run?.cfg?.kernel?.slice(0, 10) || '-'}`].join(' | ');
  $('out').hidden = false;
}
function reset() { run = null; $('out').hidden = true; $('sign').textContent = 'Sign (1 of 2)'; }

$('sign').onclick = async () => {
  const btn = $('sign');
  if (btn.disabled) return;
  btn.disabled = true;
  $('out').hidden = true;   // never leave an older result on screen while a new attempt runs
  try {
    if (run) {
      // second click: the same wallet, account and chain as the first signature, else start over
      const chain = await run.eth.request({ method: 'eth_chainId' });
      const [now] = await run.eth.request({ method: 'eth_accounts' });   // account read LAST: nothing awaits between it and the decision
      if (provider() !== run.eth || String(now).toLowerCase() !== run.player.toLowerCase() || !sameChain(chain, run.cfg.chainId)) {
        reset(); status('The wallet, account or network changed since the first signature. Click Sign to start again.'); return;
      }
    }
    if (!run) {
      const eth = provider();
      if (!eth) { status('No wallet found in this browser. Open this page inside the wallet app, or install the extension.'); return; }
      $('out').hidden = true;
      const cfg = await (await fetch('config.json', { cache: 'no-store' })).json();
      const [player] = await eth.request({ method: 'eth_requestAccounts' });
      status('Switching to X Layer if needed…');
      await onX(eth, cfg.chainId);
      run = { eth, player, cfg, acct: $('acct').value, keys: [] };
    }
    const { eth, player, cfg } = run;
    const td = typedData({ chainId: cfg.chainId, kernel: cfg.kernel, player });
    status(`Signature ${run.keys.length + 1} of 2: check your wallet.`);
    let sig;
    try { sig = await eth.request({ method: 'eth_signTypedData_v4', params: [player, JSON.stringify(td.wallet)] }); }
    catch (e) {
      if (rejected(e)) throw e;
      throw Object.assign(new Error('sign failed'), { code: 'key_unsupported_wallet', signFailed: true });
    }
    const chainNow = await eth.request({ method: 'eth_chainId' });
    const [now] = await eth.request({ method: 'eth_accounts' });   // account read LAST (Codex 7c9adba1)
    if (String(now).toLowerCase() !== player.toLowerCase() || !sameChain(chainNow, cfg.chainId)) { reset(); status('The wallet account or network changed. Click Sign to start again.'); return; }
    run.keys.push(deriveFromSig({ sig, chainId: cfg.chainId, kernel: cfg.kernel, player }).address);   // throws key_unsupported_wallet when not this EOA's signature
    sig = null;
    if (run.keys.length === 1) { btn.textContent = 'Sign (2 of 2)'; status('First signature done. Click Sign (2 of 2).'); return; }
    const same = run.keys[0] === run.keys[1];
    show(same ? { text: 'SAME: this wallet rebuilds the same game key.', cls: 'same', tag: 'SAME' }
              : { text: 'DIFFERENT: this wallet cannot rebuild the game key.', cls: 'diff', tag: 'DIFFERENT' });
    status('Done. Click Sign to test again.');
    run = null; btn.textContent = 'Sign (1 of 2)';
  } catch (e) {
    if (e?.code === 'key_unsupported_wallet') {
      show(e.signFailed
        ? { text: 'REFUSED: the wallet did not sign the game-key message (no typed-data support, or a wallet error). Try once more to be sure.', cls: 'diff', tag: 'REFUSED-sign' }
        : { text: 'REFUSED: this account cannot make a game key (smart-contract, MPC or other non-standard signature).', cls: 'diff', tag: 'REFUSED' });
      status('Done. Click Sign to test again.');
    } else if (rejected(e)) status('You rejected the request. Click Sign to start again.');
    else if (e?.code === 'wrong_chain') status('The wallet did not switch to X Layer. Switch it by hand, then click Sign.');
    else status(`Something failed (code ${shownCode(e)}). Click Sign to start again.`);   // never echo wallet error text (it can carry request data)
    run = null; btn.textContent = 'Sign (1 of 2)';
  } finally { btn.disabled = false; }
};
