// Configuration from the Worker's environment (vars and secrets) or, locally,
// from process.env and .dev.vars. Secrets never live in the repository.

export class ConfigError extends Error {
  override name = "ConfigError";
}

export interface R2Credentials {
  accountId: string;
  accessKeyId: string;
  secretAccessKey: string;
  bucket: string;
}

export interface AppConfig {
  /** True in the deployed Worker (and any `next build`): no development fallbacks. */
  production: boolean;
  databaseUrl: string | null;
  authSecret: string;
  mediaSecret: string;
  /** Presigned R2 uploads. Null locally, where uploads go through /api/local-upload. */
  r2: R2Credentials | null;
  /** The public address used in links; null means "the request's origin". */
  siteUrl: string | null;
  /** Local state (PGlite database, development secrets). */
  dataDir: string;
}

export type RawEnv = Record<string, unknown>;

export interface DevSecrets {
  authSecret: string;
  mediaSecret: string;
}

export function isProduction(): boolean {
  return process.env.NODE_ENV === "production";
}

function read(raw: RawEnv, name: string): string | null {
  const value = raw[name];
  return typeof value === "string" && value.trim() !== "" ? value.trim() : null;
}

const MIN_SECRET_LENGTH = 32;

/**
 * Reads the configuration. `devSecrets` fills in missing secrets during local
 * development and tests; production refuses to start without real ones.
 */
export function readConfig(raw: RawEnv, devSecrets?: DevSecrets, production = isProduction()): AppConfig {
  const authSecret = read(raw, "BETTER_AUTH_SECRET") ?? (production ? null : devSecrets?.authSecret ?? null);
  const mediaSecret = read(raw, "MEDIA_COOKIE_SECRET") ?? (production ? null : devSecrets?.mediaSecret ?? null);
  if (!authSecret) throw new ConfigError("BETTER_AUTH_SECRET is not set.");
  if (!mediaSecret) throw new ConfigError("MEDIA_COOKIE_SECRET is not set.");
  if (authSecret.length < MIN_SECRET_LENGTH || mediaSecret.length < MIN_SECRET_LENGTH) {
    throw new ConfigError(`BETTER_AUTH_SECRET and MEDIA_COOKIE_SECRET need at least ${MIN_SECRET_LENGTH} characters.`);
  }

  const accountId = read(raw, "R2_ACCOUNT_ID");
  const accessKeyId = read(raw, "R2_ACCESS_KEY_ID");
  const secretAccessKey = read(raw, "R2_SECRET_ACCESS_KEY");
  let r2: R2Credentials | null = null;
  if (accountId && accessKeyId && secretAccessKey) {
    r2 = { accountId, accessKeyId, secretAccessKey, bucket: read(raw, "R2_BUCKET_NAME") ?? "pankapture-media" };
  } else if (accountId || accessKeyId || secretAccessKey) {
    throw new ConfigError("Set all of R2_ACCOUNT_ID, R2_ACCESS_KEY_ID and R2_SECRET_ACCESS_KEY, or none of them.");
  } else if (production) {
    throw new ConfigError("R2_ACCOUNT_ID, R2_ACCESS_KEY_ID and R2_SECRET_ACCESS_KEY are required in production.");
  }

  const databaseUrl = read(raw, "DATABASE_URL");
  if (production && !databaseUrl) throw new ConfigError("DATABASE_URL is not set.");

  let siteUrl = read(raw, "SITE_URL");
  if (siteUrl) {
    try {
      siteUrl = new URL(siteUrl).origin;
    } catch {
      throw new ConfigError("SITE_URL is not a valid address.");
    }
  }

  return {
    production,
    databaseUrl,
    authSecret,
    mediaSecret,
    r2,
    siteUrl,
    dataDir: read(raw, "PK_DATA_DIR") ?? ".data",
  };
}
