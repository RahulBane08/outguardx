// Step 7 key check (scope s35 §5.5): sign the game-key typed data twice, derive the game key from each signature exactly as the game does
// (client/src/derive.js), show both addresses and SAME / DIFFERENT. No transaction, no OKB, nothing stored; the signatures never leave this page.
import { typedData, deriveFromSig } from '../client/src/derive.js';
import { X_LAYER_ADD_CHAIN } from '../client/src/config.js';

const $ = (id) => document.getElementById(id);
const eth = globalThis.ethereum;
const status = (t) => { $('status').textContent = t; };
const walletName = () => !eth ? 'none' : eth.isOkxWallet || eth.isOKExWallet ? 'OKX Wallet' : eth.isRabby ? 'Rabby' : eth.isMetaMask ? 'MetaMask' : 'other';

async function onX(chainId) {
  const hex = '0x' + chainId.toString(16);
  if ((await eth.request({ method: 'eth_chainId' })).toLowerCase() === hex) return;
  try { await eth.request({ method: 'wallet_switchEthereumChain', params: [{ chainId: hex }] }); }
  catch (e) {
    const unknown = e?.code === 4902 || e?.data?.originalError?.code === 4902;
    if (!unknown) throw e;
    await eth.request({ method: 'wallet_addEthereumChain', params: [{ ...X_LAYER_ADD_CHAIN, chainId: hex }] });
  }
}

$('sign').onclick = async () => {
  const btn = $('sign');
  if (btn.disabled) return;
  btn.disabled = true;
  $('out').hidden = true;
  try {
    if (!eth) throw new Error('No wallet found in this browser.');
    const cfg = await (await fetch('config.json', { cache: 'no-store' })).json();
    const [player] = await eth.request({ method: 'eth_requestAccounts' });
    status('Switching to X Layer if needed…');
    await onX(cfg.chainId);
    const td = typedData({ chainId: cfg.chainId, kernel: cfg.kernel, player });
    const keys = [];
    for (const n of [1, 2]) {
      status(`Signature ${n} of 2: check your wallet.`);
      const sig = await eth.request({ method: 'eth_signTypedData_v4', params: [player, JSON.stringify(td.wallet)] });
      keys.push(deriveFromSig({ sig, chainId: cfg.chainId, kernel: cfg.kernel, player }).address);   // throws key_unsupported_wallet when not this EOA's signature
    }
    const same = keys[0] === keys[1];
    $('wallet').textContent = walletName();
    $('player').textContent = player;
    $('k1').textContent = keys[0];
    $('k2').textContent = keys[1];
    $('verdict').textContent = same ? 'SAME: this wallet rebuilds the same game key.' : 'DIFFERENT: this wallet cannot rebuild the game key.';
    $('verdict').className = same ? 'same' : 'diff';
    $('report').textContent = `${walletName()} | ${navigator.userAgent.includes('Mobile') ? 'mobile' : 'desktop'} | ${player} | ${keys[0]} | ${same ? 'SAME' : 'DIFFERENT'}`;
    $('out').hidden = false;
    status('Done.');
  } catch (e) {
    const refused = e?.code === 'key_unsupported_wallet';
    status(refused ? `REFUSED: ${e.message} (smart-contract, MPC or other non-standard account)` : e?.code === 4001 ? 'You rejected the request. Click Sign to try again.' : `Error: ${e?.message || e}`);
    if (refused) $('report').textContent = `${walletName()} | REFUSED | ${e.message}`, $('out').hidden = false;
  } finally { btn.disabled = false; }
};
