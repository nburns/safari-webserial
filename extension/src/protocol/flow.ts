// Byte-offset flow control shared by both directions of a stream (docs/protocol.md, "Streams").
// Offsets make retries idempotent even when a resend coalesces differently from the original.

/** Bytes the sender may put in the next message: never more than the negotiated chunk or the peer's credit. */
export function chunkLimit(maxChunkBytes: number, credit: number): number {
  return Math.max(0, Math.min(maxChunkBytes, credit));
}

/** Sender-side queue of bytes not yet accepted by the peer, addressed by absolute stream offset. */
export class OutboundBytes {
  private chunks: Uint8Array[] = [];
  private headSkip = 0;
  private _acked: number;
  private _queued = 0;

  /** `base`: stream offset of the first byte this queue will hold. */
  constructor(base = 0) {
    this._acked = base;
  }

  /** Offset of the first byte the peer has not accepted. */
  get ackedOffset(): number {
    return this._acked;
  }

  get queued(): number {
    return this._queued;
  }

  push(bytes: Uint8Array): void {
    if (bytes.length === 0) return;
    this.chunks.push(bytes);
    this._queued += bytes.length;
  }

  /** Coalesces up to `limit` queued bytes starting at `ackedOffset` without consuming them. */
  peek(limit: number): Uint8Array {
    const n = Math.min(limit, this._queued);
    const first = this.chunks[0];
    if (first !== undefined && first.length - this.headSkip >= n) {
      return first.subarray(this.headSkip, this.headSkip + n);
    }
    const out = new Uint8Array(n);
    let filled = 0;
    for (let i = 0; filled < n; i++) {
      const chunk = this.chunks[i] as Uint8Array;
      const start = i === 0 ? this.headSkip : 0;
      const take = Math.min(chunk.length - start, n - filled);
      out.set(chunk.subarray(start, start + take), filled);
      filled += take;
    }
    return out;
  }

  /** The peer has accepted every byte before `offset`. */
  ack(offset: number): void {
    if (offset < this._acked || offset > this._acked + this._queued) {
      throw new RangeError(`ack offset ${offset} outside [${this._acked}, ${this._acked + this._queued}]`);
    }
    let drop = offset - this._acked;
    this._acked = offset;
    this._queued -= drop;
    while (drop > 0) {
      const first = this.chunks[0] as Uint8Array;
      const left = first.length - this.headSkip;
      if (drop < left) {
        this.headSkip += drop;
        return;
      }
      drop -= left;
      this.chunks.shift();
      this.headSkip = 0;
    }
  }
}
