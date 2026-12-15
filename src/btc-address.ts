import { createHash } from "node:crypto";

// Full decode of a Bitcoin address, checksum included. The SDK's
// isBtcAddressForChain only checks the prefix, so a typo in RECIPIENT_BTC_ADDRESS
// would pass startup and be written into every auction the engine buys.

const CHARSET = "qpzry9x8gf2tvdw0s3jn54khce6mua7l";
const BECH32_CONST = 1;
const BECH32M_CONST = 0x2bc830a3;

function polymod(values: number[]): number {
  const gen = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3];
  let chk = 1;
  for (const v of values) {
    const top = chk >>> 25;
    chk = ((chk & 0x1ffffff) << 5) ^ v;
    for (let i = 0; i < 5; i++) if ((top >>> i) & 1) chk ^= gen[i];
  }
  return chk >>> 0;
}

function convertBits(data: number[], from: number, to: number): number[] | null {
  let acc = 0;
  let bits = 0;
  const out: number[] = [];
  const maxv = (1 << to) - 1;
  for (const v of data) {
    acc = (acc << from) | v;
    bits += from;
    while (bits >= to) {
      bits -= to;
      out.push((acc >>> bits) & maxv);
    }
  }
  if (bits >= from || ((acc << (to - bits)) & maxv) !== 0) return null;
  return out;
}

function isValidSegwit(addr: string, hrps: string[]): boolean {
  if (addr.length > 90 || !/^[\x21-\x7e]+$/.test(addr)) return false;
  if (addr !== addr.toLowerCase() && addr !== addr.toUpperCase()) return false;
  const a = addr.toLowerCase();
  const sep = a.lastIndexOf("1");
  if (sep < 1 || sep + 7 > a.length) return false;
  const hrp = a.slice(0, sep);
  if (!hrps.includes(hrp)) return false;
  const data: number[] = [];
  for (const c of a.slice(sep + 1)) {
    const d = CHARSET.indexOf(c);
    if (d === -1) return false;
    data.push(d);
  }
  const expanded = [...hrp].map((c) => c.charCodeAt(0) >> 5).concat([0], [...hrp].map((c) => c.charCodeAt(0) & 31));
  const check = polymod(expanded.concat(data));
  const version = data[0];
  if (version > 16) return false;
  if (check !== (version === 0 ? BECH32_CONST : BECH32M_CONST)) return false;
  const program = convertBits(data.slice(1, -6), 5, 8);
  if (!program || program.length < 2 || program.length > 40) return false;
  if (version === 0 && program.length !== 20 && program.length !== 32) return false;
  return true;
}

const B58 = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz";

function isValidBase58(addr: string, versions: number[]): boolean {
  let n = 0n;
  for (const c of addr) {
    const d = B58.indexOf(c);
    if (d === -1) return false;
    n = n * 58n + BigInt(d);
  }
  let hex = n.toString(16);
  if (hex.length % 2) hex = `0${hex}`;
  const zeros = addr.length - addr.replace(/^1+/, "").length;
  const bytes = Buffer.concat([Buffer.alloc(zeros), Buffer.from(n === 0n ? "" : hex, "hex")]);
  if (bytes.length !== 25 || !versions.includes(bytes[0])) return false;
  const sum = createHash("sha256").update(createHash("sha256").update(bytes.subarray(0, 21)).digest()).digest();
  return sum.subarray(0, 4).equals(bytes.subarray(21));
}

export function isValidBtcAddress(addr: string, mainnet: boolean): boolean {
  return mainnet
    ? isValidSegwit(addr, ["bc"]) || isValidBase58(addr, [0x00, 0x05])
    : isValidSegwit(addr, ["tb"]) || isValidBase58(addr, [0x6f, 0xc4]);
}
