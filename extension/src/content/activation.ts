import { BridgeError, type CallRequest } from "../protocol";

/**
 * Spec: requestPort() needs transient user activation, else SecurityError. Checked here, in the extension's
 * isolated world, because the page could bypass any check in the page world. The polyfill re-polls a pending
 * request long after the gesture, so only a request id's first call is checked.
 */
export function activationGate(hasActivation: () => boolean): (request: CallRequest) => BridgeError | null {
  const admitted = new Set<string>();
  return (request) => {
    if (request.type !== "serial.requestPort" || admitted.has(request.body.request)) return null;
    if (!hasActivation()) {
      return new BridgeError("SecurityError", "Must be handling a user gesture to show a permission request.");
    }
    admitted.add(request.body.request);
    return null;
  };
}
