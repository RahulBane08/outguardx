// Mock chain for unit tests: a provider that answers eth_call from the generated ABI, zero-filled unless a handler patches it. No network.
import { Interface, ZeroAddress, zeroPadValue } from 'ethers';
import { ABI } from '../../src/abi.generated.js';

export const ADDR = { kernel: '0x' + '11'.repeat(20), lens: '0x' + '22'.repeat(20), brains: '0x' + '33'.repeat(20), engine: '0x' + '44'.repeat(20), player: '0x' + '55'.repeat(20) };
const IFACES = { [ADDR.kernel]: new Interface(ABI.Kernel), [ADDR.lens]: new Interface(ABI.Lens), [ADDR.brains]: new Interface(ABI.Brains), [ADDR.engine]: new Interface(ABI.Engine) };

export function zeroOf(pt) {
  if (pt.baseType === 'tuple') return pt.components.every((x) => x.name) ? Object.fromEntries(pt.components.map((x) => [x.name, zeroOf(x)])) : pt.components.map(zeroOf);
  if (pt.baseType === 'array') return pt.arrayLength >= 0 ? Array.from({ length: pt.arrayLength }, () => zeroOf(pt.arrayChildren)) : [];
  if (pt.type === 'address') return ZeroAddress;
  if (pt.type === 'bool') return false;
  if (pt.type === 'string') return '';
  if (pt.type === 'bytes') return '0x';
  if (/^bytes\d+$/.test(pt.type)) return zeroPadValue('0x', Number(pt.type.slice(5)));
  return 0n;
}

/** handlers: { functionName: (zeroOutputs: any[], args) => outputs[] }  head: current block number */
export function mockChain({ head = 1000, handlers = {}, block = {} } = {}) {
  const calls = [], other = [];
  const st = { head };
  const provider = {
    calls, other, st,
    async call(tx) {
      const to = String(tx.to).toLowerCase();
      const iface = IFACES[Object.keys(IFACES).find((a) => a.toLowerCase() === to)];
      if (!iface) throw new Error('mock: unknown target ' + to);
      const fn = iface.getFunction(tx.data.slice(0, 10));
      calls.push({ name: fn.name, to, blockTag: tx.blockTag });
      let out = fn.outputs.map(zeroOf);
      if (handlers[fn.name]) out = handlers[fn.name](out, iface.decodeFunctionData(fn, tx.data));
      return iface.encodeFunctionResult(fn, out);
    },
    async getBlockNumber() { other.push({ m: 'getBlockNumber' }); return st.head; },
    async getBlock(tag) { other.push({ m: 'getBlock', tag }); return { number: st.head, gasLimit: 30_000_000n, ...block }; },
    async getCode(a, tag) { other.push({ m: 'getCode', tag }); return '0x6000'; },
    async getLogs(f) { other.push({ m: 'getLogs', f }); return []; },
    async send(m) { other.push({ m: 'send:' + m }); if (m === 'eth_chainId') return '0xc4'; throw new Error('mock send ' + m); },
    async resolveName(n) { return n; },
  };
  return provider;
}

export const cfg = (provider, extra = {}) => ({
  provider, chainId: 196, kernel: ADDR.kernel, lens: ADDR.lens, brains: ADDR.brains, player: ADDR.player, owner: 'unit', unlimitedProvider: true, ...extra,
});
