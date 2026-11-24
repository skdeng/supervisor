export type LogFields = Record<string, string | number | boolean | null>;

/**
 * Records one event. Fields are names, codes, and counts: a token, a key, a frame, or anything
 * else a request carried never goes in.
 */
export type Logger = (event: string, fields?: LogFields) => void;

/** One JSON object per line on standard output, which Cloud Logging reads as structured. */
export const consoleLogger: Logger = (event, fields = {}) => {
  console.log(JSON.stringify({ message: event, ...fields }));
};
