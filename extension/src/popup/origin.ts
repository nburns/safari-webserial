/**
 * An origin split for one-line display: the view keeps the scheme fixed and truncates the host from its
 * start, so a long origin still shows whether it is plain HTTP and ends with its registrable domain and port.
 */
export interface OriginLabel {
  /** "https://" or "http://". */
  scheme: string;
  /** Host and non-default port ("ha.lan:8123"). */
  host: string;
}

export function originLabel(origin: string): OriginLabel {
  const url = new URL(origin);
  return { scheme: `${url.protocol}//`, host: url.host };
}
