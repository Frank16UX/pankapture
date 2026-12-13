// Owner pages and server actions need the Better Auth session; everyone else is
// sent to sign in.
import { redirect } from "next/navigation";
import { ownerFromHeaders, type Owner } from "./auth";
import type { Deps } from "./deps";
import { runtimeForPage } from "./runtime";

export async function currentOwner(): Promise<{ deps: Deps; headers: Headers; owner: Owner | null }> {
  const { deps, headers } = await runtimeForPage();
  return { deps, headers, owner: await ownerFromHeaders(deps.auth, headers) };
}

export async function requireOwner(): Promise<{ deps: Deps; headers: Headers; owner: Owner }> {
  const { deps, headers, owner } = await currentOwner();
  if (!owner) redirect("/sign-in");
  return { deps, headers, owner };
}
