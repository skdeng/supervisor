import { createServer, type IncomingMessage, type Server, type ServerResponse } from "node:http";

/** How long a client may take to send a whole request. */
export const INBOUND_REQUEST_TIMEOUT_MS = 30 * 1000;
/** How often Node looks for requests that have run past their timeout. */
export const TIMEOUT_CHECK_INTERVAL_MS = 5 * 1000;
const HEADERS_TIMEOUT_MS = 10 * 1000;

export interface ServeOptions {
  requestTimeoutMs?: number;
  checkIntervalMs?: number;
}

/**
 * The HTTP server the relay runs on, built here for both the process and the tests so a
 * timeout that is set is a timeout that is exercised. A client that stops sending its body is
 * answered 408 and dropped once `requestTimeoutMs` has passed; Node notices at the next check,
 * so the cut comes up to `checkIntervalMs` after the deadline.
 */
export function createRelayServer(
  handler: (req: IncomingMessage, res: ServerResponse) => Promise<void>,
  options: ServeOptions = {},
): Server {
  const requestTimeout = options.requestTimeoutMs ?? INBOUND_REQUEST_TIMEOUT_MS;
  return createServer(
    {
      requestTimeout,
      headersTimeout: Math.min(requestTimeout, HEADERS_TIMEOUT_MS),
      connectionsCheckingInterval: options.checkIntervalMs ?? TIMEOUT_CHECK_INTERVAL_MS,
    },
    (req, res) => {
      void handler(req, res);
    },
  );
}
