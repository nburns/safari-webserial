export const PROTOCOL_VERSION = 1;

export interface Envelope {
  v: typeof PROTOCOL_VERSION;
  id: number;
  type: string;
}
